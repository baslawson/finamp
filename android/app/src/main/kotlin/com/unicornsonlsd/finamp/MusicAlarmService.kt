package com.unicornsonlsd.finamp

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.text.format.DateFormat
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import java.util.Date

/**
 * Runs from the moment an alarm rings until there's music or the alarm is dealt with, and makes sure there's something
 * to hear: if the app hasn't started any music in time, the phone's own alarm sound. While the phone is in use Android
 * only shows a notification, so then it's that sound straight away.
 */
class MusicAlarmService : Service() {
    companion object {
        private const val TAG = "MusicAlarmService"
        const val NOTIFICATION_ID = 7311
        private const val MISSED_ID = 7312
        private const val CHANNEL_ID = "finamp_plus_alarm"
        private const val EXTRA_AGAIN = "again"

        /** How long the app gets to open and start the music, in seconds. It tries what's downloaded by itself. */
        private const val PATIENCE = 30
        private const val PATIENCE_SLOW = 80

        /** How long the phone's alarm sound goes on without an answer. */
        private const val MISSED_AFTER = 10 * 60_000L

        var running: MusicAlarmService? = null
            private set

        /** Rings alarm [id], set for [at]. [again] is when the app crashed while opening. */
        fun ring(context: Context, id: Int, at: Long, again: Boolean = false) {
            val intent = Intent(context, MusicAlarmService::class.java)
                .putExtra(MusicAlarm.EXTRA_ID, id)
                .putExtra(MusicAlarm.EXTRA_AT, at)
                .putExtra(EXTRA_AGAIN, again)
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (e: Exception) {
                // Android shouldn't forbid this for an alarm. If it does, the notification can still open the app.
                Log.e(TAG, "Couldn't start the alarm's service", e)
                show(context, NOTIFICATION_ID, notification(context, id, at, opens = !again))
                MusicAlarm.playSound(context.applicationContext, pausesOthers = true)
            }
        }

        private fun show(context: Context, id: Int, notification: Notification) {
            try {
                context.getSystemService(NotificationManager::class.java).notify(id, notification)
            } catch (e: SecurityException) {
                // No notification permission.
            }
        }

        private fun builder(context: Context): NotificationCompat.Builder {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "Music alarm", NotificationManager.IMPORTANCE_HIGH).apply {
                        setSound(null, null)
                    },
                )
            }
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.mipmap.white)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        }

        /**
         * On a locked or idle phone the full-screen intent opens Finamp+ straight away; while the phone is in use it
         * shows as a heads-up notification. Without [opens] it doesn't: the app has crashed, and might do so again and
         * take the sound along.
         */
        private fun notification(context: Context, id: Int, at: Long, opens: Boolean): Notification {
            val canOpen = opens && MusicAlarm.isUnlocked(context)
            val open = MusicAlarm.openIntent(context, id, at)
            val stop = MusicAlarm.stopIntent(context, id, at)
            return builder(context)
                .setContentTitle("Finamp+ alarm")
                .setContentText("Tap to start your music")
                .setCategory(NotificationCompat.CATEGORY_ALARM)
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setContentIntent(open)
                .setFullScreenIntent(if (canOpen) open else null, true)
                .setOngoing(true)
                // Android 14 lets it be swiped away all the same, and then there'd be no way left to stop it.
                .setDeleteIntent(stop)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .addAction(0, "Stop", stop)
                .addAction(
                    0,
                    "Snooze ${MusicAlarm.snoozeMinutes(context)} min",
                    MusicAlarm.snoozeIntent(context, id, at),
                )
                .addAction(0, "Play music", open)
                .build()
        }

        /** Whether Android will open the app by itself. */
        private fun opensByItself(context: Context): Boolean {
            if (!MusicAlarm.isUnlocked(context)) return false
            val notifications = context.getSystemService(NotificationManager::class.java)
            if (!notifications.areNotificationsEnabled()) return false
            if (Build.VERSION.SDK_INT >= 34 && !notifications.canUseFullScreenIntent()) return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = notifications.getNotificationChannel(CHANNEL_ID)
                if (channel != null && channel.importance < NotificationManager.IMPORTANCE_HIGH) return false
            }
            return !inUse(context)
        }

        fun showMissed(context: Context, at: Long) = show(
            context,
            MISSED_ID,
            builder(context)
                .setContentTitle("Missed alarm")
                .setContentText(
                    "Your Finamp+ alarm of ${DateFormat.getTimeFormat(context).format(Date(at))} wasn't answered",
                )
                .setContentIntent(MusicAlarm.pageIntent(context))
                .setAutoCancel(true)
                .build(),
        )

        private fun inUse(context: Context) = context.getSystemService(PowerManager::class.java).isInteractive &&
            !context.getSystemService(KeyguardManager::class.java).isKeyguardLocked
    }

    private val handler = Handler(Looper.getMainLooper())
    private var wakeLock: PowerManager.WakeLock? = null
    private var lastStart = 0
    private var id = 0
    private var startedAt = 0L

    /** The time the alarm that rings was set for. */
    var at = 0L
        private set

    /** What opens the app for the alarm, once its sound plays. */
    var sounding: Intent? = null
        private set

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        running = this
        lastStart = startId
        id = intent?.getIntExtra(MusicAlarm.EXTRA_ID, 1) ?: 1
        at = intent?.getLongExtra(MusicAlarm.EXTRA_AT, 0) ?: 0
        startedAt = SystemClock.elapsedRealtime()
        sounding = null
        val again = intent?.getBooleanExtra(EXTRA_AGAIN, false) == true
        val opens = opensByItself(this) && !again
        try {
            ServiceCompat.startForeground(
                this,
                NOTIFICATION_ID,
                notification(this, id, at, opens = !again),
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                } else {
                    0
                },
            )
        } catch (e: Exception) {
            Log.e(TAG, "The alarm's service can't run in the foreground", e)
            show(this, NOTIFICATION_ID, notification(this, id, at, opens = !again))
        }
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "finamp:alarm")
                .apply {
                    setReferenceCounted(false)
                }
        }
        wakeLock?.acquire(MISSED_AFTER + 2 * 60_000)

        handler.removeCallbacksAndMessages(null)
        val slow = MusicAlarm.alarms(this).firstOrNull { it.id == id }?.isSlow == true
        val patience = if (slow) PATIENCE_SLOW else PATIENCE
        if (opens) soundAfter(patience) else playSound(pausesOthers = true)
        MusicAlarm.checkLater(this, id, at, patience + 15)
        return START_NOT_STICKY
    }

    /** It doesn't take the sound from the app then, which may be just about to start. */
    private fun soundAfter(seconds: Int) {
        handler.removeCallbacksAndMessages(null)
        val passed = SystemClock.elapsedRealtime() - startedAt
        handler.postDelayed({ playSound(pausesOthers = false) }, (seconds * 1000L - passed).coerceAtLeast(0))
    }

    /** The app is up, and its music takes longer. */
    fun waitLonger() {
        if (sounding == null) soundAfter(PATIENCE_SLOW)
    }

    /** Opens the app for the alarm that rings. */
    fun openIntent(): Intent = MusicAlarm.activityIntent(this, MusicAlarm.ringUri(id, at))

    /** Plays the phone's alarm sound, until there's music or an answer. */
    fun playSound(pausesOthers: Boolean): Boolean {
        handler.removeCallbacksAndMessages(null)
        handler.postDelayed(::missed, MISSED_AFTER)
        sounding = openIntent()
        val plays = MusicAlarm.playSound(applicationContext, pausesOthers)
        if (!getSystemService(NotificationManager::class.java).areNotificationsEnabled()) {
            // With the app in front, its page is the only way to stop it.
            AppUpdater.foreground?.startActivity(openIntent())
        }
        return plays
    }

    private fun missed() {
        showMissed(this, at)
        MusicAlarm.handled(this, at)
    }

    /** Stops, unless another alarm has started to ring. */
    fun finish() {
        if (!stopSelfResult(lastStart)) return
        handler.removeCallbacksAndMessages(null)
        sounding = null
        running = null
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        wakeLock?.release()
        if (running === this) {
            running = null
            MusicAlarm.stopSound(this)
        }
        super.onDestroy()
    }
}
