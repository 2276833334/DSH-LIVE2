package io.github.ccch1mneyyy.dsh_app.speech

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.github.ccch1mneyyy.dsh_app.nativemedia.MicArbiter
import io.github.ccch1mneyyy.dsh_app.nativemedia.NativeTrial
import io.github.ccch1mneyyy.dsh_app.nativemedia.SpeechGates
import io.github.ccch1mneyyy.dsh_app.nativemedia.TurnPause

/**
 * Speech audio for 朗读 and 语音通话: MethodChannel `dsh/speech` (lib/speech/speech_audio.dart).
 *
 * Playback — one [PcmStream] at a time: `open` {id, rate, call, levels}, `write` {id, bytes} (answers
 * the bytes waiting to play, -1 when the stream is gone), `waiting` {id}, `end` {id}, `stop`. Opening a stream stops the one before. A `call` stream plays as voice
 * communication (so the echo canceller hears it); others as media, ducking other apps.
 *
 * Calls — `callStart` {bargeIn, pause, duckOnOver?} answers "ok", "permission" or "microphone";
 * `callStop`; `callMute`
 * {on}; `callBargeIn` {on}; `callPause` {pause: quick|normal|patient}; `callPlaying` {on} (another player of the app's voice, such as the phone's
 * own text-to-speech, started or stopped); `callSpeaker` {on}. A call holds the app's one microphone
 * ([MicArbiter]) and puts audio in communication mode, on the loudspeaker unless a headset is there;
 * the screen stays on meanwhile. The microphone keeps working in another app through
 * [VoiceCallService], a microphone-typed foreground service started after the call key and
 * RECORD_AUDIO: "ok" means both that it went foreground and that the recorder opened.
 *
 * Events come back as `event` calls with a `type`: `play` {what: start|done|stopped|error, id},
 * `playLevel` {id, value}, `speechStart` {over}, `utterance` {wav, ms}, `micLevel` {value},
 * `callError` {reason}, `callHangUp` (the notification's hang-up key or an outside stop of the
 * service; the microphone and her voice are already stopped when it goes out). When the person
 * speaks over a call stream with barge-in on, the stream is stopped here before `speechStart` goes
 * out, so the voice stops at once.
 */
class SpeechPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private lateinit var methods: MethodChannel
    private lateinit var context: Context
    private val main = Handler(Looper.getMainLooper())
    private val audio by lazy { context.getSystemService(AudioManager::class.java) }

    private var stream: PcmStream? = null
    private var focus: AudioFocusRequest? = null

    private var capture: CallCapture? = null
    private var mic = 0
    private var previousMode: Int? = null
    private var speaker = true
    private var externalPlaying = false

    /** 四期: whether her voice is turned down here, before Dart hears of it, when the person
     *  speaks over her. On is what every call had until 四期; a realtime call starts with
     *  `callStart`'s own `duckOnOver: false`, because a sound over her is no evidence of
     *  anything there and nothing is to be turned down for it. Written after [resetCall] in
     *  [startCall] — the reset restores the default, so the choice has to come with the start
     *  itself and is applied before any capture. Volatile: read on the capture thread, written
     *  on the main one. */
    @Volatile private var duckOnOver = true
    private var activity: ActivityPluginBinding? = null

    /** The call generation: starting or ending a call moves it, so a late answer from an earlier
     *  start (the service's handshake) is dropped instead of touching the call that exists now. */
    private var callGen = 0

    /** A call was asked for and is still waiting on the service: it has no capture yet. */
    private var callPending = false

    /** The token [VoiceCallService] gave the call's start and its hang-up key, 0 without a call. */
    private var callToken = 0

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods.setMethodCallHandler(null)
        stream?.stop()
        stream = null
        endCall()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        if (capture != null) keepScreenOn(true)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        keepScreenOn(false)
        activity = null
    }

    private fun keepScreenOn(on: Boolean) {
        val window = activity?.activity?.window ?: return
        runCatching {
            if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "open" -> result.success(open(call))
            "write" -> {
                val id = call.argument<String>("id")
                val bytes = call.argument<ByteArray>("bytes")
                val s = stream
                result.success(if (s != null && s.id == id && bytes != null) s.write(bytes) else -1L)
            }
            "waiting" -> {
                val s = stream
                result.success(if (s != null && s.id == call.argument<String>("id")) s.waiting() else -1L)
            }
            "end" -> {
                val s = stream
                if (s != null && s.id == call.argument<String>("id")) s.end()
                result.success(null)
            }
            "stop" -> {
                stream?.stop()
                result.success(null)
            }
            "duck" -> {
                val s = stream
                if (s != null && s.id == call.argument<String>("id")) s.duck(call.argument<Boolean>("on") == true)
                result.success(null)
            }
            "callStart" -> startCall(
                call.argument<Boolean>("bargeIn") ?: true,
                TurnPause.of(call.argument<String>("pause")),
                call.argument<Boolean>("duckOnOver") ?: true,
                result,
            )
            "callPause" -> {
                capture?.pause = TurnPause.of(call.argument<String>("pause"))
                result.success(null)
            }
            "callStop" -> {
                endCall()
                result.success(null)
            }
            "callMute" -> {
                capture?.muted = call.argument<Boolean>("on") == true
                result.success(null)
            }
            "callBargeIn" -> {
                capture?.bargeIn = call.argument<Boolean>("on") != false
                result.success(null)
            }
            "callPlaying" -> {
                externalPlaying = call.argument<Boolean>("on") == true
                syncPlaying()
                result.success(null)
            }
            "callSpeaker" -> {
                speaker = call.argument<Boolean>("on") != false
                if (capture != null) route()
                result.success(speaker)
            }
            "installedAppLabels" -> result.success(installedAppLabels())
            else -> result.notImplemented()
        }
    }

    // ── Playback ──────────────────────────────────────────────────────────

    private fun open(call: MethodCall): Boolean {
        val id = call.argument<String>("id") ?: return false
        val rate = call.argument<Int>("rate") ?: 24000
        val forCall = call.argument<Boolean>("call") == true
        val levels = call.argument<Boolean>("levels") == true
        stream?.stop()
        val s = PcmStream(id, rate, forCall, levels, main, streamListener)
        if (!s.open()) return false
        stream = s
        if (!forCall && !requestFocus()) {
            s.stop()
            return false
        }
        return true
    }

    private val streamListener = object : PcmStream.Listener {
        override fun onStart(stream: PcmStream) {
            send("play", "what" to "start", "id" to stream.id)
            syncPlaying()
        }

        override fun onLevel(stream: PcmStream, value: Double, playedBytes: Long) {
            if (playedBytes >= 0L) {
                send("playLevel", "id" to stream.id, "value" to value, "playedBytes" to playedBytes)
            } else {
                send("playLevel", "id" to stream.id, "value" to value)
            }
        }

        override fun onDone(stream: PcmStream) = ended(stream, "done")

        override fun onStopped(stream: PcmStream) = ended(stream, "stopped")

        override fun onError(stream: PcmStream, reason: String) = ended(stream, "error")
    }

    private fun ended(s: PcmStream, what: String) {
        if (stream === s) {
            stream = null
            abandonFocus()
        }
        send("play", "what" to what, "id" to s.id)
        syncPlaying()
    }

    private fun requestFocus(): Boolean {
        val am = audio ?: return true
        val request = focus ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            .setOnAudioFocusChangeListener { change ->
                if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
                    main.post { stream?.takeIf { !it.call }?.stop() }
                }
            }
            .build()
            .also { focus = it }
        return am.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    private fun abandonFocus() {
        val request = focus ?: return
        focus = null
        runCatching { audio?.abandonAudioFocusRequest(request) }
    }

    // ── Calls ─────────────────────────────────────────────────────────────

    /**
     * A call starts on a microphone-typed foreground service, and only after it is up does the
     * recorder open: the answer is "ok" when both hold, "permission" without RECORD_AUDIO,
     * "microphone" when either fails. Nothing is recorded when the microphone cannot continue in the
     * background, so a call that started but lost the service never keeps listening silently.
     *
     * 四期: [duckOnOver] is this call's own choice of whether her voice is turned down here when the
     * person speaks over her; absent (true) is what every call had before 四期. It comes with this
     * start on purpose: [resetCall] below puts the switch back to its default, so a value that
     * arrived as a message of its own was wiped by that reset and never took effect. Applied after
     * the reset and before any capture (openCapture), so no capture ever runs under the previous
     * call's answer; a start that fails cleans up through endCall → resetCall and leaves the default.
     */
    private fun startCall(bargeIn: Boolean, pause: TurnPause, duckOnOver: Boolean, result: MethodChannel.Result) {
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            result.success("permission")
            return
        }
        resetCall()
        // Only now can it be set: resetCall put it back to true above.
        this.duckOnOver = duckOnOver
        val mine = ++callGen
        callPending = true
        // How this call ends from the notification or an outside stop of the service. It carries the
        // generation it was armed for, so an ending meant for an earlier call ends nothing here.
        val token = VoiceCallService.hold { if (mine == callGen) hungUp() }
        callToken = token
        main.post {
            // An end or a newer start since this one moved the generation: the call is over before
            // its service could be asked for, so nothing is started for it and it answers itself,
            // once. The service and the microphone belong to the call that exists now.
            if (mine != callGen) {
                runCatching { result.success("microphone") }
                return@post
            }
            val asked = VoiceCallService.start(context, token) { foreground ->
                main.post { serviceReady(mine, foreground, bargeIn, pause, result) }
            }
            // Refused outright: the service will never answer, so the call needs no microphone.
            if (!asked) serviceReady(mine, false, bargeIn, pause, result)
        }
    }

    /**
     * The service's answer, on the main thread. A start or an end since this one moved the call
     * generation, so this answer belongs to a call that no longer exists: it reports itself and
     * leaves the microphone, the service and the notification to the call that does.
     */
    private fun serviceReady(
        mine: Int,
        foreground: Boolean,
        bargeIn: Boolean,
        pause: TurnPause,
        result: MethodChannel.Result,
    ) {
        // The engine may be gone by now (the plugin detached while the service was starting).
        if (mine != callGen) {
            runCatching { result.success("microphone") }
            return
        }
        callPending = false
        if (!foreground) {
            callGen++
            resetCall()
            runCatching { result.success("microphone") }
            return
        }
        val outcome = openCapture(bargeIn, pause)
        runCatching { result.success(outcome) }
    }

    /** The service is up: the microphone and the audio route follow. Called on the main thread. */
    private fun openCapture(bargeIn: Boolean, pause: TurnPause): String {
        mic = MicArbiter.beginDictation()
        val marks = NativeTrial.marks(context.getSharedPreferences("speech_native", Context.MODE_PRIVATE))
        val c = CallCapture(main, captureListener) { SpeechGates.create(context.assets, it, marks) }
        c.bargeIn = bargeIn
        c.pause = pause
        val am = audio
        if (am != null) {
            previousMode = am.mode
            runCatching { am.mode = AudioManager.MODE_IN_COMMUNICATION }
        }
        route()
        if (!c.start()) {
            endCall()
            return "microphone"
        }
        capture = c
        keepScreenOn(true)
        syncPlaying()
        send("callInfo", "echoCancelled" to c.echoCancelled, "gate" to c.gateKind)
        return "ok"
    }

    /**
     * Ended from the notification's hang-up key or by the service stopping outside the app: the
     * microphone and her voice go first, then Dart hears it and ends the call through `hangUp`.
     */
    private fun hungUp() {
        // Nothing of a call is here (already ended, or it never started): no second ending.
        if (capture == null && !callPending) return
        endCall()
        send("callHangUp")
    }

    private val captureListener = object : CallCapture.Listener {
        override fun onSpeechStart(overPlayback: Boolean) {
            // Spoken over: the voice steps back at once, before Dart hears of it; Dart
            // decides from what was said whether it stops or comes back up. 四期: a
            // realtime call has said not to — a cough, a door or her own voice through the
            // loudspeaker is no evidence of anything, and the words decide instead.
            if (overPlayback && duckOnOver) stream?.takeIf { it.call }?.duck(true)
            send("speechStart", "over" to overPlayback)
        }

        override fun onUtterance(wav: ByteArray, ms: Int, speechMs: Int) =
            send("utterance", "wav" to wav, "ms" to ms, "speechMs" to speechMs)

        override fun onLevel(value: Double) = send("micLevel", "value" to value)

        override fun onError(reason: String) = send("callError", "reason" to reason)
    }

    private fun syncPlaying() {
        val playing = externalPlaying || stream?.let { it.call && it.started } == true
        capture?.setPlaying(playing)
    }

    /** Loudspeaker, or the headset when one is there and the person did not ask for the speaker. */
    @Suppress("DEPRECATION")
    private fun route() {
        val am = audio ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val devices = runCatching { am.availableCommunicationDevices }.getOrDefault(emptyList())
            val headset = devices.firstOrNull { it.type in HEADSETS }
            val target = if (speaker && headset == null) {
                devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            } else {
                headset ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
            }
            if (target != null) runCatching { am.setCommunicationDevice(target) }
        } else {
            val wired = runCatching {
                am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type in HEADSETS }
            }.getOrDefault(false)
            runCatching { am.isSpeakerphoneOn = speaker && !wired }
        }
    }

    /**
     * Ends a call together with its service: the microphone, her voice and the notification. A start
     * still waiting for the service belongs to the call that ended, so it is dropped on arrival.
     */
    private fun endCall() {
        callGen++
        val token = callToken
        resetCall()
        // A stop meant for an earlier call leaves the call that runs now alone: its own token is
        // the newest one, so only this call's service is taken down here.
        if (token != 0) VoiceCallService.stop(context, token)
    }

    /**
     * The call's own ending, without the service: the microphone, her voice, the audio route and the
     * call's hang-up key. [VoiceCallService] stopping outside the app comes back through here.
     */
    @Suppress("DEPRECATION")
    private fun resetCall() {
        callPending = false
        val token = callToken
        callToken = 0
        if (token != 0) VoiceCallService.clear(token)
        val c = capture
        capture = null
        c?.stop()
        if (c != null) keepScreenOn(false)
        stream?.takeIf { it.call }?.stop()
        if (mic != 0) {
            MicArbiter.endDictation(mic)
            mic = 0
        }
        val am = audio
        val mode = previousMode
        previousMode = null
        externalPlaying = false
        // 四期: the ducking goes back to what it always was, so the next call that never
        // asks for anything keeps it.
        duckOnOver = true
        if (am != null && mode != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                runCatching { am.clearCommunicationDevice() }
            } else {
                runCatching { am.isSpeakerphoneOn = false }
            }
            runCatching { am.mode = mode }
        }
    }

    private fun send(type: String, vararg fields: Pair<String, Any?>) {
        val args = HashMap<String, Any?>()
        args["type"] = type
        for ((k, v) in fields) args[k] = v
        main.post { runCatching { methods.invokeMethod("event", args) } }
    }

    private fun installedAppLabels(): List<String> = runCatching {
        val pm = context.packageManager
        val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val seen = LinkedHashSet<String>()
        val asciiPkg = Regex("^[a-zA-Z0-9_]+(\\.[a-zA-Z0-9_]+){2,}$")
        for (ri in pm.queryIntentActivities(launcher, 0)) {
            val label = ri.loadLabel(pm).toString().trim()
            if (label.length < 2 || label.length > 16) continue
            if (asciiPkg.matches(label)) continue
            seen.add(label)
        }
        seen.sorted()
    }.getOrDefault(emptyList())

    companion object {
        private const val CHANNEL = "dsh/speech"
        private val HEADSETS = setOf(
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_BLE_HEADSET,
        )
    }
}
