package com.wimg.app.tour

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import android.os.Build
import java.io.File
import java.util.UUID

/**
 * Practice for "Zeig's mir" tours (docs/show-me-tours.md): the real screens on
 * made-up data, in their own process (`:practice`, PracticeActivity).
 *
 * In that process the app's folders and settings are redirected to a fresh
 * `cache/practice-<id>/` folder and `practice_*` settings files, so there is no
 * sync key, no bank login and no stored PIN to find. libwimg refuses any
 * database outside the folder, and sync and bank calls (wimg_practice_begin).
 * Everything is deleted when the tour ends, and on the next start if it crashed.
 */
object Practice {
    const val PROCESS_SUFFIX = ":practice"
    const val PREFS_PREFIX = "practice_"
    const val EXTRA_TOUR = "tour"
    const val EXTRA_LOCALE = "locale"
    const val EXTRA_THEME = "theme"

    /** True only inside the practice process. */
    @Volatile
    var active = false
        private set

    /** This practice's folder (practice process only). */
    var root: File? = null
        private set

    fun processName(): String =
        if (Build.VERSION.SDK_INT >= 28) Application.getProcessName()
        else runCatching { File("/proc/self/cmdline").readText().trim('\u0000') }.getOrDefault("")

    fun isPracticeProcess() = processName().endsWith(PROCESS_SUFFIX)

    /** WimgApp.attachBaseContext in the practice process: a fresh folder, redirected context. */
    fun enter(base: Context): Context {
        val dir = File(realCache(base), "practice-" + UUID.randomUUID())
        File(dir, "files").mkdirs()
        File(dir, "cache").mkdirs()
        root = dir
        active = true
        return PracticeContext(base, dir)
    }

    /** PracticeActivity.attachBaseContext: the same redirection for the activity's own context. */
    fun wrap(base: Context): Context = root?.let { PracticeContext(base, it) } ?: base

    private fun realData(c: Context) = File(c.applicationInfo.dataDir)
    private fun realCache(c: Context) = File(realData(c), "cache")

    /**
     * Deletes every practice folder and practice settings file. The main process
     * calls it at start (and skips it while a practice process is running); the
     * practice process at its end, for its own folder.
     */
    fun cleanup(context: Context, onlyOwn: Boolean = false) {
        if (!onlyOwn && practiceRunning(context)) return
        val dirs = if (onlyOwn) listOfNotNull(root) else realCache(context).listFiles { f -> f.isDirectory && f.name.startsWith("practice-") }?.toList().orEmpty()
        dirs.forEach { it.deleteRecursively() }
        File(realData(context), "shared_prefs").listFiles { f -> f.name.startsWith(PREFS_PREFIX) }?.forEach { it.delete() }
    }

    private fun practiceRunning(context: Context): Boolean {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return false
        return am.runningAppProcesses?.any { it.processName.endsWith(PROCESS_SUFFIX) } == true
    }
}

/** The app's folders and settings, moved into the practice folder. */
private class PracticeContext(base: Context, private val dir: File) : ContextWrapper(base) {
    override fun getFilesDir() = File(dir, "files")
    override fun getNoBackupFilesDir() = File(dir, "files")
    override fun getCacheDir() = File(dir, "cache")
    override fun getCodeCacheDir() = File(dir, "cache")
    override fun getDatabasePath(name: String) = File(dir, name)
    override fun getSharedPreferences(name: String?, mode: Int): SharedPreferences =
        super.getSharedPreferences(Practice.PREFS_PREFIX + (name ?: "default"), mode)
    override fun deleteSharedPreferences(name: String?) = super.deleteSharedPreferences(Practice.PREFS_PREFIX + (name ?: "default"))
}
