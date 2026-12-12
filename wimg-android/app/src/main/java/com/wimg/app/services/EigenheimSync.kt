package com.wimg.app.services

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.wimg.app.i18n.__t
import com.wimg.app.services.sync.EigenheimApp
import com.wimg.app.services.sync.EigenheimBackend
import com.wimg.app.services.sync.LibWimgData
import com.wimg.app.services.sync.SqliteSyncStore
import com.wimg.app.services.sync.SyncEngine
import com.wimg.app.services.sync.SyncResult
import com.wimg.app.ui.components.Dock
import com.wimg.app.ui.components.DockKind
import com.wimg.app.ui.components.DockRow
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * "Sync with Eigenheim": wimg's rows as records in the user's Eigenheim vault
 * (Eigenheim's app space), next to wimg Sync. One sync source per install.
 * The rules live in [SyncEngine], the calls in [EigenheimBackend]; this is when
 * to run and what to tell the user.
 */
object EigenheimSync {
    private const val PREFS = "wimg"
    private const val KEY_ON = "wimg_eigenheim_on"
    private const val KEY_LAST_OK = "wimg_eigenheim_last_ok_at"
    private const val STORE = "eigenheim"
    /** While the app is open (the contract: "every few minutes"). */
    private const val PERIOD_MS = 3 * 60_000L
    /** A local change waits this long for more before it goes (Eigenheim syncs a burst once). */
    private const val DEBOUNCE_MS = 2_000L

    enum class Status { Off, Idle, Syncing, Ok, NeedsConsent, Locked, Full, Refused, Failing, NotInstalled, TooOld }

    var status by mutableStateOf(Status.Off)
        private set
    var lastOkAt by mutableLongStateOf(0L)
        private set

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val mutex = Mutex()
    private var store: SqliteSyncStore? = null
    private var soon: Job? = null
    private var loop: Job? = null
    private var failures = 0
    private var fullShown = false

    /** An Eigenheim that can take wimg's data is on this phone (the choice is shown only then). */
    fun installed(context: Context) = EigenheimApp.withAppSpace(context) != null
    fun isOn(context: Context) = context.getSharedPreferences(PREFS, 0).getBoolean(KEY_ON, false)

    fun load(context: Context) {
        val p = context.getSharedPreferences(PREFS, 0)
        lastOkAt = p.getLong(KEY_LAST_OK, 0)
        status = when {
            !isOn(context) -> Status.Off
            EigenheimApp.installed(context) == null -> Status.NotInstalled
            !installed(context) -> Status.TooOld
            else -> if (status == Status.Off) Status.Idle else status
        }
    }

    /** Turned on: wimg Sync goes off (one source per install). The first sync reads everything. */
    fun turnOn(context: Context) {
        if (SyncService.isEnabled(context)) SyncService.clearSync(context)
        closeStore()
        SqliteSyncStore.delete(context, STORE)
        context.getSharedPreferences(PREFS, 0).edit().putBoolean(KEY_ON, true).remove(KEY_LAST_OK).apply()
        lastOkAt = 0
        status = Status.Idle
        fullShown = false
    }

    /** Off: the copy in the vault stays; this device forgets its marks and outbox. */
    fun turnOff(context: Context) {
        stop()
        soon?.cancel()
        closeStore()
        SqliteSyncStore.delete(context, STORE)
        context.getSharedPreferences(PREFS, 0).edit().putBoolean(KEY_ON, false).remove(KEY_LAST_OK).apply()
        lastOkAt = 0
        status = Status.Off
    }

    private fun closeStore() { store?.close(); store = null }

    private fun usable(context: Context) =
        isOn(context) && !com.wimg.app.tour.Practice.active && !com.wimg.app.tour.Practice.isPracticeProcess()

    /** Runs one sync now (after any running one). Never throws. */
    suspend fun syncNow(context: Context, showProgress: Boolean = false): SyncResult {
        val app = context.applicationContext
        if (!usable(app)) return SyncResult(0, 0, null)
        val pkg = EigenheimApp.withAppSpace(app) ?: run {
            status = if (EigenheimApp.installed(app) == null) Status.NotInstalled else Status.TooOld
            return SyncResult(0, 0, "not_installed")
        }
        return mutex.withLock {
            status = Status.Syncing
            val first = lastOkAt == 0L
            val progress = if (showProgress || first) DockRow(DockKind.Sync, __t("Mit Eigenheim abgleichen"), null, progress = 0f) else null
            progress?.let { withContext(Dispatchers.Main) { Dock.show(it) } }
            val r = withContext(Dispatchers.IO) {
                val st = store ?: SqliteSyncStore(app, STORE).also { store = it }
                val engine = SyncEngine(EigenheimBackend(app, pkg), st, LibWimgData(app), skip = SyncEngine.WIMG_SYNC_ONLY) { android.util.Log.w("wimg-eigenheim", it) }
                try {
                    engine.sync { done, total ->
                        if (progress != null && total > 20) scope.launch {
                            Dock.show(progress.copy(sub = __t("%d von %d Einträgen").format(done, total), progress = done.toFloat() / total))
                        }
                    }
                } catch (e: Exception) {
                    android.util.Log.w("wimg-eigenheim", "sync failed: ${e.javaClass.simpleName}")
                    SyncResult(0, 0, "failed")
                }
            }
            if (progress != null) withContext(Dispatchers.Main) { Dock.dismiss(progress.id) }
            settle(app, r, first)
            r
        }
    }

    private fun settle(context: Context, r: SyncResult, first: Boolean) {
        when (r.error) {
            null -> {
                failures = 0
                fullShown = false
                lastOkAt = System.currentTimeMillis()
                context.getSharedPreferences(PREFS, 0).edit().putLong(KEY_LAST_OK, lastOkAt).apply()
                status = Status.Ok
                if (first) Dock.info(__t("Eigenheim verbunden"), __t("Deine Daten liegen jetzt auch in deinem Tresor."))
            }
            "ask" -> status = Status.NeedsConsent
            "locked", "no_key" -> status = Status.Locked
            "refused" -> status = Status.Refused
            "full" -> {
                status = Status.Full
                // Once until it works again: nothing is dropped, changes wait here.
                if (!fullShown) {
                    fullShown = true
                    Dock.error(__t("Eigenheim ist voll"), __t("Neue Änderungen bleiben auf diesem Gerät, bis wieder Platz ist."))
                }
            }
            "bad_request" -> {
                // Only the feed can get here (bad mark): start the feed over.
                android.util.Log.e("wimg-eigenheim", "bad_request from the change feed, reading it again")
                store?.mark = ""
                status = Status.Failing
            }
            else -> {
                failures++
                status = Status.Failing
                // Back off: 30 s, 1, 2, 4 min, at most 10.
                val wait = minOf(30_000L shl minOf(failures - 1, 5), 10 * 60_000L)
                scope.launch { delay(wait); if (loop?.isActive == true) syncNow(context) }
            }
        }
    }

    /** After a local change: once, ~2 s after the last of a burst. */
    fun scheduleSoon(context: Context) {
        if (LibWimgData.applying || !usable(context)) return
        val app = context.applicationContext
        soon?.cancel()
        soon = scope.launch { delay(DEBOUNCE_MS); syncNow(app) }
    }

    /** App opened or back in front: sync now, then every few minutes while it stays open. */
    fun start(context: Context) {
        val app = context.applicationContext
        load(app)
        if (!usable(app)) return
        loop?.cancel()
        loop = scope.launch {
            while (true) {
                syncNow(app)
                delay(PERIOD_MS)
            }
        }
    }

    fun stop() { loop?.cancel(); loop = null }
}
