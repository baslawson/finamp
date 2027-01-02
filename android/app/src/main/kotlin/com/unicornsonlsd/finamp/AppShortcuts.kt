package com.unicornsonlsd.finamp

import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build

/** What holding the app's icon offers. The Dart side sends the names, translated, and the links they open. */
object AppShortcuts {
    fun set(context: Context, shortcuts: List<Map<String, String>>) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N_MR1) return
        val manager = context.getSystemService(ShortcutManager::class.java) ?: return
        manager.dynamicShortcuts = shortcuts.take(manager.maxShortcutCountPerActivity).mapNotNull { shortcut ->
            val id = shortcut["id"] ?: return@mapNotNull null
            val label = shortcut["label"]?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
            ShortcutInfo.Builder(context, id)
                .setShortLabel(label)
                .setIcon(Icon.createWithResource(context, iconOf(id)))
                .setIntent(
                    Intent(Intent.ACTION_VIEW, Uri.parse(shortcut["link"]), context, MainActivity::class.java)
                )
                .build()
        }
    }

    private fun iconOf(id: String) = when (id) {
        "shuffle" -> R.drawable.shortcut_shuffle
        "rightnow" -> R.drawable.shortcut_now
        "downloads" -> R.drawable.shortcut_downloads
        else -> R.drawable.shortcut_search
    }
}
