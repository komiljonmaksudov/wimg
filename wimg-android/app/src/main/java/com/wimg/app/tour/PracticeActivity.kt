package com.wimg.app.tour

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Process
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.fragment.app.FragmentActivity
import com.wimg.app.bridge.LibWimg
import com.wimg.app.bridge.WimgJni
import com.wimg.app.ui.components.Changes
import com.wimg.app.ui.navigation.WimgNavigation
import com.wimg.app.ui.theme.LocaleState
import com.wimg.app.ui.theme.ThemeState
import com.wimg.app.ui.theme.WimgTheme
import java.io.File
import java.util.Calendar

/**
 * A "Zeig's mir" tour: the real navigation on made-up data with the tour on
 * top, in the `:practice` process (AndroidManifest). WimgApp has already
 * turned practice on and opened the practice database before this runs.
 */
class PracticeActivity : FragmentActivity() {
    override fun attachBaseContext(newBase: Context) {
        super.attachBaseContext(Practice.wrap(newBase))
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Belt and braces: never show the app here outside practice.
        if (!Practice.active) {
            finish()
            return
        }
        if (resources.configuration.smallestScreenWidthDp < 600) requestedOrientation = android.content.pm.ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
        enableEdgeToEdge()
        // Language and look as in the app (its settings stay in the main process).
        val locale = intent.getStringExtra(Practice.EXTRA_LOCALE)
        locale?.let { LocaleState.locale = it }
        ThemeState.mode = intent.getIntExtra(Practice.EXTRA_THEME, -1)
        // Practice settings start empty (redirected): no welcome screen here, and
        // the app's language and look stored, or WimgTheme reads "system" from
        // them and shows the tour in the phone's language.
        getSharedPreferences("wimg", 0).edit()
            .putBoolean("wimg_onboarding_done", true)
            .apply { locale?.let { putString("wimg_locale", it) } }
            .putInt("wimg_theme", ThemeState.mode)
            .commit()
        if (savedInstanceState == null) seed()
        TourState.start(intent.getStringExtra(Practice.EXTRA_TOUR) ?: "uncategorized")
        setContent {
            WimgTheme {
                Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) {
                    WimgNavigation()
                    TourOverlay(onReset = ::reset, onFinish = ::finish)
                }
            }
        }
    }

    private fun today(): Int {
        val c = Calendar.getInstance()
        return c.get(Calendar.YEAR) * 10000 + (c.get(Calendar.MONTH) + 1) * 100 + c.get(Calendar.DAY_OF_MONTH)
    }

    private fun seed() {
        LibWimg.native { WimgJni.nativeSeedDemo(today()) }
        Changes.bump()
    }

    /** "Neu starten": fresh made-up data, back to Übersicht, step 1. */
    private fun reset() {
        LibWimg.native {
            WimgJni.nativeClose()
            File(filesDir, "wimg.db").let { db -> listOf(db, File(db.path + "-wal"), File(db.path + "-shm")).forEach { it.delete() } }
            WimgJni.nativeInit(File(filesDir, "wimg.db").absolutePath)
            WimgJni.nativeSeedDemo(today())
        }
        TourState.send("reset")
        TourState.bounds.clear()
        // A fresh screen with a fresh history: back from Übersicht then ends the tour.
        recreate()
    }

    override fun onDestroy() {
        super.onDestroy()
        if (!isFinishing || !Practice.active) return
        // The tour is over: close and delete the practice data, end the process.
        runCatching { LibWimg.native { WimgJni.nativePracticeEnd() } }
        Practice.cleanup(this, onlyOwn = true)
        Process.killProcess(Process.myPid())
    }

    companion object {
        /** Starts a tour from the main app (Einstellungen, Neuigkeiten). */
        fun start(context: Context, tourId: String) {
            // A tour taken counts as offered: its hint in the bar doesn't come back.
            val prefs = context.getSharedPreferences("wimg", 0)
            prefs.edit().putStringSet("wimg_tours_offered", prefs.getStringSet("wimg_tours_offered", emptySet()).orEmpty() + tourId).apply()
            val i = Intent(context, PracticeActivity::class.java)
                .putExtra(Practice.EXTRA_TOUR, tourId)
                .putExtra(Practice.EXTRA_LOCALE, LocaleState.locale)
                .putExtra(Practice.EXTRA_THEME, ThemeState.mode)
            context.startActivity(i)
        }
    }
}
