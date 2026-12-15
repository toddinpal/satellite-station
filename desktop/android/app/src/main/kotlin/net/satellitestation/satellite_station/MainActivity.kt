package net.satellitestation.satellite_station

import android.Manifest
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.nio.ByteBuffer
import java.nio.ByteOrder

class MainActivity : FlutterActivity() {
    private val fieldStation by lazy { FieldStation(this) }
    private val playback = Executors.newSingleThreadExecutor()
    private var track: AudioTrack? = null
    private val recording = Executors.newSingleThreadExecutor()
    private var microphone: AudioRecord? = null
    private val sampleRate = 24_000
    private var passVoice: TextToSpeech? = null
    private var passVoiceStatus: Int? = null
    private val pendingAnnouncements = mutableListOf<String>()
    private var backgroundChannel: MethodChannel? = null
    private var notificationPermissionRequested = false
    @Volatile private var visibleForPtt = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val main = Handler(Looper.getMainLooper())
        backgroundChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/background")
        backgroundChannel?.setMethodCallHandler { call, result ->
            val role = when (call.method) {
                "tracking" -> StationWork.TRACKING
                "receiveAudio" -> StationWork.REMOTE_AUDIO
                else -> null
            }
            if (role == null) result.notImplemented()
            else setStationWork(role, call.arguments == true) { error ->
                if (error == null) result.success(null)
                else result.error("background_station", error.message, null)
            }
        }
        StationForegroundService.onStopRequested = {
            recording.execute { stopMicrophone() }
            playback.execute { stopAudio() }
            fieldStation.stopBackgroundWork()
            backgroundChannel?.invokeMethod("stop", null)
        }
        passVoiceStatus = null
        val voice = TextToSpeech(applicationContext) { status ->
            main.post {
                val current = passVoice ?: return@post
                passVoiceStatus = status
                if (status == TextToSpeech.SUCCESS) {
                    current.setAudioAttributes(AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                    pendingAnnouncements.forEach { speakPass(current, it) }
                }
                pendingAnnouncements.clear()
            }
        }
        passVoice = voice
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/announcements")
            .setMethodCallHandler { call, result ->
                val message = call.arguments as? String
                when {
                    call.method != "speak" -> result.notImplemented()
                    message == null -> result.error("invalid_message", "Expected text to announce.", null)
                    passVoiceStatus == null -> {
                        pendingAnnouncements.add(message)
                        result.success(null)
                    }
                    passVoiceStatus == TextToSpeech.SUCCESS -> {
                        speakPass(voice, message)
                        result.success(null)
                    }
                    else -> result.error("speech_unavailable", "Android speech is unavailable.", null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/field")
            .setMethodCallHandler(fieldStation::handle)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/voice_microphone")
            .setMethodCallHandler { call, result ->
                if (call.method == "permission") {
                    val allowed = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
                    if (!allowed) requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 49)
                    result.success(allowed)
                    return@setMethodCallHandler
                }
                recording.execute {
                    try {
                        when (call.method) {
                            "start" -> {
                                check(visibleForPtt) { "Open Satellite Station to transmit." }
                                check(checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                                    "Allow the microphone to use PTT."
                                }
                                stopMicrophone()
                                val minimum = AudioRecord.getMinBufferSize(
                                    sampleRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
                                )
                                check(minimum > 0) { "The phone microphone could not open." }
                                val input = AudioRecord(
                                    MediaRecorder.AudioSource.VOICE_COMMUNICATION, sampleRate, AudioFormat.CHANNEL_IN_MONO,
                                    AudioFormat.ENCODING_PCM_16BIT, maxOf(minimum, 9600),
                                )
                                microphone = input
                                check(input.state == AudioRecord.STATE_INITIALIZED) { "The microphone could not start." }
                                input.startRecording()
                                result.success(null)
                            }
                            "read" -> {
                                check(visibleForPtt) { "PTT was released." }
                                val input = checkNotNull(microphone) { "PTT microphone is closed." }
                                val samples = ShortArray(sampleRate / 10)
                                var copied = 0
                                while (copied < samples.size) {
                                    val count = input.read(samples, copied, samples.size - copied, AudioRecord.READ_BLOCKING)
                                    check(count > 0) { "Microphone audio was interrupted." }
                                    copied += count
                                }
                                val bytes = ByteBuffer.allocate(samples.size * 2).order(ByteOrder.LITTLE_ENDIAN)
                                bytes.asShortBuffer().put(samples)
                                result.success(bytes.array())
                            }
                            "stop" -> {
                                stopMicrophone()
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    } catch (error: Exception) {
                        stopMicrophone()
                        result.error("voice_microphone", error.message, null)
                    }
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/pairing")
            .setMethodCallHandler { call, result ->
                try {
                    val store = PairingStore(this)
                    when (call.method) {
                        "read" -> result.success(store.read())
                        "save" -> {
                            store.save(call.arguments as String)
                            result.success(null)
                        }
                        "clear" -> {
                            store.clear()
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("pairing_store", "Saved pairing is unavailable.", null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/receive_audio")
            .setMethodCallHandler { call, result ->
                if (call.method == "keepScreenOn") {
                    val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                    if (call.arguments == true) window.addFlags(flag) else window.clearFlags(flag)
                    result.success(null)
                    return@setMethodCallHandler
                }
                playback.execute {
                    try {
                        when (call.method) {
                            "start" -> {
                                stopAudio()
                                val format = AudioFormat.Builder()
                                    .setSampleRate(sampleRate)
                                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                                    .build()
                                val minimum = AudioTrack.getMinBufferSize(
                                    sampleRate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT
                                )
                                check(minimum > 0) { "The device could not open the receive audio format." }
                                val output = AudioTrack.Builder()
                                    .setAudioFormat(format)
                                    .setAudioAttributes(
                                        AudioAttributes.Builder()
                                            .setUsage(AudioAttributes.USAGE_MEDIA)
                                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                                            .build()
                                    )
                                    .setTransferMode(AudioTrack.MODE_STREAM)
                                    .setBufferSizeInBytes(maxOf(minimum, sampleRate * 2 / 6))
                                    .build()
                                track = output
                                output.play()
                                result.success(null)
                            }
                            "write" -> {
                                val bytes = call.arguments as ByteArray
                                track?.let { output ->
                                    val written = output.write(bytes, 0, bytes.size, AudioTrack.WRITE_BLOCKING)
                                    check(written == bytes.size) { "Receive audio playback was interrupted." }
                                }
                                result.success(null)
                            }
                            "stop" -> {
                                stopAudio()
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    } catch (error: Exception) {
                        stopAudio()
                        result.error("audio_playback", error.message, null)
                    }
                }
            }
    }

    private fun stopMicrophone() {
        microphone?.let { input ->
            microphone = null
            if (input.recordingState == AudioRecord.RECORDSTATE_RECORDING) input.stop()
            input.release()
        }
    }

    private fun stopAudio() {
        track?.let { output ->
            track = null
            if (output.state == AudioTrack.STATE_INITIALIZED) {
                output.pause()
                output.flush()
            }
            output.release()
        }
    }

    private fun speakPass(voice: TextToSpeech, message: String) {
        voice.speak(message, TextToSpeech.QUEUE_ADD, null, message)
    }

    internal fun setStationWork(role: StationWork, enabled: Boolean, done: (Exception?) -> Unit = {}) {
        runOnUiThread {
            StationForegroundService.set(this, role, enabled) { error ->
                done(error)
                if (error == null && enabled && visibleForPtt && Build.VERSION.SDK_INT >= 33 &&
                    !notificationPermissionRequested &&
                    checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                    notificationPermissionRequested = true
                    requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 53)
                }
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        visibleForPtt = hasFocus
        fieldStation.setWindowFocused(hasFocus)
        if (!hasFocus) recording.execute { stopMicrophone() }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/announcements")
            .setMethodCallHandler(null)
        passVoice?.shutdown()
        passVoice = null
        pendingAnnouncements.clear()
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/voice_microphone")
            .setMethodCallHandler(null)
        recording.execute { stopMicrophone() }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/pairing")
            .setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/receive_audio")
            .setMethodCallHandler(null)
        backgroundChannel?.setMethodCallHandler(null)
        backgroundChannel = null
        StationForegroundService.onStopRequested = null
        StationForegroundService.clear()
        playback.execute { stopAudio() }
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onPause() {
        visibleForPtt = false
        recording.execute { stopMicrophone() }
        fieldStation.onPause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        fieldStation.onResume()
    }

    override fun onDestroy() {
        fieldStation.destroy()
        super.onDestroy()
        playback.shutdown()
        recording.shutdown()
    }
}
