package io.github.ccch1mneyyy.dsh_app.speech

import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import io.github.ccch1mneyyy.dsh_app.R

/**
 * Keeps a 语音通话's microphone while the person is elsewhere (the browser, another app): Android
 * gives a backgrounded app no microphone, but a microphone-typed foreground service keeps it, and the
 * ongoing notification says so without any of the conversation. Started by [SpeechPlugin] after the
 * call key and RECORD_AUDIO. Not sticky: without the app's Dart side there is no call to keep.
 *
 * The notification's hang-up key is the only thing that ends a call from here, and it carries the
 * token of the call that put it there: a key left over from an earlier call ends nothing, and never
 * takes down the call that runs now. The same holds for the service's own lifetime — an instance only
 * ever ends the call it serves, and a start or an ending of an older call is dropped.
 *
 * Ended from the key, the plugin stops the microphone and her voice at once and only then tells Dart
 * the call ended (`callHangUp`). Stopped from outside (the system, the person in Android's settings)
 * the ending runs from [onDestroy] instead, so a service taken away never leaves a recorder behind.
 */
class VoiceCallService : Service() {
    /** The call this instance serves, 0 before its first start; that call's key carries the same. */
    private var token = 0

    /** This instance is the one that call runs on; a start that never went foreground is not. */
    private var live = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val mine = intent?.getIntExtra(EXTRA_TOKEN, 0) ?: 0
        if (intent?.action == ACTION_HANG_UP) {
            // Only the key of the call that is still armed ends it. An expired key of an earlier
            // call ends nothing and never takes down the call that runs now; an instance that
            // serves no call has nothing to keep, so it goes.
            if (hangUp(mine) || !live) stopSelf()
            return START_NOT_STICKY
        }
        // A start of an earlier call that was still on its way: this instance serves a newer call.
        if (mine != 0 && mine < token) return START_NOT_STICKY
        token = mine
        ensureChannel(this)
        live = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(NOTIFICATION_ID, notification(this, mine), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(NOTIFICATION_ID, notification(this, mine))
            }
            true
        } catch (e: Exception) {
            Log.w(TAG, "voice call service could not go foreground", e)
            false
        }
        // The call that asked for this start hears whether the microphone has a service under it.
        answer(mine, live)
        if (!live) stopSelf()
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        val served = token
        val wasLive = live
        token = 0
        live = false
        // Stopped from outside: the microphone goes with the service, so the call it served ends
        // here. An ending already given (the hang-up key, or the plugin's own stop) is not given a
        // second time, and this instance's going down never consumes the ending of a newer call.
        if (wasLive) hangUp(served)
        super.onDestroy()
    }

    private fun notification(context: Context, token: Int): Notification {
        // The key names this call in both its request code and its token, so a key an earlier call
        // left in the shade cannot end the call that replaced it.
        val hangUp = PendingIntent.getService(
            context, REQUEST_HANG_UP + token,
            Intent(context, VoiceCallService::class.java)
                .setAction(ACTION_HANG_UP)
                .putExtra(EXTRA_TOKEN, token),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentTitle(AppStrings.get(context, R.string.voice_call_ongoing))
            .setContentText(AppStrings.get(context, R.string.voice_call_microphone))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .addAction(Notification.Action.Builder(null, AppStrings.get(context, R.string.voice_call_hang_up), hangUp).build())
            .build()
    }

    companion object {
        private const val TAG = "DshVoiceCall"
        private const val ACTION_HANG_UP = "io.github.ccch1mneyyy.dsh_app.VOICE_CALL_HANG_UP"
        private const val EXTRA_TOKEN = "io.github.ccch1mneyyy.dsh_app.VOICE_CALL_TOKEN"
        private const val CHANNEL_ID = "dsh-voice-call"
        private const val NOTIFICATION_ID = 3100
        private const val REQUEST_HANG_UP = 3100

        /** Holds the fields below; the plugin and the service both come in from the main thread. */
        private val lock = Any()

        /** Source of the per-call tokens: it only grows, so a token names one call for good. */
        private var seq = 0

        /** The newest call armed; a start, a stop or a key older than this one is expired. */
        private var newest = 0

        /** The call whose ending is armed, 0 when none is. */
        private var armed = 0

        /** How the call armed here ends; taken once. */
        private var onEnd: (() -> Unit)? = null

        /** The call waiting for the answer of its start, 0 when none is. */
        private var waiting = 0

        /** Answered once with whether the service went foreground for that call. */
        private var onReady: ((Boolean) -> Unit)? = null

        /**
         * Arms [end] as the ending of the call about to start and returns that call's token. The
         * start and the notification's hang-up key both carry it, so an ending meant for an earlier
         * call ends nothing here.
         */
        fun hold(end: () -> Unit): Int = synchronized(lock) {
            val token = ++seq
            newest = token
            armed = token
            onEnd = end
            token
        }

        /** Forgets the ending armed for [token]; the ending of a newer call stays. */
        fun clear(token: Int) = synchronized(lock) {
            if (armed == token) {
                armed = 0
                onEnd = null
            }
        }

        /**
         * Asks for the service for the call under [token]; [ready] hears on the main thread whether
         * it went foreground. False when the start was refused outright, in which case [ready] never
         * runs.
         */
        fun start(context: Context, token: Int, ready: (Boolean) -> Unit): Boolean {
            // A start still waiting belongs to a call nobody is starting any more: it is told so
            // rather than left waiting on an answer that will now go to this one.
            val superseded = synchronized(lock) {
                val before = onReady
                waiting = token
                onReady = ready
                before
            }
            superseded?.invoke(false)
            return try {
                val intent = Intent(context, VoiceCallService::class.java).putExtra(EXTRA_TOKEN, token)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent)
                else context.startService(intent)
                true
            } catch (e: Exception) {
                // Background start refused (a vendor policy).
                Log.w(TAG, "voice call service refused to start", e)
                forget(token)
                false
            }
        }

        /**
         * Takes the notification away for the call under [token]. A stop meant for an earlier call
         * leaves the call that runs now alone; a start still waiting for its answer hears "not
         * foreground", so the call that asked for it finishes instead of waiting on a service gone.
         */
        fun stop(context: Context, token: Int) {
            // An ending of an earlier call: the call that runs now keeps its service, its key and
            // the answer it waits on.
            val expired = synchronized(lock) { token != 0 && token != newest }
            if (expired) return
            val ready = synchronized(lock) { if (token != 0 && waiting == token) take() else null }
            context.stopService(Intent(context, VoiceCallService::class.java))
            ready?.invoke(false)
        }

        /** Answers the start waiting under [token]; a start of a newer call keeps its own answer. */
        internal fun answer(token: Int, foreground: Boolean) {
            val ready = synchronized(lock) {
                if (token == 0 || waiting != token) null else take()
            }
            ready?.invoke(foreground)
        }

        /** The answer waiting, taken once; called under [lock]. */
        private fun take(): ((Boolean) -> Unit)? {
            val ready = onReady
            waiting = 0
            onReady = null
            return ready
        }

        /** Drops the start waiting under [token] without an answer. */
        private fun forget(token: Int) {
            synchronized(lock) {
                if (token != 0 && waiting == token) {
                    waiting = 0
                    onReady = null
                }
            }
        }

        /** Ends the call armed under [token]; false when that call is not the armed one. */
        internal fun hangUp(token: Int): Boolean {
            val end = synchronized(lock) {
                if (token == 0 || armed != token) {
                    null
                } else {
                    armed = 0
                    onEnd.also { onEnd = null }
                }
            } ?: return false
            end.invoke()
            return true
        }

        private fun ensureChannel(context: Context) {
            val nm = context.getSystemService(NotificationManager::class.java) ?: return
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    AppStrings.get(context, R.string.voice_call_channel),
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = AppStrings.get(context, R.string.voice_call_channel_description)
                    setShowBadge(false)
                },
            )
        }
    }
}
