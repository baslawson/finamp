package com.unicornsonlsd.finamp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Keeps the app connected while it finishes something the user started and then left: Android takes the network away
 * from an app 5 seconds after it leaves the screen. Only runs while the app is away and there's something to finish.
 */
class BackgroundWorkService : Service() {
    companion object {
        private const val TAG = "BackgroundWorkService"
        private const val NOTIFICATION_ID = 7321
        private const val CHANNEL_ID = "background_work"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_PROGRESS = "progress"

        /** Without any progress for this long it's stuck, and that mustn't drain the battery. */
        private const val LONGEST = 30 * 60_000L

        private var running: BackgroundWorkService? = null

        /** Started and not stopped yet, though it may not have been created so far. */
        private var wanted = false

        /** Ended before the app was done. Then it isn't started again until the app has been on the screen. */
        private var ended = false

        /** Android allows this as the app leaves the screen. Returns whether it did. */
        fun start(context: Context, title: String, progress: Int): Boolean {
            if (ended) return false
            wanted = true
            running?.let {
                it.show(title, progress)
                return true
            }
            return try {
                ContextCompat.startForegroundService(
                    context,
                    Intent(context, BackgroundWorkService::class.java)
                        .putExtra(EXTRA_TITLE, title)
                        .putExtra(EXTRA_PROGRESS, progress),
                )
                true
            } catch (e: Exception) {
                wanted = false
                Log.w(TAG, "Android didn't allow going on in the background", e)
                false
            }
        }

        fun stop() {
            ended = false
            wanted = false
            // One that's still being created stops itself: Android wants to see it in the foreground first.
            running?.finish()
        }

        private fun notification(context: Context, title: String, progress: Int): Notification {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "Finishing downloads", NotificationManager.IMPORTANCE_LOW).apply {
                        setShowBadge(false)
                    },
                )
            }
            val open = PendingIntent.getActivity(
                context,
                NOTIFICATION_ID,
                Intent(context, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.mipmap.white)
                .setContentTitle(title)
                .setProgress(100, progress.coerceIn(0, 100), progress < 0)
                .setOngoing(true)
                .setSilent(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setContentIntent(open)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .build()
        }
    }

    private var awake: PowerManager.WakeLock? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            ServiceCompat.startForeground(
                this,
                NOTIFICATION_ID,
                notification(
                    this,
                    intent?.getStringExtra(EXTRA_TITLE) ?: getString(R.string.app_name),
                    intent?.getIntExtra(EXTRA_PROGRESS, -1) ?: -1,
                ),
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC else 0,
            )
        } catch (e: Exception) {
            Log.w(TAG, "Android didn't allow going on in the background", e)
            finish()
            return START_NOT_STICKY
        }
        running = this
        if (!wanted) {
            finish()
            return START_NOT_STICKY
        }
        moved(intent?.getIntExtra(EXTRA_PROGRESS, -1) ?: -1)
        return START_NOT_STICKY
    }

    private var lastProgress: Int? = null

    /** It got further, so it has [LONGEST] again. */
    private fun moved(progress: Int) {
        if (progress == lastProgress) return
        lastProgress = progress
        val lock = awake ?: getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "finamp:background_work")
            .apply { setReferenceCounted(false) }
            .also { awake = it }
        lock.acquire(LONGEST)
        main.removeCallbacksAndMessages(null)
        main.postDelayed({ end() }, LONGEST)
    }

    private fun end() {
        ended = true
        wanted = false
        finish()
    }

    private fun show(title: String, progress: Int) {
        moved(progress)
        try {
            getSystemService(NotificationManager::class.java)
                .notify(NOTIFICATION_ID, notification(this, title, progress))
        } catch (e: SecurityException) {
            // No notification permission: it goes on without one.
        }
    }

    private fun finish() {
        running = null
        main.removeCallbacksAndMessages(null)
        awake?.let { if (it.isHeld) it.release() }
        awake = null
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    /** Android 15 ends this kind of work after some hours a day, and stops the app if it doesn't end by itself. */
    override fun onTimeout(startId: Int, fgsType: Int) = end()

    /** The app was swiped away: whatever it was doing ended with it. */
    override fun onTaskRemoved(rootIntent: Intent?) = end()

    override fun onDestroy() {
        if (running === this) running = null
        main.removeCallbacksAndMessages(null)
        awake?.let { if (it.isHeld) it.release() }
        awake = null
        super.onDestroy()
    }
}
