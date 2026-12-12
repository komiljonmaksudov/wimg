package com.wimg.app.services.sync

import android.content.Context
import android.net.Uri
import android.os.Bundle

/** The Eigenheim build on this phone: the release, else a debug build. */
object EigenheimApp {
    const val RELEASE = "com.eigenheim.app"
    const val DEBUG = "com.eigenheim.app.dev"
    const val ACTION_ASK = "com.eigenheim.app.action.APP_SPACE_ASK"
    /** RESULT_FIRST_USER + 1: the vault is locked. */
    const val RESULT_LOCKED = android.app.Activity.RESULT_FIRST_USER + 1

    fun installed(context: Context): String? = listOf(RELEASE, DEBUG).firstOrNull { pkg ->
        runCatching { context.packageManager.getPackageInfo(pkg, 0) }.isSuccess
    }

    /** An Eigenheim with the app space (older builds have none): its package. */
    fun withAppSpace(context: Context): String? = listOf(RELEASE, DEBUG).firstOrNull { pkg ->
        context.packageManager.resolveContentProvider("$pkg.appspace", 0) != null
    }
}

/**
 * Eigenheim's app space: the four calls through its content provider (eigenheim
 * docs/app-space.md › Android). Eigenheim seals every record itself, so wimg
 * doesn't encrypt them again.
 */
class EigenheimBackend(private val context: Context, private val pkg: String) : SyncBackend {
    override val encryptsForUs = true
    private val uri = Uri.parse("content://$pkg.appspace")

    private fun call(method: String, extras: Bundle): Bundle {
        val r = try {
            context.contentResolver.call(uri, method, null, extras)
        } catch (e: Exception) {
            // Provider gone (Eigenheim updating, uninstalled) or a SecurityException.
            throw SyncError("failed")
        } ?: throw SyncError("failed")
        if (!r.getBoolean("ok")) throw SyncError(r.getString("error") ?: "failed")
        return r
    }

    override fun put(key: String, body: String) { call("put", Bundle().apply { putString("key", key); putString("body", body) }) }
    override fun delete(key: String) { call("delete", Bundle().apply { putString("key", key) }) }
    override fun get(key: String): String? = call("get", Bundle().apply { putString("key", key) }).getString("body")
    override fun changes(mark: String, limit: Int): Page =
        RowJson.page(call("changes", Bundle().apply { putString("mark", mark); putInt("limit", limit) }).getString("changes") ?: throw SyncError("failed"))
}
