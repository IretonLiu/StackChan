package com.example.kiwi_companion

import android.content.Context
import android.util.Half
import com.google.ai.edge.litert.Accelerator
import com.google.ai.edge.litert.CompiledModel
import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import java.util.Random
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Pocket TTS (Kyutai, 100M) on LiteRT CompiledModel.
 *
 * Pocket TTS is a flow-matching LM over continuous 32-dim Mimi latents: per
 * 12.5 Hz frame a 6-layer/1024-wide causal transformer conditions a 6-block
 * AdaLN MLP flow head that turns one Gaussian draw into the next latent
 * (Lagrangian Self Distillation, 1 step — no iterative sampling loop); a 20M
 * tiny Mimi (x16 ConvTranspose upsample + 2-layer transformer + SEANet)
 * decodes latents to 24 kHz audio. The voice is a precomputed prompt KV cache
 * (`pt_voice_*.bin`, repacked from Kyutai's published per-voice states).
 *
 * Four graphs, all stateless with host-side state (the dia2/vibevoice
 * packed-KV pattern):
 *  * `pt_flowlm_step`  — one AR step; packed KV `[1,96,512,64]` in/out.
 *  * `pt_flow_head`    — cond + noise -> latent (LSD time embeds baked in).
 *  * `pt_mimi_dec_tx`  — streaming Mimi decoder transformer: 32 frames of
 *    left context plus 8 new target frames (masked early chunks) and a
 *    smaller runtime attention mask; the 2-layer sliding-window (250)
 *    attention has a stacked 498-position receptive field.
 *  * `pt_mimi_deconly` — SEANet decoder, 16-frame window with 8-frame left
 *    context, verified exact against the 256-frame output.
 *
 * Text chunking, EOS handling and the noise schedule mirror the reference
 * pocket_tts Python package; the sentencepiece unigram tokenizer is ported in
 * [SpTokenizer]. Host-vs-reference parity of every graph and of the full
 * pipeline is checked in scripts/build_pockettts.py.
 */
class PocketTtsSynthesizer(directory: String) : Closeable {

    companion object {
        const val H = 1024               // flow-LM width
        const val HD = 64                // head dim
        const val NH = 16                // heads
        const val LAYERS = 6
        const val G = LAYERS * NH        // packed KV groups
        const val PMAX = 512             // KV capacity: voice + text + audio frames
        const val LDIM = 32              // Mimi latent dim
        const val THETA = 10000.0

        const val UPS = 16               // 12.5 Hz -> 200 Hz
        const val MIMI_D = 512
        const val TX_PAYLOAD = 40        // streaming dec_tx payload frames
        const val TX_INPUT = TX_PAYLOAD + 1
        const val TX_CONTEXT = 32        // left context for the 2-layer transformer
        const val TX_NEW = 8             // target frames per streaming call
        const val TX_SEQ = TX_PAYLOAD * UPS
        const val TX_OUT_SAMPLES = TX_NEW * UPS
        const val DEC_FRAMES = 256       // max feature history for one chunk
        const val DEC_WINDOW = 16        // streaming SEANet window frames
        const val DEC_CONTEXT = 8        // left-context frames, verified exact
        const val S_DEC = DEC_WINDOW * UPS
        const val FEAT_HIST = DEC_FRAMES * UPS
        const val SPF = 1920             // samples per 12.5 Hz frame
        const val SAMPLE_RATE = 24000

        // Generation defaults from the english config / pocket_tts defaults.
        const val TEMP = 0.3f
        const val EOS_THRESHOLD = -4.0f
        const val MAX_TOKENS_PER_CHUNK = 50
        const val TOKENS_PER_SECOND = 3.0
        const val GEN_SECONDS_PADDING = 2.0
        const val FRAME_RATE = 12.5
        const val STREAM_FRAMES = 8
        const val MASK_NEG = -1e4f

        // step + flow head fused into one graph with one output tensor: on
        // Mali the per-frame cost is dispatch/sync-bound, and two invocations
        // plus four readbacks per frame cost more than the math itself.
        const val LM = "pt_flowlm_fused_fp16.tflite"
        const val PREFILL = "pt_flowlm_prefill_fp16.tflite"
        const val PREFILL_MAX = 32
        const val DEC_TX = "pt_mimi_dec_tx_fp16.tflite"
        const val DECONLY = "pt_mimi_deconly_fp16.tflite"
        const val EMBED = "pt_embed_f16.bin"
        const val INPUT_LINEAR = "pt_input_linear_f32.bin"
        const val BOS = "pt_bos_input_f32.bin"
        const val NEUTRAL = "pt_neutral_latent_f32.bin"
        const val TOKENIZER = "pt_tokenizer.tsv"

        // CC-BY-4.0 (alba-mackenna, VCTK) and CC0 (voice-donations, voice-zero)
        // voices only; the CC-BY-NC ones (expresso, ears) are not bundled.
        val VOICES = listOf("alba", "marius", "javert", "charles", "mary", "eve")
    }

    private val modelDir = File(directory).also {
        require(directory.isNotEmpty() && directory.length <= 4096 && !directory.contains('\u0000')) {
            "Invalid model directory"
        }
        require(it.isDirectory) { "Pocket TTS model directory is unavailable" }
    }
    private var closed = false

    private fun path(name: String): File {
        val f = File(modelDir, name)
        check(f.exists()) { "Missing $name — push files first: scripts/install_to_device.sh" }
        return f
    }

    private val gpuCacheDir = File(modelDir, ".gpu_cache").also { it.mkdirs() }

    // Debug overrides, read from the files dir (comma/newline-separated keys:
    // lm, dectx, dec). `force_cpu.txt` pins graphs to CPU; `force_fp32.txt`
    // keeps them on the GPU but at FP32 compute precision (the delegate's
    // default is fp16). Placement experiments only; absent in normal use.
    private fun overrideSet(file: String): Set<String> =
        File(modelDir, file).takeIf { it.exists() }
            ?.readText()?.split(',', '\n')?.map { it.trim() }?.filter { it.isNotEmpty() }
            ?.toSet() ?: emptySet()

    private val forceCpu = overrideSet("force_cpu.txt")
    private val forceFp32 = overrideSet("force_fp32.txt")

    /** Compile on GPU; fall back to CPU (fp16 weights dequantize to fp32 there). */
    private fun load(name: String, key: String): Pair<CompiledModel, String> {
        val p = path(name).absolutePath
        val started = System.nanoTime()
        fun done(model: CompiledModel, placement: String): Pair<CompiledModel, String> {
            val ms = (System.nanoTime() - started) / 1_000_000
            android.util.Log.i("KiwiPocketTTS", "load $key placement=$placement ms=$ms")
            return model to placement
        }
        if (key in forceCpu) {
            return done(CompiledModel.create(p, CompiledModel.Options(Accelerator.CPU), null), "CPU*")
        }
        return try {
            val file = path(name)
            val cacheOpts = { fp32: Boolean ->
                val opts = CompiledModel.Options(Accelerator.GPU)
                opts.gpuOptions = CompiledModel.GpuOptions(
                    precision = if (fp32) CompiledModel.GpuOptions.Precision.FP32
                    else CompiledModel.GpuOptions.Precision.DEFAULT,
                    serializationDir = gpuCacheDir.absolutePath,
                    modelCacheKey = "${file.name}:${file.length()}:${file.lastModified()}",
                    serializeProgramCache = true,
                )
                opts
            }
            if (key in forceFp32) {
                done(CompiledModel.create(p, cacheOpts(true), null), "GPU32")
            } else {
                done(CompiledModel.create(p, cacheOpts(false), null), "GPU")
            }
        } catch (e: Throwable) {
            done(CompiledModel.create(p, CompiledModel.Options(Accelerator.CPU), null), "CPU")
        }
    }

    // The Mimi decoder transformer's GPU output is corrupted on the tested
    // phone (Xclipse; corr ~0.51 / ~1 dB SNR vs CPU, FP32 does not help) and
    // on Mali. Keep it on CPU by default; diagnostics can still opt into GPU
    // with force_gpu.txt containing "dectx".
    private val forceGpu = overrideSet("force_gpu.txt")
    // LM stays on GPU by default; CPU4 LM passes offline ASR checks but
    // sounded harsh/noisy on the physical pet, so keep it diagnostic-only.
    private val lmP = load(LM, "lm")
    // The Xclipse GPU delegate also corrupts the prefill transformer output
    // (same class of problem as dectx); keep it on CPU by default.
    private val prefillP =
        if ("prefill" in forceGpu) load(PREFILL, "prefill")
        else {
            val started = System.nanoTime()
            val options = CompiledModel.Options(Accelerator.CPU)
            options.cpuOptions = CompiledModel.CpuOptions(numThreads = 4)
            val model = CompiledModel.create(
                path(PREFILL).absolutePath, options, null
            )
            android.util.Log.i(
                "KiwiPocketTTS",
                "load prefill placement=CPU4 ms=${(System.nanoTime() - started) / 1_000_000}",
            )
            model to "CPU4"
        }
    private val dectxP =
        if ("dectx" in forceGpu) load(DEC_TX, "dectx")
        else {
            val started = System.nanoTime()
            val options = CompiledModel.Options(Accelerator.CPU)
            options.cpuOptions = CompiledModel.CpuOptions(numThreads = 4)
            val model = CompiledModel.create(
                path(DEC_TX).absolutePath, options, null
            )
            android.util.Log.i(
                "KiwiPocketTTS",
                "load dectx placement=CPU4 ms=${(System.nanoTime() - started) / 1_000_000}",
            )
            model to "CPU4"
        }
    private val deconlyP = load(DECONLY, "dec")
    private val lm = lmP.first
    private val prefill = prefillP.first
    private val dectx = dectxP.first
    private val deconly = deconlyP.first

    /** e.g. "lm:GPU lm_prefill:GPU dectx:CPU dec:GPU" — shown in UI status. */
    val placements =
        "lm:${lmP.second} lm_prefill:${prefillP.second} dectx:${dectxP.second} dec:${deconlyP.second}"

    private val lmIn = lm.createInputBuffers()
    private val lmOut = lm.createOutputBuffers()
    private val prefillIn = prefill.createInputBuffers()
    private val prefillOut = prefill.createOutputBuffers()
    private val dectxIn = dectx.createInputBuffers()
    private val dectxOut = dectx.createOutputBuffers()
    private val deconlyIn = deconly.createInputBuffers()
    private val deconlyOut = deconly.createOutputBuffers()

    // ---- host assets ------------------------------------------------------
    private val embChannel = RandomAccessFile(path(EMBED), "r").channel
    private val embMap = embChannel
        .map(FileChannel.MapMode.READ_ONLY, 0, embChannel.size()).order(ByteOrder.LITTLE_ENDIAN)
    private val inputLinear = readF32(path(INPUT_LINEAR))      // [1024, 32] row-major
    private val bosInput = readF32(path(BOS))                  // [1024]
    private val neutral = readF32(path(NEUTRAL))               // [32]
    val tokenizer = SpTokenizer(path(TOKENIZER))

    private val endTokens: Set<Int>
    private val fallbackTokens: Set<Int>

    init {
        endTokens = tokenizer.encode(".!...?").drop(1).toSet()
        fallbackTokens = tokenizer.encode(",;:").drop(1).toSet()
    }

    // ---- host state -------------------------------------------------------
    private val pk = FloatArray(G * PMAX * HD)
    private val pv = FloatArray(G * PMAX * HD)
    private val mask = FloatArray(NH * (PMAX + 1))
    private var pos = 0

    private var voiceName = ""
    private var voiceK = FloatArray(0)
    private var voiceV = FloatArray(0)
    private var voiceLen = 0

    private val cosArr = FloatArray(HD)
    private val sinArr = FloatArray(HD)
    private val prefillX = FloatArray(PREFILL_MAX * H)
    private val prefillCos = FloatArray(PREFILL_MAX * HD)
    private val prefillSin = FloatArray(PREFILL_MAX * HD)
    private val prefillMask = FloatArray(PREFILL_MAX * (PMAX + PREFILL_MAX))
    private val invFreq = DoubleArray(HD / 2) { 1.0 / Math.pow(THETA, it / 32.0) }
    private val rnd = Random()

    data class Result(
        val audio: FloatArray,
        val frames: Int,
        val ms: Long,
        val firstAudioMs: Long = -1,
        val chunks: Int = 1,
        val cancelled: Boolean = false,
    )

    private data class GenerationOutcome(val frames: Int, val cancelled: Boolean)

    /** Load a repacked voice state: int32 T, then k and v as fp16 `[96][T][64]`. */
    fun loadVoice(name: String) {
        if (name == voiceName) return
        val bb = ByteBuffer.wrap(path("pt_voice_$name.bin").readBytes())
            .order(ByteOrder.LITTLE_ENDIAN)
        val t = bb.int
        check(t <= PMAX) { "voice state longer than KV capacity: $t > $PMAX" }
        val n = G * t * HD
        val k = FloatArray(n) { Half.toFloat(bb.short) }
        val v = FloatArray(n) { Half.toFloat(bb.short) }
        voiceK = k; voiceV = v; voiceLen = t; voiceName = name
    }

    private fun resetToVoice() {
        pk.fill(0f); pv.fill(0f)
        for (g in 0 until G) {
            System.arraycopy(voiceK, g * voiceLen * HD, pk, g * PMAX * HD, voiceLen * HD)
            System.arraycopy(voiceV, g * voiceLen * HD, pv, g * PMAX * HD, voiceLen * HD)
        }
        mask.fill(MASK_NEG)
        for (h in 0 until NH) {
            val base = h * (PMAX + 1)
            for (p in 0 until voiceLen) mask[base + p] = 0f
            mask[base + PMAX] = 0f                        // current token, concatenated at tail
        }
        pos = voiceLen
    }

    // ---- small host math --------------------------------------------------
    private fun fillEmbRow(id: Int, out: FloatArray, offset: Int) {
        var b = id * H * 2
        for (j in 0 until H) {
            out[offset + j] = Half.toFloat(embMap.getShort(b))
            b += 2
        }
    }

    private fun embRow(id: Int): FloatArray {
        val out = FloatArray(H)
        fillEmbRow(id, out, 0)
        return out
    }

    /** Process prompt tokens through the causal transformer in fixed batches
     *  of up to PREFILL_MAX (same math as one-token replay, far fewer calls). */
    private fun prefillTokens(ids: IntArray) {
        if (ids.isEmpty()) return
        check(pos + ids.size <= PMAX) { "KV cache overflow at $pos" }
        var start = 0
        while (start < ids.size) {
            val count = minOf(PREFILL_MAX, ids.size - start)
            prefillChunk(ids, start, count)
            start += count
        }
    }

    private fun prefillChunk(ids: IntArray, offset: Int, count: Int) {
        check(pos + count <= PMAX) { "KV cache overflow at $pos" }
        java.util.Arrays.fill(prefillX, 0f)
        for (t in 0 until count) fillEmbRow(ids[offset + t], prefillX, t * H)
        for (t in 0 until PREFILL_MAX) {
            val base = t * HD
            val p = pos + t
            for (j in 0 until HD / 2) {
                val ang = p * invFreq[j]
                val c = cos(ang).toFloat()
                val s = sin(ang).toFloat()
                prefillCos[base + j] = c
                prefillCos[base + j + HD / 2] = c
                prefillSin[base + j] = s
                prefillSin[base + j + HD / 2] = s
            }
        }
        val keyCount = PMAX + PREFILL_MAX
        java.util.Arrays.fill(prefillMask, MASK_NEG)
        for (t in 0 until count) {
            val row = t * keyCount
            java.util.Arrays.fill(prefillMask, row, row + pos, 0f)
            java.util.Arrays.fill(prefillMask, row + PMAX, row + PMAX + t + 1, 0f)
        }
        prefillIn[0].writeFloat(prefillX)
        prefillIn[1].writeFloat(prefillCos)
        prefillIn[2].writeFloat(prefillSin)
        prefillIn[3].writeFloat(prefillMask)
        prefillIn[4].writeFloat(pk)
        prefillIn[5].writeFloat(pv)
        prefill.run(prefillIn, prefillOut)
        val ko = prefillOut[0].readFloat()
        val vo = prefillOut[1].readFloat()
        val strideG = PREFILL_MAX * HD
        for (g in 0 until G) {
            val src = g * strideG
            val dst = g * PMAX * HD + pos * HD
            System.arraycopy(ko, src, pk, dst, count * HD)
            System.arraycopy(vo, src, pv, dst, count * HD)
        }
        for (h in 0 until NH) {
            val base = h * (PMAX + 1)
            for (t in 0 until count) mask[base + pos + t] = 0f
        }
        pos += count
    }

    private fun projectLatent(lat: FloatArray): FloatArray {
        val out = FloatArray(H)
        for (o in 0 until H) {
            var acc = 0f
            val row = o * LDIM
            for (i in 0 until LDIM) acc += inputLinear[row + i] * lat[i]
            out[o] = acc
        }
        return out
    }

    private fun ropeFill(p: Int) {
        for (j in 0 until HD / 2) {
            val ang = p * invFreq[j]
            val c = cos(ang).toFloat(); val s = sin(ang).toFloat()
            cosArr[j] = c; cosArr[j + HD / 2] = c
            sinArr[j] = s; sinArr[j + HD / 2] = s
        }
    }

    private val zeroNoise = FloatArray(LDIM)

    /**
     * One fused frame: flow-LM step + flow head in a single invocation.
     * Output layout: eos(1) | latent(32) | new-k(96*64) | new-v(96*64).
     * Returns (latent, eosLogit) and appends this step's K/V at [pos].
     * Text prompting passes zero noise and ignores the latent.
     */
    private fun step(emb: FloatArray, noise: FloatArray): Pair<FloatArray, Float> {
        check(pos < PMAX) { "KV cache overflow at $pos" }
        ropeFill(pos)
        lmIn[0].writeFloat(emb)
        lmIn[1].writeFloat(cosArr)
        lmIn[2].writeFloat(sinArr)
        lmIn[3].writeFloat(mask)
        lmIn[4].writeFloat(pk)
        lmIn[5].writeFloat(pv)
        lmIn[6].writeFloat(noise)
        lm.run(lmIn, lmOut)
        val out = lmOut[0].readFloat()
        val eos = out[0]
        val latent = out.copyOfRange(1, 1 + LDIM)
        val kvBase = 1 + LDIM
        for (g in 0 until G) {
            System.arraycopy(out, kvBase + g * HD, pk, g * PMAX * HD + pos * HD, HD)
            System.arraycopy(out, kvBase + G * HD + g * HD, pv, g * PMAX * HD + pos * HD, HD)
        }
        for (h in 0 until NH) mask[h * (PMAX + 1) + pos] = 0f
        pos++
        return latent to eos
    }

    private inner class StreamDecoder {
        private val featHist = FloatArray(MIMI_D * FEAT_HIST)
        private val featWin = FloatArray(MIMI_D * S_DEC)
        private val txLat = FloatArray(TX_INPUT * LDIM)
        private val txBias = FloatArray(TX_SEQ)
        private var decodedFrames = 0
        var lastTxMs = 0L
            private set
        var lastSeanetMs = 0L
            private set

        private fun fillNeutralBlock() {
            for (i in 0 until TX_INPUT) {
                System.arraycopy(neutral, 0, txLat, i * LDIM, LDIM)
            }
        }

        fun decodeUpTo(latents: List<FloatArray>, total: Int): FloatArray {
            val end = minOf(total, DEC_FRAMES)
            if (end <= decodedFrames) return FloatArray(0)
            val from = decodedFrames
            val newCount = end - from
            check(newCount in 1..TX_NEW) { "dec_tx window overflow: $newCount" }

            fillNeutralBlock()
            val ctxCount = minOf(TX_CONTEXT, from)
            val ctxStart = from - ctxCount
            val v0 = TX_CONTEXT - ctxCount
            if (v0 == 0 && ctxStart > 0) {
                System.arraycopy(latents[ctxStart - 1], 0, txLat, 0, LDIM)
            }
            for (j in 0 until ctxCount) {
                System.arraycopy(
                    latents[ctxStart + j], 0,
                    txLat, (1 + v0 + j) * LDIM, LDIM,
                )
            }
            for (j in 0 until newCount) {
                System.arraycopy(
                    latents[from + j], 0,
                    txLat, (1 + TX_CONTEXT + j) * LDIM, LDIM,
                )
            }
            txBias.fill(MASK_NEG)
            val validStart = v0 * UPS
            val validEnd = (TX_CONTEXT + newCount) * UPS
            for (pos in validStart until validEnd) txBias[pos] = 0f
            val txStarted = System.nanoTime()
            dectxIn[0].writeFloat(txLat)
            dectxIn[1].writeFloat(txBias)
            dectx.run(dectxIn, dectxOut)
            val out = dectxOut[0].readFloat()
            lastTxMs = (System.nanoTime() - txStarted) / 1_000_000
            val take = newCount * UPS
            for (c in 0 until MIMI_D) {
                System.arraycopy(
                    out, c * TX_OUT_SAMPLES,
                    featHist, c * FEAT_HIST + from * UPS,
                    take,
                )
            }

            val windowStart = maxOf(0, from - DEC_CONTEXT)
            val count = end - windowStart
            check(count <= DEC_WINDOW) { "stream decode window overflow: $count" }
            featWin.fill(0f)
            for (c in 0 until MIMI_D) {
                System.arraycopy(
                    featHist, c * FEAT_HIST + windowStart * UPS,
                    featWin, c * S_DEC, count * UPS,
                )
            }
            val seanetStarted = System.nanoTime()
            deconlyIn[0].writeFloat(featWin)
            deconly.run(deconlyIn, deconlyOut)
            val wav = deconlyOut[0].readFloat()
            lastSeanetMs = (System.nanoTime() - seanetStarted) / 1_000_000
            val offset = from - windowStart
            val result = FloatArray(newCount * SPF) {
                wav[(offset * SPF) + it].coerceIn(-1f, 1f)
            }
            decodedFrames = end
            return result
        }
    }

    /** Stream decoded PCM callbacks while generating a speech response. */
    fun synthesizeStreaming(
        text: String,
        voice: String,
        isCancelled: () -> Boolean = { false },
        onChunk: (FloatArray) -> Unit,
    ): Result {
        val t0 = System.nanoTime()
        if (isCancelled()) return Result(FloatArray(0), 0, 0, cancelled = true)
        loadVoice(voice)
        val audio = ArrayList<FloatArray>()
        var frames = 0
        var chunkCount = 0
        var firstAudioMs = -1L
        var cancelled = false
        val chunks = splitIntoBestSentences(text)
        for (chunk in chunks) {
            if (isCancelled()) { cancelled = true; break }
            val (prepared, eosGuess) = prepareTextPrompt(chunk)
            val ids = tokenizer.encode(prepared)
            val outcome = generateChunkStreaming(ids, eosGuess + 2, t0, isCancelled) { pcm ->
                if (pcm.isNotEmpty() && !isCancelled()) {
                    if (firstAudioMs < 0) firstAudioMs = (System.nanoTime() - t0) / 1_000_000
                    chunkCount++
                    onChunk(pcm)
                    audio.add(pcm)
                }
            }
            frames += outcome.frames
            if (outcome.cancelled || isCancelled()) { cancelled = true; break }
            android.util.Log.i("KiwiPocketTTS", "chunk: ${ids.size} tokens -> ${outcome.frames} frames")
        }
        val total = audio.sumOf { it.size }
        val out = FloatArray(total)
        var o = 0
        for (a in audio) { System.arraycopy(a, 0, out, o, a.size); o += a.size }
        return Result(out, frames, (System.nanoTime() - t0) / 1_000_000, firstAudioMs, chunkCount, cancelled)
    }

    private fun generateChunkStreaming(
        ids: IntArray,
        framesAfterEos: Int,
        startNs: Long,
        isCancelled: () -> Boolean,
        onChunk: (FloatArray) -> Unit,
    ): GenerationOutcome {
        resetToVoice()
        if (isCancelled()) return GenerationOutcome(0, true)
        val prefillStarted = System.nanoTime()
        prefillTokens(ids)
        val prefillMs = (System.nanoTime() - prefillStarted) / 1_000_000
        if (isCancelled()) return GenerationOutcome(0, true)
        val estimate = ceil((ids.size / TOKENS_PER_SECOND + GEN_SECONDS_PADDING) * FRAME_RATE)
        val maxGen = minOf(estimate.toInt(), PMAX - pos - 1)
        val latents = ArrayList<FloatArray>(maxGen)
        var emb = bosInput
        var eosStep = -1
        val streamDecoder = StreamDecoder()
        var cancelled = false
        var chunkStepNs = 0L
        for (g in 0 until maxGen) {
            if (isCancelled()) { cancelled = true; break }
            val noise = FloatArray(LDIM) {
                (rnd.nextGaussian() * sqrt(TEMP.toDouble())).toFloat()
            }
            val stepStarted = System.nanoTime()
            val (lat, eosLogit) = step(emb, noise)
            chunkStepNs += System.nanoTime() - stepStarted
            if (eosLogit > EOS_THRESHOLD && eosStep < 0) eosStep = g
            if (eosStep >= 0 && g >= eosStep + framesAfterEos) break
            latents.add(lat)
            emb = projectLatent(lat)
            if (latents.size % STREAM_FRAMES == 0) {
                if (isCancelled()) { cancelled = true; break }
                val decodeStarted = System.nanoTime()
                val pcm = streamDecoder.decodeUpTo(latents, latents.size)
                val decodeMs = (System.nanoTime() - decodeStarted) / 1_000_000
                if (pcm.isNotEmpty() && !isCancelled()) {
                    val atMs = (System.nanoTime() - startNs) / 1_000_000
                    android.util.Log.i(
                        "KiwiPocketTTS",
                        "stream_chunk frames=${latents.size} samples=${pcm.size} at_ms=$atMs " +
                            "prefill_ms=$prefillMs step_ms=${chunkStepNs / 1_000_000} " +
                            "decode_ms=$decodeMs tx_ms=${streamDecoder.lastTxMs} " +
                            "seanet_ms=${streamDecoder.lastSeanetMs}",
                    )
                    onChunk(pcm)
                }
                chunkStepNs = 0L
            }
        }
        if (!cancelled && !isCancelled() && latents.isNotEmpty()) {
            val decodeStarted = System.nanoTime()
            val tail = streamDecoder.decodeUpTo(latents, latents.size)
            val decodeMs = (System.nanoTime() - decodeStarted) / 1_000_000
            if (tail.isNotEmpty()) {
                val atMs = (System.nanoTime() - startNs) / 1_000_000
                android.util.Log.i(
                    "KiwiPocketTTS",
                    "stream_chunk frames=${latents.size} samples=${tail.size} at_ms=$atMs " +
                        "prefill_ms=$prefillMs step_ms=${chunkStepNs / 1_000_000} " +
                        "decode_ms=$decodeMs tx_ms=${streamDecoder.lastTxMs} " +
                        "seanet_ms=${streamDecoder.lastSeanetMs}",
                )
                onChunk(tail)
            }
        }
        if (!cancelled && isCancelled()) cancelled = true
        return GenerationOutcome(latents.size, cancelled)
    }

    private fun generateChunk(ids: IntArray, framesAfterEos: Int): List<FloatArray> {
        resetToVoice()
        for (id in ids) step(embRow(id), zeroNoise)
        val estimate = ceil((ids.size / TOKENS_PER_SECOND + GEN_SECONDS_PADDING) * FRAME_RATE)
        val maxGen = minOf(estimate.toInt(), PMAX - pos - 1)
        val latents = ArrayList<FloatArray>(maxGen)
        var emb = bosInput
        var eosStep = -1
        for (g in 0 until maxGen) {
            val noise = FloatArray(LDIM) {
                (rnd.nextGaussian() * sqrt(TEMP.toDouble())).toFloat()
            }
            val (lat, eosLogit) = step(emb, noise)
            if (eosLogit > EOS_THRESHOLD && eosStep < 0) eosStep = g
            if (eosStep >= 0 && g >= eosStep + framesAfterEos) break
            latents.add(lat)
            emb = projectLatent(lat)
        }
        return latents
    }

    // ---- text preparation (ports of pocket_tts.models.tts_model) ----------

    /** prepare_text_prompt: normalize whitespace/case/punctuation; guess EOS tail. */
    internal fun prepareTextPrompt(raw: String): Pair<String, Int> {
        var text = raw.trim()
        require(text.isNotEmpty()) { "Text prompt cannot be empty" }
        text = text.replace('\n', ' ').replace('\r', ' ').replace("  ", " ")
        val words = text.trim().split(Regex("\\s+")).size
        val guess = if (words <= 4) 3 else 1
        if (!text[0].isUpperCase()) text = text[0].uppercaseChar() + text.substring(1)
        if (text.last().isLetterOrDigit()) text += "."
        return text to guess
    }

    /** split_into_best_sentences: sentence segments greedily packed <=50 tokens. */
    internal fun splitIntoBestSentences(raw: String): List<String> {
        val (prepared, _) = prepareTextPrompt(raw)
        val tokens = tokenizer.encode(prepared.trim()).toList()

        fun boundaries(list: List<Int>, marks: Set<Int>): List<Int> {
            val idx = ArrayList<Int>()
            idx.add(0)
            var prevWasBoundary = false
            for ((i, tok) in list.withIndex()) {
                if (tok in marks) prevWasBoundary = true
                else {
                    if (prevWasBoundary) idx.add(i)
                    prevWasBoundary = false
                }
            }
            idx.add(list.size)
            return idx
        }

        fun segments(list: List<Int>, idx: List<Int>): List<Pair<Int, String>> =
            (0 until idx.size - 1).map { i ->
                val part = list.subList(idx[i], idx[i + 1])
                part.size to tokenizer.decode(part)
            }

        val sentences = segments(tokens, boundaries(tokens, endTokens))
        val refined = ArrayList<Pair<Int, String>>()
        for ((n, textSeg) in sentences) {
            if (n <= MAX_TOKENS_PER_CHUNK) { refined.add(n to textSeg); continue }
            val sub = tokenizer.encode(textSeg.trim()).toList()
            val subSegs = segments(sub, boundaries(sub, fallbackTokens))
            if (subSegs.size > 1) refined.addAll(subSegs) else refined.add(n to textSeg)
        }

        val chunks = ArrayList<String>()
        var current = ""
        var count = 0
        for ((n, sentence) in refined) {
            when {
                current.isEmpty() -> { current = sentence; count = n }
                count + n > MAX_TOKENS_PER_CHUNK -> {
                    chunks.add(current.trim()); current = sentence; count = n
                }
                else -> { current += " $sentence"; count += n }
            }
        }
        if (current.isNotEmpty()) chunks.add(current.trim())
        return chunks
    }

    override fun close() {
        if (closed) return
        closed = true
        listOf(lmIn, lmOut, prefillIn, prefillOut, dectxIn, dectxOut, deconlyIn, deconlyOut)
            .forEach { l -> l.forEach { it.close() } }
        lm.close(); prefill.close(); dectx.close(); deconly.close(); embChannel.close()
    }

    private fun readF32(f: File): FloatArray {
        val b = f.readBytes()
        val bb = ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN)
        return FloatArray(b.size / 4) { bb.float }
    }
}
