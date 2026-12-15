package net.satellitestation.satellite_station

import android.Manifest
import android.app.PendingIntent
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Build
import android.os.SystemClock
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.Closeable
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class FieldStation(private val activity: MainActivity) {
    private val radioIo = Executors.newSingleThreadExecutor()
    private val rotatorIo = Executors.newSingleThreadExecutor()
    private val timeouts = Executors.newSingleThreadScheduledExecutor()
    private val audioIo = Executors.newSingleThreadExecutor()
    private val usb get() = activity.getSystemService(UsbManager::class.java)
    @Volatile private var radio: Ft991a? = null
    private var control: Ft991aControl? = null
    private var lastRadioStatus = emptyMap<String, Any>()
    private var controlDeviceSerial: String? = null
    @Volatile private var foreground = true
    @Volatile private var windowFocused = false
    @Volatile private var receiveRequested = false
    @Volatile private var receiveStarting = false
    @Volatile private var voicePassDeadline = 0L
    @Volatile private var voiceProblem: String? = null
    private val press = AtomicReference<VoicePress?>()
    private var rotator: Gs232b? = null
    private val audio = UsbReceiveAudio(activity)

    init {
        timeouts.scheduleAtFixedRate({
            press.get()?.let { current ->
                val connected = radio?.let { runCatching { usb.deviceList.containsKey(it.deviceName) }.getOrDefault(false) } == true
                if (!mayTransmit(current) || !connected) releaseVoice(current)
            }
        }, 100, 100, TimeUnit.MILLISECONDS)
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "directory" -> result.success(File(activity.filesDir, "field-station").absolutePath + "/")
            "pairedBluetooth" -> {
                if (Build.VERSION.SDK_INT >= 31 && !allowed(Manifest.permission.BLUETOOTH_CONNECT)) {
                    activity.requestPermissions(arrayOf(Manifest.permission.BLUETOOTH_CONNECT), 51)
                    result.error("permission", "Allow Nearby devices, then choose the rotator again.", null)
                } else {
                    run(result) {
                        val adapter = activity.getSystemService(BluetoothManager::class.java)?.adapter
                        check(adapter?.isEnabled == true) { "Turn Bluetooth on in Android settings." }
                        adapter.bondedDevices.map { mapOf("name" to (it.name ?: it.address), "address" to it.address) }
                    }
                }
            }
            "connectRadio" -> connectRadio(call.arguments as Int, result)
            "radioStatus", "tuneRadio" -> radioIo.execute {
                run(result) {
                    val rig = checkNotNull(control) { "Connect the FT-991A over USB first." }
                    if (call.method == "tuneRadio") {
                        val remainingMs = call.argument<Int>("voiceWindowMs") ?: 0
                        voicePassDeadline = if (foreground && windowFocused && remainingMs > 0)
                            SystemClock.elapsedRealtime() + remainingMs.coerceAtMost(4_000) else 0L
                        val target = FieldRadioTarget(
                            call.argument<Int>("rxHz")!!, call.argument<String>("mode"),
                            call.argument<Int>("txHz"), call.argument<String>("txMode"),
                            call.argument<Int>("toneTenthsHz"),
                            (call.argument<Int>("txIntervalSeconds") ?: 20).coerceIn(5, 120) * 1_000L,
                            call.argument<Boolean>("dialMoved") == true,
                        )
                        if (press.get() == null && canTrack()) rig.tune(target) { canTrack() && press.get() == null }
                    }
                    if (press.get() == null) lastRadioStatus = rig.status()
                    radioStatus()
                }
            }
            "stopRadioTracking" -> {
                voicePassDeadline = 0
                press.get()?.let(::releaseVoice)
                radioIo.execute { run(result) { control?.endPass(); null } }
            }
            "startVoice" -> startVoice(call.arguments as Int, result)
            "keepVoice" -> {
                val current = press.get()
                if (current != null && current.id == call.arguments && mayTransmit(current)) {
                    current.lease.renew()
                    result.success(true)
                } else result.success(false)
            }
            "stopVoice" -> {
                val current = press.get()
                if (current?.id == call.arguments && current != null) releaseVoice(current)
                radioIo.execute {
                    run(result) {
                        voiceProblem?.let { error(it) }
                        null
                    }
                }
            }
            "connectRotator", "rotatorPosition", "pointRotator", "stopRotator" -> rotatorIo.execute {
                run(result) {
                    if (call.method == "connectRotator") {
                        openRotator(call.arguments as String)
                    } else {
                        val mount = checkNotNull(rotator) { "Connect the RC2500 over Bluetooth first." }
                        when (call.method) {
                            "rotatorPosition" -> mount.position()
                            "pointRotator" -> {
                                check(canTrack()) { "Open Satellite Station to resume automatic pointing." }
                                mount.point(call.argument<Int>("azimuth")!!, call.argument<Int>("elevation")!!)
                                null
                            }
                            else -> { mount.stop(); null }
                        }
                    }
                }
            }
            "startAudio" -> {
                if (!allowed(Manifest.permission.RECORD_AUDIO)) {
                    activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 52)
                    result.error("permission", "Allow audio capture, then tap Listen again.", null)
                } else {
                    receiveRequested = true
                    receiveStarting = true
                    activity.setStationWork(StationWork.USB_AUDIO, true) { serviceError ->
                        if (serviceError != null && !foreground) {
                            receiveRequested = false
                            receiveStarting = false
                            result.error("background_audio", serviceError.message, null)
                        } else audioIo.execute {
                            try {
                                check(receiveRequested && (foreground || StationForegroundService.supports(StationWork.USB_AUDIO))) {
                                    "Open Satellite Station to listen."
                                }
                                check(press.get() == null) { "Release PTT before restarting receive audio." }
                                audio.start()
                                result.success(true)
                            } catch (error: Exception) {
                                endReceive()
                                result.error("field_station", error.message, null)
                            } finally {
                                receiveStarting = false
                            }
                        }
                    }
                }
            }
            "stopAudio" -> {
                endReceive()
                audioIo.execute { run(result) { audio.stop(); false } }
            }
            "audioActive" -> {
                if (!audio.active && press.get() == null && receiveRequested && !receiveStarting) {
                    // Check on the audio executor so a pending start is not mistaken for an ended stream.
                    audioIo.execute {
                        if (!audio.active && press.get() == null && !receiveStarting) endReceive()
                        result.success(audio.active)
                    }
                } else result.success(audio.active)
            }
            "close" -> close(result)
            else -> result.notImplemented()
        }
    }

    private fun radioStatus() = lastRadioStatus + mapOf(
        "voiceReady" to (foreground && windowFocused && press.get() == null && voiceProblem == null &&
            SystemClock.elapsedRealtime() < voicePassDeadline && lastRadioStatus["voiceReady"] == true),
        "phonePtt" to (control?.keyed == true),
        "voiceProblem" to voiceProblem,
    )

    private fun mayTransmit(current: VoicePress): Boolean = foreground && windowFocused && press.get() === current &&
        current.lease.active && SystemClock.elapsedRealtime() < voicePassDeadline

    private fun startVoice(id: Int, result: MethodChannel.Result) {
        if (!allowed(Manifest.permission.RECORD_AUDIO)) {
            activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 53)
            result.error("permission", "Allow microphone access, then hold PTT again.", null)
            return
        }
        val current = VoicePress(id)
        if (voiceProblem != null || !press.compareAndSet(null, current) || !mayTransmit(current)) {
            press.compareAndSet(current, null)
            result.error("ptt", voiceProblem ?: "Wait for an active voice pass with verified Split CAT.", null)
            return
        }
        audioIo.execute {
            try {
                current.resumeRx = audio.active
                audio.stop()
                check(mayTransmit(current)) { "PTT was released." }
                current.audio = UsbVoiceAudio(activity) { mayTransmit(current) }
            } catch (error: Exception) {
                releaseVoice(current)
                result.error("voice_audio", error.message, null)
                return@execute
            }
            radioIo.execute {
                try {
                    val rig = checkNotNull(control) { "Connect the FT-991A over USB first." }
                    rig.beginVoice { mayTransmit(current) && current.audio?.routed == true }
                    val path = checkNotNull(current.audio)
                    check(mayTransmit(current)) { "PTT was released." }
                    path.stream { releaseVoice(current) }
                    result.success(true)
                } catch (error: Exception) {
                    releaseVoice(current)
                    result.error("ptt", error.message, null)
                }
            }
        }
    }

    private fun releaseVoice(current: VoicePress) {
        if (!current.lease.release()) return
        radioIo.execute {
            try {
                control?.endVoice()
            } catch (error: Exception) {
                voiceProblem = error.message ?: "PTT release was not confirmed. Check the radio immediately."
            } finally {
                audioIo.execute {
                    runCatching { current.audio?.close() }
                    press.compareAndSet(current, null)
                    if (receiveRequested && current.resumeRx && voiceProblem == null &&
                        (foreground || StationForegroundService.supports(StationWork.USB_AUDIO))) {
                        runCatching { audio.start() }.onFailure { endReceive() }
                    }
                }
            }
        }
    }

    private fun allowed(permission: String) = activity.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun run(result: MethodChannel.Result, operation: () -> Any?) {
        try { result.success(operation()) }
        catch (error: Exception) { result.error("field_station", error.message ?: "Station connection failed.", null) }
    }

    private fun connectRadio(baud: Int, result: MethodChannel.Result) {
        try {
            require(baud in listOf(4800, 9600, 19200, 38400))
            val devices = usb.deviceList.values.filter { it.vendorId == 0x10c4 && it.productId == 0xea70 }
            check(devices.size == 1) { "Connect just the FT-991A USB CAT cable using a USB-C host adapter." }
            val device = devices.single()
            if (!usb.hasPermission(device)) {
                val intent = Intent("net.satellitestation.satellite_station.USB_CAT_PERMISSION").setPackage(activity.packageName)
                usb.requestPermission(device, PendingIntent.getBroadcast(activity, 0, intent, PendingIntent.FLAG_IMMUTABLE))
                error("Allow USB access, then tap Connect FT-991A again.")
            }
            radioIo.execute { run(result) { openRadio(device, baud) } }
        } catch (error: Exception) {
            result.error("usb_cat", error.message ?: "USB CAT unavailable.", null)
        }
    }

    private fun openRadio(device: UsbDevice, baud: Int): Map<String, Any?> {
        val previous = control
        val cleanup = if (previous?.hasCleanup == true) {
            runCatching { previous.endPass() }
            previous.hasCleanup
        } else false
        val serial = device.serialNumber
        check(!cleanup || (serial != null && serial == controlDeviceSerial)) {
            "Reconnect the same FT-991A to confirm PTT release and restore its settings."
        }
        radio?.close()
        radio = null
        val rig = Ft991a(usb, device, baud)
        return try {
            rig.identify()
            val active = if (cleanup) previous!!.also { it.replaceLink(rig) }
                else Ft991aControl(rig, SystemClock::elapsedRealtime)
            control = active
            controlDeviceSerial = serial
            active.endPass()
            voiceProblem = null
            lastRadioStatus = active.status()
            radio = rig
            radioStatus()
        } catch (error: Exception) {
            rig.close()
            throw error
        }
    }

    private fun openRotator(address: String): Map<String, Int> {
        rotator?.close()
        rotator = null
        val adapter = activity.getSystemService(BluetoothManager::class.java)?.adapter
        val device = adapter?.bondedDevices?.firstOrNull { it.address == address }
            ?: error("Pair RC2500-SPP in Android Bluetooth settings first.")
        val socket = device.createRfcommSocketToServiceRecord(UUID.fromString("00001101-0000-1000-8000-00805f9b34fb"))
        val timeout = timeouts.schedule({ socket.close() }, 10, TimeUnit.SECONDS)
        try {
            socket.connect()
            val connected = Gs232b(socket)
            return connected.position().also { rotator = connected }
        } catch (error: Exception) {
            socket.close()
            throw error
        } finally {
            timeout.cancel(false)
        }
    }

    private fun canTrack() = foreground || StationForegroundService.supports(StationWork.TRACKING)

    private fun endReceive() {
        receiveRequested = false
        receiveStarting = false
        activity.setStationWork(StationWork.USB_AUDIO, false)
    }

    fun setWindowFocused(focused: Boolean) {
        windowFocused = focused
        if (!focused) {
            voicePassDeadline = 0
            press.get()?.let(::releaseVoice)
        }
    }

    fun onPause() {
        foreground = false
        setWindowFocused(false)
        if (!canTrack()) rotatorIo.execute { rotator?.stopIfMoving() }
        if (!StationForegroundService.supports(StationWork.USB_AUDIO)) {
            endReceive()
            audioIo.execute { runCatching { audio.stop() } }
        }
    }

    fun stopBackgroundWork() {
        voicePassDeadline = 0
        press.get()?.let(::releaseVoice)
        rotatorIo.execute { rotator?.stopIfMoving() }
        endReceive()
        audioIo.execute { runCatching { audio.stop() } }
    }

    fun onResume() { foreground = true }

    fun close(result: MethodChannel.Result? = null) {
        endReceive()
        voicePassDeadline = 0
        press.get()?.let(::releaseVoice)
        radioIo.execute {
            val cleanup = runCatching { control?.endPass() }
            radio?.close()
            radio = null
            if (cleanup.isSuccess) control = null
            else voiceProblem = cleanup.exceptionOrNull()?.message
            audioIo.execute {
                runCatching { audio.stop() }
                rotatorIo.execute {
                    runCatching { rotator?.close() }
                    rotator = null
                    if (cleanup.isSuccess) result?.success(null)
                    else result?.error("ptt_cleanup", voiceProblem, null)
                }
            }
        }
    }

    fun destroy() {
        onPause()
        close(object : MethodChannel.Result {
            override fun success(result: Any?) { shutdown() }
            override fun error(code: String, message: String?, details: Any?) { shutdown() }
            override fun notImplemented() { shutdown() }
            private fun shutdown() {
                radioIo.shutdown()
                rotatorIo.shutdown()
                audioIo.shutdown()
                timeouts.shutdownNow()
            }
        })
    }
}

private class VoicePress(val id: Int) {
    val lease = FieldPttLease(SystemClock::elapsedRealtime)
    @Volatile var audio: UsbVoiceAudio? = null
    @Volatile var resumeRx = false
}

private class Ft991a(manager: UsbManager, device: UsbDevice, baud: Int) : Closeable, Ft991aCat {
    val deviceName: String = device.deviceName
    // The CP2105 Enhanced UART is the first interface. The second UART is used
    // for modem-control signals on this radio and must never be opened for CAT.
    private val port = device.getInterface(0)
    private val input = (0 until port.endpointCount).map(port::getEndpoint)
        .first { it.type == UsbConstants.USB_ENDPOINT_XFER_BULK && it.direction == UsbConstants.USB_DIR_IN }
    private val output = (0 until port.endpointCount).map(port::getEndpoint)
        .first { it.type == UsbConstants.USB_ENDPOINT_XFER_BULK && it.direction == UsbConstants.USB_DIR_OUT }
    private val connection: UsbDeviceConnection = checkNotNull(manager.openDevice(device)) { "Could not open USB CAT." }
    private val incoming = StringBuilder()

    init {
        try {
            check(connection.claimInterface(port, true)) { "USB CAT port is busy." }
            configure(0, 1)
            configure(3, 0x0802) // 8 data bits, no parity, two stop bits.
            configure(7, 0x0300) // Keep DTR inactive; CP2105 manages RTS below.
            val baudBytes = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(baud).array()
            configure(0x1e, 0, baudBytes)
            // Match the FT-991A Enhanced CAT port's RTS/CTS flow control.
            // DTR stays inactive and the Standard PTT port is never opened.
            val flow = ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(0x08) // CTS gates CAT writes.
                .putInt(0x80) // RTS follows the receive buffer.
                .array()
            configure(0x13, 0, flow)
            configure(0x12, 0x0f)
        } catch (error: Exception) {
            close()
            throw error
        }
    }

    private fun configure(request: Int, value: Int, data: ByteArray? = null) {
        val size = data?.size ?: 0
        check(connection.controlTransfer(0x41, request, value, port.id, data, size, 800) == size) {
            "The USB serial port could not be configured."
        }
    }

    fun identify() { check(query("ID", "ID") == "ID0670") { "USB CAT did not identify an FT-991A." } }

    override fun read(command: String) = query(command, command).removePrefix(command)
    override fun write(command: String) = send("$command;")

    private fun send(command: String) {
        val bytes = command.toByteArray(Charsets.US_ASCII)
        check(connection.bulkTransfer(output, bytes, bytes.size, 800) == bytes.size) { "USB CAT disconnected." }
    }

    private fun query(command: String, prefix: String): String {
        send("$command;")
        val bytes = ByteArray(256)
        val deadline = SystemClock.elapsedRealtime() + 1000
        while (SystemClock.elapsedRealtime() < deadline) {
            val count = connection.bulkTransfer(input, bytes, bytes.size, 100)
            if (count > 0) incoming.append(String(bytes, 0, count, Charsets.US_ASCII))
            while (incoming.indexOf(";") >= 0) {
                val end = incoming.indexOf(";")
                val reply = incoming.substring(0, end).trim()
                incoming.delete(0, end + 1)
                if (reply.startsWith(prefix) && reply.length > prefix.length) return reply
            }
            if (incoming.length > bytes.size * 4) incoming.clear()
        }
        error("FT-991A CAT timed out on $command. Check power, menu 031 CAT RATE, and the USB data cable.")
    }

    override fun close() { connection.close() }
}

private class Gs232b(private val socket: BluetoothSocket) : Closeable {
    private val positionPattern = Regex("AZ=(\\d{1,3})\\s*EL=(\\d{1,3})")
    private var moving = false

    fun position(): Map<String, Int> {
        val input = socket.inputStream
        // Discard any echo or acknowledgement from a preceding move.
        while (input.available() > 0) input.skip(input.available().toLong())
        send("C2")
        val deadline = SystemClock.elapsedRealtime() + 1500
        val reply = StringBuilder()
        while (SystemClock.elapsedRealtime() < deadline) {
            if (input.available() == 0) {
                Thread.sleep(15)
                continue
            }
            val character = input.read()
            check(character >= 0) { "RC2500 disconnected." }
            if (character == 13 || character == 10) {
                val match = positionPattern.matchEntire(reply.toString().trim())
                reply.clear()
                if (match != null) {
                    val (azimuth, elevation) = match.destructured
                    val az = azimuth.toInt()
                    val el = elevation.toInt()
                    check(az in 0..360 && el in 0..180) { "RC2500 returned an invalid position." }
                    return mapOf("azimuth" to az % 360, "elevation" to el)
                }
            } else if (reply.length < 100) reply.append(character.toChar())
        }
        error("RC2500 did not return GS-232B azimuth and elevation.")
    }

    fun point(azimuth: Int, elevation: Int) {
        require(azimuth in 0..359 && elevation in 0..90)
        moving = true
        send("W%03d %03d".format(Locale.ROOT, azimuth, elevation))
    }

    fun stop() { send("S"); moving = false }
    fun stopIfMoving() { if (moving) runCatching { stop() } }
    private fun send(command: String) {
        socket.outputStream.write("$command\r".toByteArray(Charsets.US_ASCII))
        socket.outputStream.flush()
    }
    override fun close() { stopIfMoving(); socket.close() }
}

private class UsbReceiveAudio(private val activity: MainActivity) {
    @Volatile var active = false
        private set
    private var worker: Thread? = null

    fun start() {
        stop()
        val manager = activity.getSystemService(AudioManager::class.java)
        val devices = manager.getDevices(AudioManager.GET_DEVICES_INPUTS)
            .filter { it.type == AudioDeviceInfo.TYPE_USB_DEVICE || it.type == AudioDeviceInfo.TYPE_USB_HEADSET }
        check(devices.size == 1) { "Connect the FT-991A USB audio codec and disconnect other USB audio inputs." }
        val usb = devices.single()
        val speaker = manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER } ?: error("Phone speaker is unavailable.")
        val sampleRate = 48_000
        val encoding = AudioFormat.ENCODING_PCM_16BIT
        val capacity = maxOf(9600, AudioRecord.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_IN_MONO, encoding))
        val input = AudioRecord(MediaRecorder.AudioSource.DEFAULT, sampleRate, AudioFormat.CHANNEL_IN_MONO, encoding, capacity)
        var output: AudioTrack? = null
        try {
            check(input.state == AudioRecord.STATE_INITIALIZED && input.setPreferredDevice(usb)) { "Radio USB audio could not open." }
            val player = AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(sampleRate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(encoding).build())
                .setBufferSizeInBytes(maxOf(9600, AudioTrack.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_OUT_MONO, encoding)))
                .setTransferMode(AudioTrack.MODE_STREAM).build()
            output = player
            check(player.setPreferredDevice(speaker)) { "Receive audio could not route to the phone speaker." }
            input.startRecording()
            player.play()
            player.write(ShortArray(960), 0, 960, AudioTrack.WRITE_NON_BLOCKING)
            repeat(10) {
                if (input.routedDevice?.id != usb.id || player.routedDevice?.id != speaker.id) Thread.sleep(30)
            }
            check(input.routedDevice?.id == usb.id && player.routedDevice?.id == speaker.id) { "Android did not route USB receive audio to the phone speaker." }
            active = true
            worker = Thread {
                try {
                    val buffer = ShortArray(960)
                    while (active && input.routedDevice?.id == usb.id && player.routedDevice?.id == speaker.id) {
                        val count = input.read(buffer, 0, buffer.size, AudioRecord.READ_BLOCKING)
                        if (count <= 0 || player.write(buffer, 0, count, AudioTrack.WRITE_BLOCKING) < 0) break
                    }
                } finally {
                    active = false
                    input.release()
                    player.release()
                }
            }.also { it.start() }
        } catch (error: Exception) {
            input.release()
            output?.release()
            throw error
        }
    }

    fun stop() {
        active = false
        worker?.join(500)
        check(worker?.isAlive != true) { "Wait for the previous audio session to close." }
        worker = null
    }
}
