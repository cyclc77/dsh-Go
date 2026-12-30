package io.github.ccch1mneyyy.dsh_app.phone

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * 伙伴耳朵: 两路音频（手机内录 + 麦克风）的开关与分段事件。
 *
 * MethodChannel `dsh/companion_audio`: state / start / stop
 * EventChannel  `dsh/companion_audio/events`:
 *   { kind: "playback"|"mic", wav: Uint8List(16k mono PCM16 WAV), at_ms, level }
 *
 * 内录复用一次性 MediaProjection 令牌（令牌服务在跑时才可用，不需要持续录屏），
 * 不单独弹授权窗；没有令牌时 state 里 playbackError 报 projection_required，
 * 由 Dart 侧在拿到授权后再 start。
 */
class CompanionAudioBridge(context: Context, messenger: BinaryMessenger) {
    private val app = context.applicationContext
    private val methods = MethodChannel(messenger, "dsh/companion_audio")
    private val events = EventChannel(messenger, "dsh/companion_audio/events")
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    @Volatile private var closed = false
    private var playback: CompanionAudioCapture? = null
    private var mic: CompanionAudioCapture? = null
    private var playbackStarted = false
    private var micStarted = false
    private var playbackError: String? = null
    private var micError: String? = null
    private var micThreshold = DEFAULT_MIC_THRESHOLD

    init {
        events.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
        methods.setMethodCallHandler { call, result ->
            when (call.method) {
                "state" -> result.success(state())
                "start" -> result.success(start(call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()))
                "stop" -> {
                    stop()
                    result.success(state())
                }
                "setMicThreshold" -> {
                    val value = (call.arguments as? Number)?.toDouble()
                    if (value != null && value.isFinite()) {
                        micThreshold = value.coerceIn(-80.0, -10.0)
                        // 只重启麦克风路，内录不动；新门槛即时生效。
                        if (micStarted) {
                            mic?.stop()
                            mic = null
                            micStarted = false
                            startMic()
                        }
                    }
                    result.success(state())
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun state(): Map<String, Any?> = mapOf(
        "status" to if (playbackStarted || micStarted) "listening" else "idle",
        "playback" to playbackStarted,
        "mic" to micStarted,
        "projection" to (CompanionScreenProjectionService.projection(app) != null),
        "micThreshold" to micThreshold,
        "playbackError" to playbackError,
        "micError" to micError,
    )

    /** args: playback(bool), mic(bool), micThreshold(dBFS). */
    private fun start(args: Map<*, *>): Map<String, Any?> {
        if (closed) return mapOf("status" to "detached")
        stop()
        val wantPlayback = args["playback"] != false
        val wantMic = args["mic"] != false
        val threshold = (args["micThreshold"] as? Number)?.toDouble()
        if (threshold != null && threshold.isFinite()) micThreshold = threshold.coerceIn(-80.0, -10.0)
        if (wantPlayback) startPlayback()
        if (wantMic) startMic()
        return state()
    }

    private fun startPlayback() {
        val projection = CompanionScreenProjectionService.projection(app)
        if (projection == null) {
            playbackError = "projection_required"
            return
        }
        val capture = CompanionAudioCapture(
            CompanionAudioCapture.Mode.Playback(projection),
            minLevelDb = -55.0,
            emit = { wav, at, level -> publish("playback", wav, at, level) },
        )
        playbackError = capture.start()
        if (playbackError == null) {
            playback = capture
            playbackStarted = true
        }
    }

    private fun startMic() {
        if (app.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            micError = "permission_required"
            return
        }
        val capture = CompanionAudioCapture(
            CompanionAudioCapture.Mode.Mic,
            minLevelDb = micThreshold,
            emit = { wav, at, level -> publish("mic", wav, at, level) },
        )
        micError = capture.start()
        if (micError == null) {
            mic = capture
            micStarted = true
        }
    }

    /** 内录的声音来自哪个应用：用前台应用的包名查应用名（AudioManager 活跃播放配置是 @hide API，公开接口拿不到）。 */
    private fun playbackSource(): String? {
        return try {
            val pkg = CompanionScreenProjectionService.foregroundPackage(app) ?: return null
            val pm = app.packageManager
            pm.getApplicationLabel(pm.getApplicationInfo(pkg.substringBefore(':'), 0)).toString()
        } catch (_: Exception) {
            null
        }
    }

    private fun publish(kind: String, wav: ByteArray, at: Long, level: Double) {
        if (closed) return
        main.post {
            if (closed) return@post
            val source = if (kind == "playback") playbackSource() else null
            sink?.success(mapOf("kind" to kind, "wav" to wav, "at_ms" to at, "level" to level) +
                if (source != null) mapOf("app" to source) else emptyMap())
        }
    }

    private fun stop() {
        playback?.stop()
        playback = null
        playbackStarted = false
        mic?.stop()
        mic = null
        micStarted = false
        playbackError = null
        micError = null
    }

    fun close() {
        if (closed) return
        closed = true
        stop()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
    }

    companion object {
        private const val DEFAULT_MIC_THRESHOLD = -45.0
    }
}
