package io.github.ccch1mneyyy.dsh_app.phone

import android.annotation.TargetApi
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.projection.MediaProjection
import android.os.Build
import android.util.Log
import java.io.ByteArrayOutputStream
import java.util.ArrayDeque
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.sqrt

/**
 * 伙伴耳朵的采集段：内录（AudioPlaybackCapture，复用一次性 MediaProjection 令牌）
 * 与麦克风两种来源，能量 VAD 切成 16 kHz / 单声道 / 16-bit WAV 段。
 *
 * VAD：麦克风用近 3 s 的 P90 噪声基线 + 8 dB 余量（下限 [minLevelDb]）；
 * 内录是持续媒体声（P90 贴着播放电平），只认绝对下限 [minLevelDb]。
 * 200 ms 预卷、900 ms 拖尾、12 s 段上限、240 ms 最短段。
 * 时间戳用 System.currentTimeMillis()，与 Dart 侧同一时钟。
 */
class CompanionAudioCapture(
    private val mode: Mode,
    private val minLevelDb: Double,
    private val emit: (ByteArray, Long, Double) -> Unit,
) {
    sealed class Mode {
        class Playback(val projection: MediaProjection) : Mode()
        object Mic : Mode()
    }

    @Volatile private var running = false
    private var thread: Thread? = null
    @Volatile var levelDb: Double = -120.0
        private set

    /** Starts the capture loop; returns null on success or an error code. */
    fun start(): String? {
        if (running) return null
        if (mode is Mode.Playback && Build.VERSION.SDK_INT < 29) return "unsupported"
        val record = try {
            open()
        } catch (_: SecurityException) {
            return "permission_required"
        } catch (_: Throwable) {
            return "unavailable"
        }
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            runCatching { record.release() }
            return "unavailable"
        }
        running = true
        try {
            record.startRecording()
        } catch (_: Throwable) {
            running = false
            runCatching { record.release() }
            return "unavailable"
        }
        if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
            running = false
            runCatching { record.release() }
            return "unavailable"
        }
        thread = Thread({ loop(record) }, "companion-audio").also { it.start() }
        return null
    }

    fun stop() {
        running = false
        thread?.interrupt()
        thread = null
    }

    @TargetApi(29)
    private fun open(): AudioRecord {
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .build()
        val minimum = max(
            AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT),
            FRAME_BYTES * 8,
        )
        return when (val m = mode) {
            is Mode.Playback -> {
                val config = AudioPlaybackCaptureConfiguration.Builder(m.projection)
                    .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                    .addMatchingUsage(AudioAttributes.USAGE_GAME)
                    .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                    .build()
                AudioRecord.Builder()
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(minimum)
                    .setAudioPlaybackCaptureConfig(config)
                    .build()
            }
            is Mode.Mic -> AudioRecord.Builder()
                .setAudioFormat(format)
                .setBufferSizeInBytes(minimum)
                .setAudioSource(MediaRecorder.AudioSource.VOICE_RECOGNITION)
                .build()
        }
    }

    private fun loop(record: AudioRecord) {
        val frame = ByteArray(FRAME_BYTES)
        val history = ArrayDeque<Double>()
        val preRoll = ArrayDeque<ByteArray>()
        var segment: ByteArrayOutputStream? = null
        var speechFrames = 0
        var silenceFrames = 0
        var peak = -120.0
        try {
            while (running) {
                var read = 0
                while (read < frame.size && running) {
                    val n = record.read(frame, read, frame.size - read)
                    if (n <= 0) break
                    read += n
                }
                if (read < frame.size) {
                    if (!running) break
                    continue
                }
                val db = energy(frame)
                levelDb = db
                history.addLast(db)
                while (history.size > HISTORY_FRAMES) history.removeFirst()
                val sorted = history.sorted()
                val p90 = sorted[(sorted.size * 9 / 10).coerceAtMost(sorted.size - 1)]
                // 麦克风听的是间歇人声，用近 3 s 的 P90 噪声基线 + 8 dB 余量；
                // 内录听的是持续播放的媒体声，P90 贴着播放电平，+8 dB 永远够不着。
                val threshold = if (mode is Mode.Playback) minLevelDb else max(minLevelDb, p90 + 8.0)
                val voice = db >= threshold
                if (voice) {
                    if (segment == null) {
                        segment = ByteArrayOutputStream()
                        speechFrames = 0
                        peak = -120.0
                        for (old in preRoll) segment.write(old)
                        preRoll.clear()
                    }
                    segment.write(frame)
                    speechFrames++
                    silenceFrames = 0
                    peak = max(peak, db)
                    if (speechFrames * FRAME_MS >= MAX_SEGMENT_MS) {
                        finish(segment, speechFrames, peak)
                        segment = null
                        speechFrames = 0
                        silenceFrames = 0
                        peak = -120.0
                    }
                } else if (segment != null) {
                    segment.write(frame)
                    silenceFrames++
                    if (silenceFrames * FRAME_MS >= TRAIL_MS) {
                        finish(segment, speechFrames, peak)
                        segment = null
                        speechFrames = 0
                        silenceFrames = 0
                        peak = -120.0
                    }
                } else {
                    preRoll.addLast(frame.copyOf())
                    while (preRoll.size > PRE_ROLL_FRAMES) preRoll.removeFirst()
                }
            }
        } catch (_: Throwable) {
            // A closed record or a revoked projection ends this capture.
        } finally {
            running = false
            runCatching { record.stop() }
            runCatching { record.release() }
        }
    }

    /** Turns [segment] into a WAV when it carries enough speech. */
    private fun finish(segment: ByteArrayOutputStream, speechFrames: Int, peak: Double) {
        val pcm = segment.toByteArray()
        if (speechFrames * FRAME_MS >= MIN_SEGMENT_MS) {
            Log.i(if (mode is Mode.Mic) "CompanionMic" else "CompanionAudio",
                "segment ${pcm.size / 2} samples level=${"%.1f".format(peak)}")
            emit(Wav.encode(pcm), System.currentTimeMillis(), peak)
        }
    }

    private fun energy(frame: ByteArray): Double {
        var sum = 0.0
        var i = 0
        while (i + 1 < frame.size) {
            val value = ((frame[i].toInt() and 0xff) or (frame[i + 1].toInt() shl 8)).toShort().toInt()
            sum += value.toDouble() * value
            i += 2
        }
        val rms = sqrt(sum / (frame.size / 2))
        return if (rms < 1.0) -120.0 else 20.0 * log10(rms / 32768.0)
    }

    private object Wav {
        fun encode(pcm: ByteArray): ByteArray {
            val out = ByteArray(44 + pcm.size)
            fun put(text: String, at: Int) {
                for (i in text.indices) out[at + i] = text[i].code.toByte()
            }
            fun u32(value: Int, at: Int) {
                out[at] = (value and 0xff).toByte()
                out[at + 1] = (value ushr 8 and 0xff).toByte()
                out[at + 2] = (value ushr 16 and 0xff).toByte()
                out[at + 3] = (value ushr 24 and 0xff).toByte()
            }
            fun u16(value: Int, at: Int) {
                out[at] = (value and 0xff).toByte()
                out[at + 1] = (value ushr 8 and 0xff).toByte()
            }
            put("RIFF", 0)
            u32(36 + pcm.size, 4)
            put("WAVE", 8)
            put("fmt ", 12)
            u32(16, 16)
            u16(1, 20)
            u16(1, 22)
            u32(16000, 24)
            u32(32000, 28)
            u16(2, 32)
            u16(16, 34)
            put("data", 36)
            u32(pcm.size, 40)
            System.arraycopy(pcm, 0, out, 44, pcm.size)
            return out
        }
    }

    companion object {
        private const val SAMPLE_RATE = 16000
        private const val FRAME_MS = 100
        private const val FRAME_SAMPLES = SAMPLE_RATE / 1000 * FRAME_MS
        private const val FRAME_BYTES = FRAME_SAMPLES * 2
        private const val HISTORY_FRAMES = 30
        private const val PRE_ROLL_FRAMES = 2
        private const val TRAIL_MS = 900
        private const val MAX_SEGMENT_MS = 12000
        private const val MIN_SEGMENT_MS = 240
    }
}
