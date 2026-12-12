package com.wimg.app

import android.app.Application
import com.wimg.app.bridge.LibWimg
import com.wimg.app.bridge.WimgJni
import com.wimg.app.services.FintsHttpCallback

class WimgApp : Application() {
    // The practice process (tours) gets its own folders and settings before anything runs.
    override fun attachBaseContext(base: android.content.Context) {
        super.attachBaseContext(if (com.wimg.app.tour.Practice.isPracticeProcess()) com.wimg.app.tour.Practice.enter(base) else base)
    }

    override fun onCreate() {
        super.onCreate()
        if (com.wimg.app.tour.Practice.active) {
            // libwimg's guard first: from here on only the practice folder's database
            // opens, and sync and bank calls refuse. No FinTS, no workers.
            try {
                if (WimgJni.nativePracticeBegin(com.wimg.app.tour.Practice.root!!.absolutePath) != 0) throw IllegalStateException("practice folder")
                LibWimg.initialize(this)
            } catch (e: Exception) {
                initError = e.message
            }
            return
        }
        // Leftovers of a tour that crashed.
        runCatching { com.wimg.app.tour.Practice.cleanup(this) }
        try {
            LibWimg.initialize(this)
            // Register FinTS HTTP callback (OkHttp for bank HTTPS requests)
            com.wimg.app.bridge.LibWimg.native { WimgJni.nativeSetHttpCallback(FintsHttpCallback()) }
            // Bank calls give libwimg's lock back while they wait on the bank.
            com.wimg.app.bridge.LibWimg.native { WimgJni.nativeSetLockCallbacks(com.wimg.app.bridge.LibWimg.BankLock()) }
            com.wimg.app.services.MonthEndWorker.schedule(this)
            // Every local change: Eigenheim sync goes ~2 s after the burst (off unless chosen).
            val app = this
            com.wimg.app.ui.components.Changes.onBump = { com.wimg.app.services.EigenheimSync.scheduleSoon(app) }
        } catch (e: Exception) {
            initError = e.message
        }
    }

    companion object {
        var initError: String? = null
    }
}
