package com.unicornsonlsd.finamp

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log

/** A tile in the quick settings that plays and pauses, as the home screen widget does, and shows the song playing. */
class PlaybackTileService : TileService() {
    override fun onStartListening() {
        val tile = qsTile ?: return
        val now = NowPlayingWidgetProvider.now(this)
        tile.state = if (now.playing) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.label = getString(R.string.app_name)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) tile.subtitle = now.title
        tile.updateTile()
    }

    override fun onClick() {
        try {
            NowPlayingWidgetProvider.playPauseIntent(this).send()
        } catch (e: PendingIntent.CanceledException) {
            Log.w("PlaybackTile", "Couldn't play or pause", e)
        }
    }

    companion object {
        /** Something else plays, or it was paused: an open tile shows that. */
        fun refresh(context: Context) {
            try {
                requestListeningState(context, ComponentName(context, PlaybackTileService::class.java))
            } catch (e: RuntimeException) {
                // Without the tile among the quick settings there's nothing to refresh.
                Log.d("PlaybackTile", "Not refreshed: $e")
            }
        }
    }
}
