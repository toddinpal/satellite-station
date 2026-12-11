package net.satellitestation.satellite_station

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val playback = Executors.newSingleThreadExecutor()
    private var track: AudioTrack? = null
    private val sampleRate = 24_000

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/pairing")
            .setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "satellite_station/receive_audio")
            .setMethodCallHandler(null)
        playback.execute { stopAudio() }
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        super.onDestroy()
        playback.shutdown()
    }
}
