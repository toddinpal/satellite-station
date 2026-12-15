package net.satellitestation.satellite_station

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import java.io.Closeable

/** Captures only the phone mic and plays only to the radio's USB audio output. */
internal class UsbVoiceAudio(context: Context, private val held: () -> Boolean) : Closeable {
    private val manager = context.getSystemService(AudioManager::class.java)
    private val mic = manager.getDevices(AudioManager.GET_DEVICES_INPUTS)
        .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC } ?: error("Phone microphone unavailable.")
    private val radioOutput = manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        .filter { it.type == AudioDeviceInfo.TYPE_USB_DEVICE || it.type == AudioDeviceInfo.TYPE_USB_HEADSET }
        .singleOrNull() ?: error("Connect only the FT-991A USB audio device before holding PTT.")
    private val input: AudioRecord
    private val output: AudioTrack
    @Volatile private var closed = false
    private var worker: Thread? = null

    val routed get() = !closed && input.routedDevice?.id == mic.id && output.routedDevice?.id == radioOutput.id

    init {
        val rate = 48_000
        val encoding = AudioFormat.ENCODING_PCM_16BIT
        input = AudioRecord(MediaRecorder.AudioSource.MIC, rate, AudioFormat.CHANNEL_IN_MONO, encoding,
            maxOf(3840, AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, encoding)))
        var pendingOutput: AudioTrack? = null
        try {
            check(input.state == AudioRecord.STATE_INITIALIZED && input.setPreferredDevice(mic)) {
                "Android could not open the phone microphone."
            }
            val pcm = AudioFormat.Builder().setSampleRate(rate).setEncoding(encoding)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build()
            output = AudioTrack.Builder().setAudioFormat(pcm)
                .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                .setBufferSizeInBytes(maxOf(3840, AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, encoding)))
                .setTransferMode(AudioTrack.MODE_STREAM).build()
            pendingOutput = output
            check(output.state == AudioTrack.STATE_INITIALIZED && output.setPreferredDevice(radioOutput)) {
                "Android could not open the radio USB audio output."
            }
            input.startRecording()
            output.play()
            // Prime Android's routing with silence before requesting CAT PTT.
            output.write(ShortArray(960), 0, 960, AudioTrack.WRITE_NON_BLOCKING)
            repeat(10) { if (!routed && held()) Thread.sleep(30) }
            check(routed && held()) { "Android could not confirm the microphone-to-USB route while PTT was held." }
        } catch (error: Exception) {
            input.release()
            pendingOutput?.release()
            throw error
        }
    }

    @Synchronized fun stream(onEnd: () -> Unit) {
        check(routed && held() && worker == null) { "Transmit audio route was interrupted." }
        worker = Thread({
            try {
                val frame = ShortArray(960)
                while (routed && held()) {
                    val count = input.read(frame, 0, frame.size, AudioRecord.READ_BLOCKING)
                    if (count <= 0 || !routed || !held()) break
                    // USB modulation is adjusted with the radio's input gain.
                    for (i in 0 until count) frame[i] = (frame[i] / 2).toShort()
                    if (output.write(frame, 0, count, AudioTrack.WRITE_NON_BLOCKING) < 0) break
                }
            } catch (_: Exception) {
                // Android revoked the active audio endpoint.
            } finally {
                onEnd()
            }
        }, "satellite-usb-voice").also { it.start() }
    }

    @Synchronized override fun close() {
        if (closed) return
        closed = true
        runCatching { input.stop() }
        runCatching { output.pause(); output.flush() }
        worker?.join(300)
        input.release()
        output.release()
    }
}
