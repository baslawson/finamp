package com.unicornsonlsd.finamp

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

/**
 * Home screen widget with listening stats: time listened today, this week, the top artist and the
 * listening streak. The Dart side computes the (already translated) lines and pushes them through [update], with the
 * days they hold for: on a new day the widget starts at zero by itself, also when Finamp+ isn't running.
 */
class StatsWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
        appWidgetManager.updateAppWidget(appWidgetIds, buildViews(context))
        refreshTomorrow(context)
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            // Another time or time zone: midnight is at another moment too. After a restart Android asks for an update.
            NEW_DAY, Intent.ACTION_TIME_CHANGED, Intent.ACTION_TIMEZONE_CHANGED -> refresh(context)
            else -> super.onReceive(context, intent)
        }
    }

    companion object {
        private const val PREFS = "stats_widget"

        private const val NEW_DAY = "com.unicornsonlsd.finamp.STATS_NEW_DAY"

        /**
         * What Dart sends: the lines, "todayNone" and "weekNone" for a day and a week without listening, and as
         * yyyy-MM-dd the "day" the lines are of, the day the next week starts and the last day the streak holds.
         */
        val TEXTS = listOf(
            "headline", "today", "week", "artist", "streak", "todayNone", "weekNone", "day", "nextWeek", "streakUntil",
        )

        fun update(context: Context, texts: Map<String, String?>) {
            val edit = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            texts.forEach { (key, value) -> edit.putString(key, value) }
            edit.apply()
            refresh(context)
        }

        private fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, StatsWidgetProvider::class.java))
            if (ids.isEmpty()) return
            manager.updateAppWidget(ids, buildViews(context))
            refreshTomorrow(context)
        }

        /** Shortly after midnight, or when the phone is next in use after it: it isn't woken for this. */
        private fun refreshTomorrow(context: Context) {
            val midnight = Calendar.getInstance().apply {
                add(Calendar.DAY_OF_MONTH, 1)
                set(Calendar.HOUR_OF_DAY, 0)
                set(Calendar.MINUTE, 0)
                set(Calendar.SECOND, 5)
            }
            context.getSystemService(AlarmManager::class.java).set(
                AlarmManager.RTC,
                midnight.timeInMillis,
                PendingIntent.getBroadcast(
                    context,
                    0,
                    Intent(context, StatsWidgetProvider::class.java).setAction(NEW_DAY),
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                ),
            )
        }

        private fun buildViews(context: Context): RemoteViews {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val today = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date())
            // Lines saved by an earlier version have no days: shown as they are until Finamp+ sends new ones.
            val sameDay = prefs.getString("day", null)?.let { today <= it } ?: true
            val sameWeek = prefs.getString("nextWeek", null)?.let { today < it } ?: true
            val streakHolds = prefs.getString("streakUntil", null)?.let { today <= it } ?: true
            return RemoteViews(context.packageName, R.layout.stats_widget).apply {
                setTextViewText(R.id.stats_headline, prefs.getString("headline", null) ?: context.getString(R.string.app_name))
                setTextViewText(R.id.stats_today, prefs.getString(if (sameDay) "today" else "todayNone", null) ?: "–")
                setTextViewText(R.id.stats_week, prefs.getString(if (sameWeek) "week" else "weekNone", null) ?: "")
                setTextViewText(R.id.stats_artist, prefs.getString("artist", null)?.takeIf { sameWeek } ?: "")
                setTextViewText(R.id.stats_streak, prefs.getString("streak", null)?.takeIf { streakHolds } ?: "")
                setOnClickPendingIntent(
                    R.id.stats_root,
                    PendingIntent.getActivity(
                        context,
                        1,
                        Intent(context, MainActivity::class.java),
                        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                    ),
                )
            }
        }
    }
}
