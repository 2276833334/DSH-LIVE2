package io.github.ccch1mneyyy.dsh_app.voice

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AudioEffect
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.sqrt

/**
 * Records the microphone as the engine's speech Remote wants it: one canonical 16 kHz mono PCM16 WAV
 * (`dsh-experimental-speech-to-text/wave`: 44-byte header, nothing else).
 *
 * Captures at 16 kHz when the device offers it, otherwise at 48 / 44.1 kHz and resamples on [finish].
 * Reports the input level about every 60 ms and stops capturing by itself after [maxSeconds].
 *
 * [callChannel] 把这次录音摆到通话那条链路上（声纹录入用的就是这条）：
 * - 音频模式切到 [AudioManager.MODE_IN_COMMUNICATION]，没有耳机时路由到外放扬声器，
 *   与 `SpeechPlugin.startCall` 的做法一致；
 * - [AudioRecord] 优先用 [MediaRecorder.AudioSource.VOICE_COMMUNICATION]，
 *   与 `CallCapture` 同一个源、同一套 AEC / 降噪 —— 声纹本来就该在通话那个通道上比；
 * - 结束时（含 discard 与异常分支）一定释放音频效果、恢复原来的音频模式与设备路由，
 *   绝不把系统音频状态留在一个通话模式里。
 */
class WavRecorder(
    private val maxSeconds: Int,
    private val onLevel: (Double) -> Unit,
    private val onLimit: () -> Unit,
    private val onError: () -> Unit,
    private val isCurrentCapture: () -> Boolean = { true },
    private val callChannel: Boolean = false,
    private val context: Context? = null,
) {
    private var record: AudioRecord? = null
    private var thread: Thread? = null
    private var rate = TARGET_RATE
    private val pcm = ByteArrayOutputStream()
    private val captureState = Any()

    /** 通话通道的音频设置：进来时是什么样，出去时原样还回去。 */
    private var audio: AudioManager? = null
    private var previousMode: Int? = null
    private var previousSpeakerphone = false
    private var previousDevice: AudioDeviceInfo? = null
    private var effects = mutableListOf<AudioEffect>()

    @Volatile
    private var running = false
    private var captureError: IOException? = null

    /** The capture's audio session (AudioManager's recording configurations name it); 0 when not recording. */
    val sessionId: Int get() = record?.audioSessionId ?: 0

    /** Opens the microphone and starts capturing; false when it cannot be opened. */
    @SuppressLint("MissingPermission") // VoicePlugin checks RECORD_AUDIO first.
    fun start(): Boolean {
        if (callChannel) enterCallChannel()
        // Some devices refuse the recognition source; the plain mic then.
        // 通话通道要的就是通话那个源：先试 VOICE_COMMUNICATION，再退回识别源与普通麦克风。
        val sources =
            if (callChannel) {
                intArrayOf(
                    MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                    MediaRecorder.AudioSource.VOICE_RECOGNITION,
                    MediaRecorder.AudioSource.MIC,
                )
            } else {
                intArrayOf(MediaRecorder.AudioSource.VOICE_RECOGNITION, MediaRecorder.AudioSource.MIC)
            }
        for (source in sources) for (candidate in intArrayOf(TARGET_RATE, 48000, 44100)) {
            val min = AudioRecord.getMinBufferSize(candidate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            if (min <= 0) continue
            val r = runCatching {
                AudioRecord(
                    source,
                    candidate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    max(min, candidate / 5 * 2), // at least 200 ms
                )
            }.getOrNull() ?: continue
            if (r.state != AudioRecord.STATE_INITIALIZED) {
                r.release()
                continue
            }
            val started = runCatching { r.startRecording() }.isSuccess &&
                r.recordingState == AudioRecord.RECORDSTATE_RECORDING
            if (!started) {
                r.release()
                continue
            }
            record = r
            rate = candidate
            if (callChannel) attachCallEffects(r)
            synchronized(captureState) { running = true }
            thread = Thread({ capture() }, "dsh-voice-recorder").also { it.start() }
            return true
        }
        // 一个都开不起来：通话通道也要原样退回去，不留半截状态。
        leaveCallChannel()
        return false
    }

    /**
     * 进入通话通道：[AudioManager.MODE_IN_COMMUNICATION] + 无耳机时外放到扬声器。
     * 进来之前的样子全部记下来，[leaveCallChannel] 负责原样还回去。
     */
    @Suppress("DEPRECATION")
    private fun enterCallChannel() {
        val am = context?.getSystemService(AudioManager::class.java) ?: return
        audio = am
        previousMode = am.mode
        previousSpeakerphone = am.isSpeakerphoneOn
        runCatching { am.mode = AudioManager.MODE_IN_COMMUNICATION }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val devices = runCatching { am.availableCommunicationDevices }.getOrDefault(emptyList())
            previousDevice = runCatching { am.communicationDevice }.getOrNull()
            val headset = devices.firstOrNull { it.type in HEADSETS }
            val target = if (headset != null) {
                headset
            } else {
                devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            }
            if (target != null) runCatching { am.setCommunicationDevice(target) }
        } else {
            val wired = runCatching {
                am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type in HEADSETS }
            }.getOrDefault(false)
            // 与通话一致：没耳机就外放，有耳机就走耳机。
            runCatching { am.isSpeakerphoneOn = !wired }
        }
    }

    /**
     * 退出通话通道：先放掉音频效果，再把模式和路由还原。
     * 每一处结束路径（finish / discard / 打开失败 / 读出错）都走这里。
     */
    @Suppress("DEPRECATION")
    private fun leaveCallChannel() {
        releaseEffects()
        val am = audio ?: return
        audio = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            runCatching {
                val device = previousDevice
                if (device != null) am.setCommunicationDevice(device) else am.clearCommunicationDevice()
            }
        } else {
            runCatching { am.isSpeakerphoneOn = previousSpeakerphone }
        }
        val mode = previousMode
        previousMode = null
        if (mode != null) runCatching { am.mode = mode }
    }

    /** 与 `CallCapture` 同一套：平台有 AEC / 降噪就开，声纹才和通话时听到的一样。 */
    private fun attachCallEffects(r: AudioRecord) {
        if (runCatching { AcousticEchoCanceler.isAvailable() }.getOrDefault(false)) {
            runCatching { AcousticEchoCanceler.create(r.audioSessionId) }.getOrNull()?.let { effect ->
                runCatching { effect.enabled = true }
                effects += effect
            }
        }
        if (runCatching { NoiseSuppressor.isAvailable() }.getOrDefault(false)) {
            runCatching { NoiseSuppressor.create(r.audioSessionId) }.getOrNull()?.let { effect ->
                runCatching { effect.enabled = true }
                effects += effect
            }
        }
    }

    private fun releaseEffects() {
        for (effect in effects) runCatching { effect.release() }
        effects = mutableListOf()
    }

    private fun capture() {
        val r = record ?: return
        val chunk = ShortArray(rate * 60 / 1000) // ~60 ms
        val bytes = ByteBuffer.allocate(chunk.size * 2).order(ByteOrder.LITTLE_ENDIAN)
        val limit = maxSeconds.toLong() * rate
        val frames = PcmFrames(rate)
        var pcmTap: StreamingPcm.Tap? = null
        var captured = 0L
        while (running) {
            val tap = StreamingPcm.current("dictation")
            val n = try {
                r.read(chunk, 0, chunk.size)
            } catch (error: RuntimeException) {
                failCapture(IOException("Could not read microphone", error))
                break
            }
            if (!running) break
            if (n < 0) {
                failCapture(IOException("Could not read microphone ($n)"))
                break
            }
            if (n == 0) continue
            val take = minOf(n.toLong(), limit - captured).toInt()
            bytes.clear()
            var sum = 0.0
            for (i in 0 until take) {
                val s = chunk[i]
                bytes.putShort(s)
                sum += s.toDouble() * s
            }
            synchronized(pcm) { pcm.write(bytes.array(), 0, take * 2) }
            if (tap !== pcmTap) {
                frames.reset()
                pcmTap = tap
            }
            if (tap != null) frames.consume(chunk, take) { StreamingPcm.offer(tap, it, isCurrentCapture) }
            captured += take
            onLevel(levelOf(sum, take))
            if (captured >= limit) {
                val reached = synchronized(captureState) {
                    if (!running) false else {
                        running = false
                        true
                    }
                }
                if (reached) onLimit()
                break
            }
        }
    }

    private fun failCapture(error: IOException) {
        // stopCapture retires the read before calling AudioRecord.stop(). Its
        // interrupted read must not turn an ordinary stop into a capture error.
        synchronized(captureState) {
            if (!running) return
            captureError = error
            running = false
        }
        // 读出错也把通话通道还回去；stopCapture 还会再来一次，但它是幂等的。
        if (callChannel) leaveCallChannel()
        onError()
    }

    /** RMS in dBFS mapped from -50..-10 dB to 0..1. */
    private fun levelOf(sumOfSquares: Double, count: Int): Double {
        if (count <= 0) return 0.0
        val rms = sqrt(sumOfSquares / count) / 32768.0
        if (rms <= 0.0) return 0.0
        val db = 20 * log10(rms)
        return ((db + 50) / 40).coerceIn(0.0, 1.0)
    }

    /** Stops capturing and returns the WAV, or null when nothing was captured.
     * A failed or still-running capture cannot be returned as a finished recording. */
    fun finish(): ByteArray? {
        if (!stopCapture()) throw IOException("Microphone capture did not stop")
        synchronized(captureState) { captureError }?.let { throw it }
        val raw = synchronized(pcm) { pcm.toByteArray() }
        if (raw.size < 2) return null
        val samples = ShortArray(raw.size / 2)
        ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(samples)
        val pcm16k = if (rate == TARGET_RATE) samples else resample(samples, rate, TARGET_RATE)
        return wav(pcm16k)
    }

    /** Stops capturing and drops the audio. */
    fun discard() {
        stopCapture()
        synchronized(pcm) { pcm.reset() }
    }

    private fun stopCapture(): Boolean {
        synchronized(captureState) { running = false }
        val r = record
        record = null
        runCatching { r?.stop() }
        val t = thread
        runCatching { t?.join(1000) }
        thread = null
        runCatching { r?.release() }
        // 通话通道不管怎么结束都要还回去：效果、模式、路由，一个都不留。
        if (callChannel) leaveCallChannel()
        return t?.isAlive != true
    }

    private fun resample(input: ShortArray, from: Int, to: Int): ShortArray {
        val outLength = (input.size.toLong() * to / from).toInt()
        val out = ShortArray(outLength)
        val step = from.toDouble() / to
        // Averages the source span of each output sample: a cheap low-pass before decimating.
        for (i in 0 until outLength) {
            val start = (i * step).toInt()
            val end = minOf(input.size, max(start + 1, ((i + 1) * step).toInt()))
            var sum = 0L
            for (j in start until end) sum += input[j]
            out[i] = (sum / (end - start)).toInt().toShort()
        }
        return out
    }

    private fun wav(samples: ShortArray): ByteArray {
        val dataLength = samples.size * 2
        val buffer = ByteBuffer.allocate(44 + dataLength).order(ByteOrder.LITTLE_ENDIAN)
        buffer.put("RIFF".toByteArray(Charsets.US_ASCII))
        buffer.putInt(36 + dataLength)
        buffer.put("WAVE".toByteArray(Charsets.US_ASCII))
        buffer.put("fmt ".toByteArray(Charsets.US_ASCII))
        buffer.putInt(16) // PCM fmt chunk size
        buffer.putShort(1.toShort()) // PCM
        buffer.putShort(1.toShort()) // mono
        buffer.putInt(TARGET_RATE)
        buffer.putInt(TARGET_RATE * 2) // byte rate
        buffer.putShort(2.toShort()) // block align
        buffer.putShort(16.toShort()) // bits per sample
        buffer.put("data".toByteArray(Charsets.US_ASCII))
        buffer.putInt(dataLength)
        for (s in samples) buffer.putShort(s)
        return buffer.array()
    }

    private companion object {
        const val TARGET_RATE = 16000

        /** 有线耳机、蓝牙耳机、各类 USB 耳机：有它们就不该外放。 */
        val HEADSETS = setOf(
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_USB_HEADSET,
        )
    }
}
