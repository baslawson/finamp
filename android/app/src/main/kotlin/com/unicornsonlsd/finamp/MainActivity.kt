package com.unicornsonlsd.finamp

import android.app.Activity
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.Intent.CATEGORY_APP_MUSIC
import android.media.MediaRecorder
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore.INTENT_ACTION_MUSIC_PLAYER
import android.provider.Settings
import android.speech.RecognizerIntent
import android.util.Log
import androidx.core.net.toUri
import androidx.lifecycle.lifecycleScope
import androidx.mediarouter.app.SystemOutputSwitcherDialogController
import androidx.mediarouter.media.MediaRouter
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.launch
import java.io.File


class MainActivity : AudioServiceActivity() {
    companion object {
        private const val OUTPUT_SWITCHER_CHANNEL = "com.unicornsonlsd.finamp/output_switcher"
        private const val OUTPUT_SWITCHER_CHANNEL_LOG_TAG = "OutputSwitcherChannel"

        private const val VOICE_SEARCH_CHANNEL = "com.unicornsonlsd.finamp/voice_search"
        private const val VOICE_SEARCH_REQUEST_CODE = 4711

        private const val RECORDER_CHANNEL = "com.unicornsonlsd.finamp/recorder"
        private const val ALARM_CHANNEL = "com.unicornsonlsd.finamp/alarm"
    }

    private lateinit var mediaRouter: MediaRouter

    /** The alarm this was last opened for. */
    private var shownAlarm: Uri? = null

    /** Result of the voice search that is currently waiting for the speech recognizer. */
    private var pendingVoiceSearch: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        if (savedInstanceState != null) {
            // Android ended the app and brings it back with what it was first opened with, like the alarm of this
            // morning or a shortcut. That has been done already.
            intent = Intent(this, MainActivity::class.java).setAction(Intent.ACTION_MAIN)
        }
        updateIntent(intent)
        super.onCreate(savedInstanceState)

        mediaRouter = MediaRouter.getInstance(this)
    }

    override fun onNewIntent(intent: Intent) {
        updateIntent(intent)
        super.onNewIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        AppUpdater.foreground = this
        // Opened some other way while the alarm sounds, like without permission for notifications: this is where it can
        // be stopped. The app rings only once for the same alarm.
        MusicAlarmService.running?.sounding?.let {
            if (it.data != shownAlarm) {
                shownAlarm = it.data
                startActivity(it)
            }
        }
    }

    override fun onPause() {
        if (AppUpdater.foreground === this) AppUpdater.foreground = null
        super.onPause()
    }

    private fun updateIntent(intent: Intent) {
        if (MusicAlarm.isRingUri(intent.data) && MusicAlarm.isOver(this, intent.data)) {
            // Opened again from the recent apps, with what it was opened with this morning.
            intent.data = null
            intent.action = Intent.ACTION_MAIN
        }
        // The app isn't told of a link from the recent apps.
        if (MusicAlarm.isRingUri(intent.data) && intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0) {
            shownAlarm = intent.data
            // Opened by the alarm: show over the lock screen and wake the display.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(true)
                setTurnScreenOn(true)
            }
        }
        if (
            (intent.action == INTENT_ACTION_MUSIC_PLAYER || intent.action == CATEGORY_APP_MUSIC) &&
            intent.data == null
        ) {
            intent.data = "finamp://play/surprisemix".toUri()
        }
    }

    // Channels that need no screen are in BackgroundChannels, added to every engine by FinampApplication.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            VOICE_SEARCH_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "isAvailable" -> result.success(speechRecognizerIntent(null).resolveActivity(packageManager) != null)
                "listen" -> {
                    if (pendingVoiceSearch != null) {
                        result.error("BUSY", "A voice search is already running", null)
                        return@setMethodCallHandler
                    }
                    try {
                        startActivityForResult(
                            speechRecognizerIntent(call.argument<String>("prompt")),
                            VOICE_SEARCH_REQUEST_CODE,
                        )
                        pendingVoiceSearch = result
                    } catch (e: ActivityNotFoundException) {
                        result.error("UNAVAILABLE", "No speech recognizer installed", null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            RECORDER_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "record" -> recordClip(call.argument<Int>("seconds") ?: 15, result)
                else -> result.notImplemented()
            }
        }

        val alarmChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, ALARM_CHANNEL)
        MusicAlarm.onHandled = { at -> alarmChannel.invokeMethod("handled", at) }
        MusicAlarm.onRang = { alarmChannel.invokeMethod("rang", null) }
        alarmChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "load" -> result.success(MusicAlarm.state(this))
                "save" -> {
                    MusicAlarm.saveAlarm(
                        this,
                        call.argument<String>("alarm")!!,
                        call.argument<Boolean>("wasEnabled") ?: false,
                    )
                    result.success(MusicAlarm.state(this))
                }
                "delete" -> {
                    MusicAlarm.deleteAlarm(this, call.arguments as Int)
                    result.success(MusicAlarm.state(this))
                }
                "saveOptions" -> {
                    MusicAlarm.saveOptions(this, call.argument<Int>("snoozeMinutes"), call.argument<Int>("volume"))
                    result.success(null)
                }
                "snooze" -> result.success(MusicAlarm.snooze(this, call.arguments as Int))
                "cancelSnooze" -> {
                    MusicAlarm.cancelSnooze(this, call.arguments as Int)
                    result.success(null)
                }
                "waking" -> {
                    MusicAlarm.raiseVolume(this)
                    MusicAlarmService.running?.let {
                        if (call.argument<Boolean>("slow") == true && it.at == call.argument<Number>("at")?.toLong()) {
                            it.waitLonger()
                        }
                    }
                    result.success(null)
                }
                "playSound" -> result.success(
                    MusicAlarmService.running?.playSound(pausesOthers = false)
                        ?: MusicAlarm.playSound(applicationContext),
                )
                // There's music.
                "heard" -> {
                    MusicAlarm.quiet(applicationContext, call.argument<Number>("at")?.toLong())
                    result.success(null)
                }
                "finish" -> {
                    if (!MusicAlarm.quiet(applicationContext, call.argument<Number>("at")?.toLong())) {
                        // Another alarm rings by now, which Android doesn't open by itself over this one.
                        result.success(null)
                        MusicAlarmService.running?.let { startActivity(it.openIntent()) }
                        return@setMethodCallHandler
                    }
                    if (call.argument<Boolean>("awake") == true) {
                        MusicAlarm.keepVolume(this)
                    } else {
                        MusicAlarm.restoreVolume(this)
                    }
                    // The alarm is dealt with, so stop showing over the lock screen.
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                        setShowWhenLocked(false)
                        setTurnScreenOn(false)
                    }
                    result.success(null)
                }
                "canUseFullScreenIntent" -> result.success(
                    Build.VERSION.SDK_INT < 34 ||
                        getSystemService(NotificationManager::class.java).canUseFullScreenIntent(),
                )
                "openFullScreenIntentSettings" -> {
                    if (Build.VERSION.SDK_INT >= 34) {
                        startActivity(
                            Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, "package:$packageName".toUri()),
                        )
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            OUTPUT_SWITCHER_CHANNEL,
        ).setMethodCallHandler { call, result ->
            Log.d(OUTPUT_SWITCHER_CHANNEL_LOG_TAG, "Calling method: '${call.method}'")
            when (call.method) {
                "showOutputSwitcherDialog" -> {
                    showOutputSwitcherDialog()
                    result.success(null)
                }
                "getRoutes" -> {
                    val routes = mediaRouter.routes
                    routes.log()
                    result.success(routes.map { route ->
                        mapOf(
                            "name" to route.name,
                            "connectionState" to route.connectionState,
                            "isSystemRoute" to route.isSystemRoute,
                            "isDefault" to route.isDefault,
                            "isDeviceSpeaker" to route.isDeviceSpeaker,
                            "isBluetooth" to route.isBluetooth,
                            "volume" to route.volume,
                            "providerPackageName" to route.provider.packageName,
                            "isSelected" to route.isSelected,
                            "deviceType" to route.deviceType,
                            "description" to route.description,
                            "extras" to route.extras,
                            "iconUri" to route.iconUri,
                            // "controlFilters" to route.controlFilters,
                        )
                    })
                }
                "setOutputToDeviceSpeaker" -> {
                    val routes = mediaRouter.routes
                    routes.log()
                    val deviceSpeakerRoute = routes.first { route -> route.isDeviceSpeaker }
                    mediaRouter.selectRoute(deviceSpeakerRoute)
                    result.success(null)
                }
                "setOutputToBluetoothDevice" -> {
                    val routes = mediaRouter.routes
                    routes.log()
                    val bluetoothRoute = routes.first { route -> route.isBluetooth }
                    mediaRouter.selectRoute(bluetoothRoute)
                    result.success(null)
                }
                "setOutputToRouteByName" -> {
                    val routes = mediaRouter.routes
                    routes.log()
                    val targetRoute = routes.first { route ->
                        route.name == call.argument<String>("name")
                    }
                    mediaRouter.selectRoute(targetRoute)
                    result.success(null)
                }
                "openBluetoothSettings" -> {
                    startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
                    result.success(null)
                }
                else -> {
                    Log.e(OUTPUT_SWITCHER_CHANNEL_LOG_TAG, "Method not found: '${call.method}'")
                    result.notImplemented()
                }
            }
        }
    }

    private fun speechRecognizerIntent(prompt: String?) =
        Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            if (prompt != null) putExtra(RecognizerIntent.EXTRA_PROMPT, prompt)
        }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == VOICE_SEARCH_REQUEST_CODE) {
            val phrase = if (resultCode == Activity.RESULT_OK) {
                data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull()
            } else {
                null
            }
            pendingVoiceSearch?.success(phrase)
            pendingVoiceSearch = null
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun List<MediaRouter.RouteInfo>.log() {
        forEach { route ->
            Log.d(
                OUTPUT_SWITCHER_CHANNEL_LOG_TAG,
                "Route: ${route.name}, connection state: ${route.connectionState}, system route: ${route.isSystemRoute}, default: ${route.isDefault}, device speaker: ${route.isDeviceSpeaker}, bluetooth: ${route.isBluetooth}, volume: ${route.volume}, provider: ${route.provider.packageName}"
            )
        }
    }

    private fun showOutputSwitcherDialog() {
        SystemOutputSwitcherDialogController.showDialog(this)
    }

    /**
     * The microphone as it is, without the gain control and noise suppression that suit calls but change music:
     * unprocessed where the phone offers it, otherwise as for speech recognition, which leaves those out too.
     */
    private fun recognitionSource(): Int {
        val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
            audioManager.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"
        ) MediaRecorder.AudioSource.UNPROCESSED else MediaRecorder.AudioSource.VOICE_RECOGNITION
    }

    /** Records [seconds] of microphone audio to an AAC file for song recognition and returns its path. */
    private fun recordClip(seconds: Int, result: MethodChannel.Result) {
        val file = File(cacheDir, "recognition.m4a")
        val recorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) MediaRecorder(this) else @Suppress("DEPRECATION") MediaRecorder()
        try {
            recorder.setAudioSource(recognitionSource())
            recorder.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            recorder.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            recorder.setAudioSamplingRate(44100)
            recorder.setAudioEncodingBitRate(128000)
            recorder.setOutputFile(file.absolutePath)
            recorder.prepare()
            recorder.start()
        } catch (e: Exception) {
            recorder.release()
            result.error("RECORD_FAILED", e.message, null)
            return
        }
        lifecycleScope.launch {
            try {
                // Within this, as closing the app ends it here: the microphone mustn't stay on.
                kotlinx.coroutines.delay(seconds * 1000L)
                recorder.stop()
                result.success(file.absolutePath)
            } catch (e: Exception) {
                result.error("RECORD_FAILED", e.message, null)
            } finally {
                recorder.release()
            }
        }
    }
}
