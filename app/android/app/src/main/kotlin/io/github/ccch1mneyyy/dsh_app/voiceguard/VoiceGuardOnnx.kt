package io.github.ccch1mneyyy.dsh_app.voiceguard

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.FloatBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * `dsh/voice_guard` — the AASIST anti-spoof model on the app's ONNX Runtime.
 *
 * `antiSpoof` {model: String, wav: ByteArray} -> Double? (bona-fide logit:
 * higher = more likely a real voice; null when it cannot score).
 *
 * The wav is the utterance's 16 kHz 16-bit mono WAV. AASIST reads 64600
 * samples (4.04 s): the first window, tiled when shorter — the same
 * deterministic pad the upstream evaluation uses.
 */
class VoiceGuardOnnxPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private val main = Handler(Looper.getMainLooper())
    private val worker: ExecutorService = Executors.newSingleThreadExecutor()
    private var modelPath: String? = null
    private var model: OrtSession? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "dsh/voice_guard").also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        worker.execute {
            model?.close()
            model = null
            modelPath = null
        }
        worker.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "antiSpoof") {
            result.notImplemented()
            return
        }
        val path = call.argument<String>("model")
        val wav = call.argument<ByteArray>("wav")
        if (path == null || wav == null) {
            result.success(null)
            return
        }
        worker.execute {
            val value = try {
                score(path, wav)
            } catch (_: Throwable) {
                null // fail-open: a broken model lets the utterance through
            }
            main.post { result.success(value) }
        }
    }

    private fun score(path: String, wav: ByteArray): Double? {
        val samples = pcm16(wav) ?: return null
        val input = FloatBuffer.allocate(64600)
        for (i in 0 until 64600) input.put(i, samples[i % samples.size])
        val env = OrtEnvironment.getEnvironment()
        val tensor = OnnxTensor.createTensor(env, input, longArrayOf(1, 64600))
        val outputBuffer = FloatBuffer.allocate(2)
        val output = OnnxTensor.createTensor(env, outputBuffer, longArrayOf(1, 2))
        try {
            val session = ensure(path)
            val inputs = mapOf(session.inputNames.first() to tensor)
            val outputs = mapOf(session.outputNames.first() to output)
            session.run(inputs, outputs).close()
            val value = outputBuffer.get(1).toDouble()
            if (!value.isFinite()) return null
            return value
        } finally {
            tensor.close()
            output.close()
        }
    }

    private fun ensure(path: String): OrtSession {
        val current = model
        if (current != null && path == modelPath) return current
        val options = OrtSession.SessionOptions()
        options.setIntraOpNumThreads(1)
        options.setInterOpNumThreads(1)
        val opened = OrtEnvironment.getEnvironment().createSession(path, options)
        current?.close()
        model = opened
        modelPath = path
        return opened
    }

    /** 16 kHz 16-bit mono WAV -> float samples in [-1, 1]; null for other shapes. */
    private fun pcm16(wav: ByteArray): FloatArray? {
        if (wav.size < 44) return null
        var offset = 12
        var channels = 0
        var rate = 0
        var bits = 0
        var start = -1
        var length = 0
        while (offset + 8 <= wav.size) {
            val id = String(wav, offset, 4, Charsets.US_ASCII)
            val size = le32(wav, offset + 4)
            val body = offset + 8
            if (id == "fmt " && body + 16 <= wav.size) {
                if (le16(wav, body) != 1) return null
                channels = le16(wav, body + 2)
                rate = le32(wav, body + 4)
                bits = le16(wav, body + 14)
            } else if (id == "data") {
                start = body
                length = if (size == 0 || size == -1 || body + size > wav.size) wav.size - body else size
                break
            }
            offset = body + size + (if (size % 2 == 1) 1 else 0)
        }
        if (channels != 1 || rate != 16000 || bits != 16 || start < 0 || length <= 0) return null
        val count = length / 2
        val out = FloatArray(count)
        for (i in 0 until count) {
            val at = start + i * 2
            out[i] = le16(wav, at).toShort().toFloat() / 32768f
        }
        return out
    }

    private fun le16(b: ByteArray, at: Int): Int =
        (b[at].toInt() and 0xFF) or ((b[at + 1].toInt() and 0xFF) shl 8)

    private fun le32(b: ByteArray, at: Int): Int =
        (b[at].toInt() and 0xFF) or ((b[at + 1].toInt() and 0xFF) shl 8) or
            ((b[at + 2].toInt() and 0xFF) shl 16) or ((b[at + 3].toInt() and 0xFF) shl 24)
}
