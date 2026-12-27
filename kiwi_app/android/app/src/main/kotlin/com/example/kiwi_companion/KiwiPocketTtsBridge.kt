package com.example.kiwi_companion

import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Flutter bridge to the on-phone LiteRT Pocket TTS engine. The worker is a
 * single background thread; cancel requests are observed at frame/chunk
 * boundaries and no speech text or decoded audio is logged.
 */
class KiwiPocketTtsBridge(messenger: BinaryMessenger) {
    private val methods = MethodChannel(messenger, "kiwi/pocket_tts")
    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private val currentJob = AtomicInteger(0)
    @Volatile private var activeCancel: AtomicBoolean? = null

    @Volatile private var synth: PocketTtsSynthesizer? = null
    @Volatile private var loading = false
    @Volatile private var closing = false
    @Volatile private var teardownFailed = false
    @Volatile private var disposed = false

    fun setup() {
        methods.setMethodCallHandler { call, result ->
            when (call.method) {
                "load" -> load(call, result)
                "synthesize" -> synthesize(call, result)
                "cancel" -> cancel(call, result)
                "close" -> close(result)
                else -> result.notImplemented()
            }
        }
    }

    private fun load(call: MethodCall, result: MethodChannel.Result) {
        if (disposed) {
            result.error("CLOSED", "Pocket TTS bridge is closed.", null)
            return
        }
        val directory = call.argument<String>("directory")
        if (directory == null || directory.isEmpty() || directory.length > 4096 ||
            directory.contains('\u0000')) {
            result.error("BAD_REQUEST", "Invalid Pocket TTS model directory.", null)
            return
        }
        if (loading) {
            result.error("BUSY", "Pocket TTS is already loading.", null)
            return
        }
        loading = true
        executor.execute {
            try {
                // Check on the worker, after any previously queued close.
                if (teardownFailed) {
                    main.post { result.error("CLOSE_FAILED", "Pocket TTS teardown failed; restart the app.", null) }
                    return@execute
                }
                synth?.let {
                    main.post { result.success(mapOf("placements" to it.placements)) }
                    return@execute
                }
                val created = PocketTtsSynthesizer(directory)
                if (disposed) {
                    created.close()
                    main.post { result.error("CLOSED", "Pocket TTS bridge is closed.", null) }
                    return@execute
                }
                synth = created
                Log.i(TAG, "ready (${created.placements})")
                main.post { result.success(mapOf("placements" to created.placements)) }
            } catch (t: Throwable) {
                Log.e(TAG, "load failed (${t.javaClass.simpleName})")
                main.post {
                    result.error(
                        "LOAD_FAILED",
                        t.message ?: "Pocket TTS load failed.",
                        null,
                    )
                }
            } finally {
                loading = false
            }
        }
    }

    private fun synthesize(call: MethodCall, result: MethodChannel.Result) {
        if (disposed) {
            result.error("CLOSED", "Pocket TTS bridge is closed.", null)
            return
        }
        val engine = synth
        if (engine == null || closing || teardownFailed) {
            result.error("NOT_READY", "Pocket TTS is not loaded.", null)
            return
        }
        val id = call.argument<Int>("id")
        val text = call.argument<String>("text")
        val voice = call.argument<String>("voice")
        if (id == null || id <= 0 || text.isNullOrEmpty() || text.length > 4096 ||
            text.contains('\u0000') || voice == null ||
            voice !in PocketTtsSynthesizer.VOICES) {
            result.error("BAD_REQUEST", "Invalid Pocket TTS synthesis request.", null)
            return
        }
        if (!currentJob.compareAndSet(0, id)) {
            result.error("BUSY", "Pocket TTS is busy.", null)
            return
        }
        val jobCancel = AtomicBoolean(false)
        activeCancel = jobCancel
        result.success(null)
        executor.execute {
            try {
                val completed = engine.synthesizeStreaming(
                    text,
                    voice,
                    isCancelled = { jobCancel.get() || disposed },
                ) { pcm ->
                    if (!jobCancel.get() && !disposed) {
                        val samples = float32Bytes(pcm)
                        main.post {
                            if (!disposed) {
                                emit(
                                    mapOf(
                                        "type" to "chunk",
                                        "id" to id,
                                        "samples" to samples,
                                    ),
                                )
                            }
                        }
                    }
                }
                val cancelled = completed.cancelled || jobCancel.get()
                val payload = mapOf(
                    "type" to if (cancelled) "cancelled" else "done",
                    "id" to id,
                    "frames" to completed.frames,
                    "ms" to completed.ms,
                    "first_audio_ms" to completed.firstAudioMs,
                    "chunks" to completed.chunks,
                )
                main.post { if (!disposed) emit(payload) }
            } catch (t: Throwable) {
                Log.e(TAG, "synthesis failed (${t.javaClass.simpleName})")
                main.post {
                    if (!disposed) {
                        emit(
                            mapOf(
                                "type" to "error",
                                "id" to id,
                                "message" to (t.message ?: "Pocket TTS synthesis failed."),
                            ),
                        )
                    }
                }
            } finally {
                currentJob.compareAndSet(id, 0)
                if (activeCancel === jobCancel) activeCancel = null
            }
        }
    }

    private fun cancel(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<Int>("id")
        val matched = id != null && currentJob.get() == id
        if (matched) activeCancel?.set(true)
        result.success(matched)
    }

    private fun close(result: MethodChannel.Result) {
        activeCancel?.set(true)
        closing = true
        executor.execute {
            try {
                synth?.close()
                synth = null
                main.post { result.success(null) }
            } catch (t: Throwable) {
                // Native teardown failure is reported at the method boundary.
                teardownFailed = true
                main.post { result.error("CLOSE_FAILED", "Pocket TTS teardown failed.", null) }
            } finally {
                closing = false
            }
        }
    }

    private fun emit(event: Map<String, Any?>) {
        try {
            methods.invokeMethod("event", event)
        } catch (t: Throwable) {
            Log.w(TAG, "event delivery skipped (${t.javaClass.simpleName})")
        }
    }

    private fun float32Bytes(pcm: FloatArray): ByteArray {
        val bytes = ByteArray(pcm.size * 4)
        val buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        buffer.asFloatBuffer().put(pcm)
        return bytes
    }

    fun dispose() {
        disposed = true
        activeCancel?.set(true)
        methods.setMethodCallHandler(null)
        executor.execute {
            try {
                synth?.close()
            } catch (_: Throwable) {
            }
            synth = null
        }
        executor.shutdown()
    }

    private companion object {
        const val TAG = "KiwiPocketTTS"
    }
}
