package com.unicornsonlsd.finamp

import android.app.AlarmManager
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.UserManager
import android.util.Log
import androidx.core.net.toUri
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.util.Calendar
import kotlin.math.roundToInt

/**
 * The music alarms. Android forgets alarms on reboot, so they live in native preferences where [MusicAlarmReceiver] can
 * schedule them again. What to play is decided in Dart once the app opens; until then, [MusicAlarmService] sees to it
 * that there's something to hear.
 *
 * Everything here runs on the main thread.
 */
object MusicAlarm {
    private const val TAG = "MusicAlarm"
    private const val PREFS = "finamp_plus_alarm"
    const val ACTION_FIRE = "com.baslawson.finampplus.ALARM_FIRE"
    const val ACTION_CHECK = "com.baslawson.finampplus.ALARM_CHECK"
    const val ACTION_STOP = "com.baslawson.finampplus.ALARM_STOP"
    const val ACTION_SNOOZE = "com.baslawson.finampplus.ALARM_SNOOZE"
    const val EXTRA_SNOOZE = "snooze"
    const val EXTRA_ID = "id"
    const val EXTRA_AT = "at"
    private const val ALARM_URI = "finamp://alarm"
    private const val ALARM_PAGE_URI = "finamp://internal/alarm"
    private const val REQUEST_ALARM = 7311
    private const val REQUEST_SNOOZE_BEFORE = 7312
    private const val REQUEST_CHECK = 7313
    private const val REQUEST_STOP = 7314
    private const val REQUEST_SNOOZE_NOW = 7315
    private const val REQUEST_PAGE = 7316

    /** Plus the alarm's id, as more than one can be snoozed. */
    private const val REQUEST_SNOOZE = 20000

    /** The phone's own alarm sound, playing because there's no music to wake up to. */
    private var sound: MediaPlayer? = null
    private var focus: AudioFocusRequest? = null

    /** Tells the app that the alarm of this time was dealt with outside it. */
    var onHandled: ((at: Long) -> Unit)? = null

    /** Tells the app that an alarm rang, after which a one-time one is off. */
    var onRang: (() -> Unit)? = null

    /** An alarm as the app saved it. Only what's needed here is read; the music is the app's. */
    class Alarm(val json: JSONObject) {
        val id get() = json.optInt("id", 1)
        val enabled get() = json.optBoolean("enabled")
        val hour get() = json.optInt("hour", 7)
        val minute get() = json.optInt("minute")
        val days get() = json.optInt("days")
        val skipDay get() = json.optInt("skipDay")

        /** An AI takes its time. */
        val isSlow get() = json.optJSONObject("music")?.optString("source") == "aiDj"

        fun next(now: Calendar, skipping: Boolean = true): Long? =
            if (enabled) AlarmTimes.next(hour, minute, days, if (skipping) skipDay else 0, now) else null
    }

    /** Whether the alarms were moved to where a locked phone can read them, see [prefs]. */
    private var moved = false

    /** Whether the phone was unlocked since it started: before that the app can't open, and nearly nothing be read. */
    fun isUnlocked(context: Context) = context.getSystemService(UserManager::class.java).isUserUnlocked

    /**
     * Kept where they can be read before the phone is unlocked for the first time: it may restart at night, for an
     * update, and the alarm has to ring all the same. Before 1.6.118 they were with everything else.
     */
    private fun prefs(context: Context): SharedPreferences {
        val open = context.createDeviceProtectedStorageContext()
        if (!moved && isUnlocked(context)) {
            moved = open.moveSharedPreferencesFrom(context, PREFS)
            if (!moved) {
                Log.e(TAG, "Couldn't move the alarms")
                return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            }
        }
        return open.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    }

    fun alarms(context: Context): List<Alarm> {
        val prefs = prefs(context)
        val saved = prefs.getString("alarms", null)
        if (saved != null) {
            try {
                return parse(saved)
            } catch (e: IllegalArgumentException) {
                Log.e(TAG, "Couldn't read the alarms", e)
            }
        }
        // From before 1.6.115, when there was one. What it plays is still among the app's own settings.
        return listOf(
            single(
                prefs.getBoolean("enabled", false),
                prefs.getInt("hour", 7),
                prefs.getInt("minute", 0),
                prefs.getInt("days", 0),
            ),
        )
    }

    private fun single(enabled: Boolean, hour: Int, minute: Int, days: Int) = Alarm(
        JSONObject().put("id", 1).put("enabled", enabled).put("hour", hour).put("minute", minute).put("days", days),
    )

    private fun parse(alarms: String): List<Alarm> = try {
        val array = JSONArray(alarms)
        List(array.length()) { Alarm(array.getJSONObject(it)) }
    } catch (e: JSONException) {
        throw IllegalArgumentException(e)
    }

    private fun store(context: Context, alarms: List<Alarm>) {
        val saved = prefs(context).edit()
            .putString("alarms", JSONArray(alarms.map { it.json }).toString())
            // Written before this returns: an import counts as done only once everything is.
            .commit()
        check(saved) { "Couldn't save the alarm" }
    }

    fun snoozeMinutes(context: Context) = prefs(context).getInt("snoozeMinutes", 10)

    /** How loud the phone's media volume is set when an alarm rings, in percent. */
    fun volume(context: Context) = prefs(context).getInt("volume", 50)

    fun saveOptions(context: Context, snoozeMinutes: Int?, volume: Int?) {
        val edit = prefs(context).edit()
        if (snoozeMinutes != null) edit.putInt("snoozeMinutes", snoozeMinutes)
        if (volume != null) edit.putInt("volume", volume)
        check(edit.commit()) { "Couldn't save the alarm" }
    }

    /** Everything the app shows. */
    fun state(context: Context): Map<String, Any?> {
        val now = Calendar.getInstance()
        val alarms = alarms(context)
        return mapOf(
            "alarms" to JSONArray(alarms.map { it.json }).toString(),
            "snoozeMinutes" to snoozeMinutes(context),
            "volume" to volume(context),
            "next" to alarms.associate { it.id to it.next(now) },
            // The times that would have been next, if they weren't skipped.
            "skipped" to alarms.associate { alarm ->
                alarm.id to alarm.next(now, skipping = false).takeIf { it != alarm.next(now) }
            },
            "snoozes" to snoozes(context),
        )
    }

    /**
     * Saves one alarm, a new one if its id is 0, and schedules what's next. [wasEnabled] is what the change was made to:
     * if it has rung since, and is off for that, it stays off.
     */
    fun saveAlarm(context: Context, json: String, wasEnabled: Boolean) {
        val alarm = parse("[$json]").single()
        val alarms = alarms(context).toMutableList()
        val index = alarms.indexOfFirst { it.id == alarm.id }
        if (index < 0) {
            if (alarm.id == 0) alarm.json.put("id", (alarms.maxOfOrNull { it.id } ?: 0) + 1)
            alarms.add(alarm)
        } else {
            if (alarms[index].enabled != wasEnabled && alarm.enabled == wasEnabled) {
                alarm.json.put("enabled", alarms[index].enabled)
            }
            // Off is off: also what's still to come of it when it's snoozed. But one that was off already, as a one-time
            // alarm is once it has rung, is only being changed.
            if (alarms[index].enabled && !alarm.enabled) cancelSnooze(context, alarm.id)
            alarms[index] = alarm
        }
        store(context, alarms)
        schedule(context)
    }

    fun deleteAlarm(context: Context, id: Int) {
        cancelSnooze(context, id)
        store(context, alarms(context).filter { it.id != id })
        schedule(context)
    }

    /** For a backup. The first four are the first alarm, for versions before 1.6.115. */
    fun backup(context: Context): Map<String, Any?> {
        val alarms = alarms(context)
        val first = alarms.firstOrNull()
        return mapOf(
            "enabled" to (first?.enabled ?: false),
            "hour" to (first?.hour ?: 7),
            "minute" to (first?.minute ?: 0),
            "days" to (first?.days ?: 0),
            "alarms" to JSONArray(alarms.map { it.json }).toString(),
            "snoozeMinutes" to snoozeMinutes(context),
            "volume" to volume(context),
        )
    }

    fun restore(context: Context, backup: Map<String, Any?>) {
        val alarms = (backup["alarms"] as? String)?.let { parse(it) } ?: listOf(
            single(
                backup["enabled"] as? Boolean ?: false,
                (backup["hour"] as? Number)?.toInt() ?: 7,
                (backup["minute"] as? Number)?.toInt() ?: 0,
                (backup["days"] as? Number)?.toInt() ?: 0,
            ),
        )
        for (old in alarms(context)) {
            if (old.enabled && alarms.none { it.id == old.id && it.enabled }) cancelSnooze(context, old.id)
        }
        saveOptions(context, (backup["snoozeMinutes"] as? Number)?.toInt(), (backup["volume"] as? Number)?.toInt())
        store(context, alarms)
        schedule(context)
    }

    /** Schedules the alarm that rings first after [from]. The others get their turn once that one has rung. */
    fun schedule(context: Context, from: Calendar = Calendar.getInstance()) {
        val alarmManager = context.getSystemService(AlarmManager::class.java)
        alarmManager.cancel(fireIntent(context, REQUEST_ALARM, snooze = false))
        // Android forgets these too when it restarts.
        for ((id, time) in snoozes(context)) setSnooze(context, id, time)
        val (time, alarm) = alarms(context).mapNotNull { alarm -> alarm.next(from)?.let { it to alarm } }
            .minByOrNull { it.first } ?: return
        alarmManager.setAlarmClock(
            AlarmManager.AlarmClockInfo(time, pageIntent(context)),
            fireIntent(context, REQUEST_ALARM, snooze = false, id = alarm.id, at = time),
        )
    }

    /** One-time alarms turn off once they have rung, and so does another one set to the same time. */
    fun turnOffOnceRung(context: Context, id: Int) {
        val alarms = alarms(context)
        val rung = alarms.firstOrNull { it.id == id } ?: return
        val over = alarms.filter {
            it.enabled && it.days == 0 && (it.id == id || it.hour == rung.hour && it.minute == rung.minute)
        }
        if (over.isEmpty()) return
        for (alarm in over) alarm.json.put("enabled", false)
        store(context, alarms)
    }

    fun snooze(context: Context, id: Int): Long {
        val time = System.currentTimeMillis() + snoozeMinutes(context) * 60_000L
        setSnooze(context, id, time)
        storeSnoozes(context, snoozes(context) + (id to time))
        return time
    }

    private fun setSnooze(context: Context, id: Int, time: Long) =
        context.getSystemService(AlarmManager::class.java).setAlarmClock(
            AlarmManager.AlarmClockInfo(time, pageIntent(context)),
            fireIntent(context, REQUEST_SNOOZE + id, snooze = true, id = id, at = time),
        )

    /** When each snoozed alarm rings again. */
    private fun snoozes(context: Context): Map<Int, Long> {
        val prefs = prefs(context)
        val saved = JSONObject(prefs.getString("snoozes", null) ?: "{}")
        val snoozes = saved.keys().asSequence().associate { it.toInt() to saved.getLong(it) }.toMutableMap()
        val before = prefs.getLong("snoozedUntil", 0)
        if (before != 0L) {
            // From before 1.6.115, when only one alarm could be.
            context.getSystemService(AlarmManager::class.java)
                .cancel(fireIntent(context, REQUEST_SNOOZE_BEFORE, snooze = true))
            prefs.edit().remove("snoozedUntil").apply()
            if (before > System.currentTimeMillis()) {
                snoozes[1] = before
                setSnooze(context, 1, before)
                storeSnoozes(context, snoozes)
            }
        }
        return snoozes.filterValues { it > System.currentTimeMillis() }
    }

    private fun storeSnoozes(context: Context, snoozes: Map<Int, Long>) =
        prefs(context).edit().putString("snoozes", JSONObject(snoozes.mapKeys { "${it.key}" }).toString()).apply()

    fun cancelSnooze(context: Context, id: Int) {
        val others = snoozes(context) - id
        context.getSystemService(AlarmManager::class.java).cancel(fireIntent(context, REQUEST_SNOOZE + id, snooze = true))
        storeSnoozes(context, others)
    }

    /**
     * Looks after [seconds] whether the alarm still has its service: if the app crashed, that took the service along,
     * and it starts again (see [MusicAlarmReceiver]). An alarm clock, as Android may put off anything else.
     */
    fun checkLater(context: Context, id: Int, at: Long, seconds: Int) {
        try {
            context.getSystemService(AlarmManager::class.java).setAlarmClock(
                AlarmManager.AlarmClockInfo(System.currentTimeMillis() + seconds * 1000L, pageIntent(context)),
                checkIntent(context, id, at),
            )
        } catch (e: SecurityException) {
            Log.w(TAG, "Not allowed to check the alarm", e)
        }
    }

    /**
     * The alarm of time [at] is heard, or dealt with: its sound, service and notification can go. [at] is null for one
     * that's only tried out. Returns false, and does nothing, if it's another alarm that rings by now.
     */
    fun quiet(context: Context, at: Long?): Boolean {
        val service = MusicAlarmService.running
        if (service != null && service.at != at) return false
        if (at != null) prefs(context).edit().putLong("overAt", at).apply()
        context.getSystemService(AlarmManager::class.java).cancel(checkIntent(context, 0, 0))
        stopSound(context)
        service?.finish()
        context.getSystemService(NotificationManager::class.java).cancel(MusicAlarmService.NOTIFICATION_ID)
        return true
    }

    /** Stopped or snoozed from the notification, or not answered. */
    fun handled(context: Context, at: Long) {
        if (quiet(context, at)) restoreVolume(context)
        onHandled?.invoke(at)
    }

    /** Sets the media volume to what was chosen for waking up, and remembers what it was. */
    fun raiseVolume(context: Context) {
        val audio = context.getSystemService(AudioManager::class.java)
        val current = audio.getStreamVolume(AudioManager.STREAM_MUSIC)
        val wanted = (audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC) * volume(context) / 100.0).roundToInt()
            .coerceAtLeast(1)
        val prefs = prefs(context)
        // Ringing again without having been dealt with: what it was before still stands.
        if (!prefs.contains("volumeBefore") || prefs.getInt("volumeRaised", -1) != current) {
            prefs.edit().putInt("volumeBefore", current).apply()
        }
        setVolume(audio, wanted)
        prefs.edit().putInt("volumeRaised", audio.getStreamVolume(AudioManager.STREAM_MUSIC)).apply()
    }

    /** Puts the media volume back, unless it was changed by hand since. */
    fun restoreVolume(context: Context) {
        val prefs = prefs(context)
        if (!prefs.contains("volumeBefore")) return
        val audio = context.getSystemService(AudioManager::class.java)
        if (audio.getStreamVolume(AudioManager.STREAM_MUSIC) == prefs.getInt("volumeRaised", -1)) {
            setVolume(audio, prefs.getInt("volumeBefore", 0))
        }
        keepVolume(context)
    }

    /** The user is up, and listens on at this volume. */
    fun keepVolume(context: Context) = prefs(context).edit().remove("volumeBefore").remove("volumeRaised").apply()

    private fun setVolume(audio: AudioManager, volume: Int) {
        try {
            audio.setStreamVolume(AudioManager.STREAM_MUSIC, volume, 0)
        } catch (e: SecurityException) {
            Log.w(TAG, "Do Not Disturb doesn't allow changing the volume", e)
        }
    }

    /**
     * Plays the phone's alarm sound until [stopSound]. With [pausesOthers], what else plays on the phone pauses
     * meanwhile. Returns whether there is a sound to play.
     */
    fun playSound(context: Context, pausesOthers: Boolean = false): Boolean {
        if (sound != null) return true
        val audio = context.getSystemService(AudioManager::class.java)
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val types = listOf(RingtoneManager.TYPE_ALARM, RingtoneManager.TYPE_RINGTONE, RingtoneManager.TYPE_NOTIFICATION)
        // The second is the one Android keeps a copy of, for a phone that wasn't unlocked yet.
        val sounds = types.flatMap {
            listOf(RingtoneManager.getActualDefaultRingtoneUri(context, it), RingtoneManager.getDefaultUri(it))
        }
        for (uri in sounds.filterNotNull()) {
            val player = MediaPlayer()
            try {
                player.setAudioAttributes(attributes)
                player.setDataSource(context, uri)
                player.isLooping = true
                player.prepare()
                // On the phone it would be right at the ear.
                if (audio.mode == AudioManager.MODE_IN_CALL || audio.mode == AudioManager.MODE_IN_COMMUNICATION) {
                    player.setVolume(0.1f, 0.1f)
                }
                if (pausesOthers && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                        .setAudioAttributes(attributes)
                        // An alarm goes on, whatever else starts.
                        .setOnAudioFocusChangeListener { }
                        .build()
                        .also { audio.requestAudioFocus(it) }
                }
                player.start()
                sound = player
                return true
            } catch (e: Exception) {
                // Removed, or not allowed to be read: the next one.
                Log.w(TAG, "Couldn't play an alarm sound", e)
                player.release()
            }
        }
        return false
    }

    fun stopSound(context: Context) {
        sound?.release()
        sound = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focus?.let { context.getSystemService(AudioManager::class.java).abandonAudioFocusRequest(it) }
        }
        focus = null
    }

    /** What opens the app to play alarm [id] of time [at]. The app rings only once for the same time. */
    fun ringUri(id: Int, at: Long): Uri = "$ALARM_URI?id=$id&at=$at".toUri()

    fun isRingUri(uri: Uri?) = uri?.scheme == "finamp" && uri.host == "alarm"

    /**
     * Whether the alarm of [uri] has been heard or dealt with. It's an old one too after an hour: the recent apps open
     * the app with what it was first opened with.
     */
    fun isOver(context: Context, uri: Uri?): Boolean {
        val at = uri?.getQueryParameter("at")?.toLongOrNull() ?: return false
        return at == prefs(context).getLong("overAt", 0) || at < System.currentTimeMillis() - 60 * 60_000
    }

    fun openIntent(context: Context, id: Int, at: Long): PendingIntent = PendingIntent.getActivity(
        context,
        0,
        activityIntent(context, ringUri(id, at)),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    /** The page with the alarms, for the alarm that Android shows as the next one. */
    fun pageIntent(context: Context): PendingIntent = PendingIntent.getActivity(
        context,
        REQUEST_PAGE,
        activityIntent(context, ALARM_PAGE_URI.toUri()),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    fun activityIntent(context: Context, uri: Uri): Intent = Intent(context, MainActivity::class.java)
        .setData(uri)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)

    private fun fireIntent(context: Context, request: Int, snooze: Boolean, id: Int = 0, at: Long = 0) =
        broadcast(context, request, ACTION_FIRE, id, at) { putExtra(EXTRA_SNOOZE, snooze) }

    private fun checkIntent(context: Context, id: Int, at: Long) = broadcast(context, REQUEST_CHECK, ACTION_CHECK, id, at)

    fun stopIntent(context: Context, id: Int, at: Long) = broadcast(context, REQUEST_STOP, ACTION_STOP, id, at)

    fun snoozeIntent(context: Context, id: Int, at: Long) =
        broadcast(context, REQUEST_SNOOZE_NOW, ACTION_SNOOZE, id, at)

    private fun broadcast(
        context: Context,
        request: Int,
        action: String,
        id: Int,
        at: Long,
        more: Intent.() -> Unit = {},
    ): PendingIntent = PendingIntent.getBroadcast(
        context,
        request,
        Intent(context, MusicAlarmReceiver::class.java).setAction(action).putExtra(EXTRA_ID, id).putExtra(EXTRA_AT, at)
            .apply(more),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )
}

/** Rings the alarm, and schedules the next one after that, a reboot, an app update or a clock change. */
class MusicAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val now = System.currentTimeMillis()
        // One that was set by a version before 1.6.115 has neither.
        val id = intent.getIntExtra(MusicAlarm.EXTRA_ID, 0).takeIf { it != 0 }
            ?: MusicAlarm.alarms(context).firstOrNull()?.id ?: 1
        val at = intent.getLongExtra(MusicAlarm.EXTRA_AT, 0).takeIf { it != 0L } ?: now
        when (intent.action) {
            MusicAlarm.ACTION_FIRE -> {
                MusicAlarmService.ring(context, id, at)
                if (intent.getBooleanExtra(MusicAlarm.EXTRA_SNOOZE, false)) {
                    MusicAlarm.cancelSnooze(context, id)
                    schedule(context)
                } else {
                    // Failing to save that mustn't stop it ringing.
                    runCatching { MusicAlarm.turnOffOnceRung(context, id) }
                    // From the time it was set for: if Android was late, another one may have been due since.
                    schedule(
                        context,
                        Calendar.getInstance().apply { if (at in now - 10 * 60_000..now) timeInMillis = at },
                    )
                }
                MusicAlarm.onRang?.invoke()
            }
            MusicAlarm.ACTION_CHECK -> when {
                // It can still crash later.
                MusicAlarmService.running != null -> MusicAlarm.checkLater(context, id, at, 60)
                now - at < 15 * 60_000 -> MusicAlarmService.ring(context, id, at, again = true)
                else -> {
                    MusicAlarmService.showMissed(context, at)
                    MusicAlarm.handled(context, at)
                }
            }
            MusicAlarm.ACTION_STOP -> MusicAlarm.handled(context, at)
            MusicAlarm.ACTION_SNOOZE -> {
                MusicAlarm.snooze(context, id)
                MusicAlarm.handled(context, at)
            }
            else -> schedule(context)
        }
    }

    private fun schedule(context: Context, from: Calendar = Calendar.getInstance()) {
        try {
            MusicAlarm.schedule(context, from)
        } catch (e: SecurityException) {
            // Android 12 lets the user forbid exact alarms. This mustn't end the app, with the alarm that rings now.
            Log.w("MusicAlarm", "Not allowed to schedule the alarm", e)
        }
    }
}
