package com.example.kiwi_companion

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import java.util.concurrent.Executors

/**
 * Native SHA-256 hashing for pinned local model manifests. Verification order
 * and expected/actual comparison stay in Dart; this bridge only accelerates the
 * digest computation off the Flutter UI thread.
 */
class KiwiModelVerifyBridge(messenger: io.flutter.plugin.common.BinaryMessenger) {
    private val methods = MethodChannel(messenger, "kiwi/model_verify")
    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()

    fun setup() {
        methods.setMethodCallHandler { call, result -> handle(call, result) }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "sha256") {
            result.notImplemented()
            return
        }
        val directory = call.argument<String>("directory")
        val rawFiles = call.argument<List<*>>("files")
        if (directory == null || directory.isEmpty() || directory.length > 4096 ||
            directory.contains('\u0000') || rawFiles == null || rawFiles.size !in 1..64) {
            result.error("BAD_REQUEST", "Invalid verification request.", null)
            return
        }
        val base = File(directory).canonicalFile
        if (!base.isDirectory) {
            result.error("MISSING_FILE", "Model directory is unavailable.", null)
            return
        }
        val names = ArrayList<String>(rawFiles.size)
        for (item in rawFiles) {
            if (item !is String || !Regex("^[A-Za-z0-9_.-]{1,128}$").matches(item) ||
                item == "." || item == ".." || item.contains("..")) {
                result.error("BAD_REQUEST", "Invalid model filename.", null)
                return
            }
            val file = File(base, item).canonicalFile
            if (file.parentFile != base) {
                result.error("BAD_REQUEST", "Invalid model path.", null)
                return
            }
            if (!file.isFile) {
                result.error("MISSING_FILE", "Model file missing: $item", null)
                return
            }
            names.add(item)
        }
        executor.execute {
            try {
                val digests = LinkedHashMap<String, String>(names.size)
                for (name in names) digests[name] = digest(File(base, name))
                main.post { result.success(digests) }
            } catch (t: Throwable) {
                main.post {
                    result.error(
                        "VERIFY_FAILED",
                        t.message ?: "Model digest failed.",
                        null,
                    )
                }
            }
        }
    }

    private fun digest(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(64 * 1024)
        FileInputStream(file).use { input ->
            while (true) {
                val count = input.read(buffer)
                if (count <= 0) break
                md.update(buffer, 0, count)
            }
        }
        val bytes = md.digest()
        val out = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            val v = b.toInt() and 0xff
            if (v < 16) out.append('0')
            out.append(v.toString(16))
        }
        return out.toString()
    }

    fun dispose() {
        methods.setMethodCallHandler(null)
        executor.shutdownNow()
    }
}
