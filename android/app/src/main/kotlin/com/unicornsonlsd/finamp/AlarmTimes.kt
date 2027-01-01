package com.unicornsonlsd.finamp

import java.util.Calendar

/** When an alarm rings. Needs nothing of Android's, so it's tested without a device (AlarmTimesTest). */
object AlarmTimes {
    /** A day as one number, like 20270131. */
    @JvmStatic
    fun dayOf(time: Calendar): Int =
        time.get(Calendar.YEAR) * 10000 + (time.get(Calendar.MONTH) + 1) * 100 + time.get(Calendar.DAY_OF_MONTH)

    /**
     * The next time an alarm rings after [now]. [days] is a bit mask with Monday as bit 0 and Sunday as bit 6; 0 rings
     * once at the next occurrence of the time. A repeating alarm leaves out [skipDay] (see [dayOf]), if it's not 0.
     */
    @JvmStatic
    fun next(hour: Int, minute: Int, days: Int, skipDay: Int, now: Calendar): Long {
        // With one day a week, and that skipped, it's the week after.
        for (offset in 0..14) {
            val day = (now.clone() as Calendar).apply {
                add(Calendar.DAY_OF_YEAR, offset)
                set(Calendar.HOUR_OF_DAY, hour)
                set(Calendar.MINUTE, minute)
                set(Calendar.SECOND, 0)
                set(Calendar.MILLISECOND, 0)
            }
            if (!day.after(now)) continue
            if (days == 0) return day.timeInMillis
            // Calendar counts Sunday as 1 and Saturday as 7.
            val weekday = (day.get(Calendar.DAY_OF_WEEK) + 5) % 7
            if (days and (1 shl weekday) != 0 && dayOf(day) != skipDay) return day.timeInMillis
        }
        return now.timeInMillis + 24 * 60 * 60 * 1000L
    }
}
