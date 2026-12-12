package com.wimg.app.services.sync

import android.content.Context
import com.wimg.app.bridge.LibWimg
import com.wimg.app.bridge.WimgJni
import com.wimg.app.services.WidgetDataWriter
import com.wimg.app.ui.components.Changes
import java.security.SecureRandom

/** wimg's data through libwimg's sync contract (wimg_get_changes / wimg_apply_changes). */
class LibWimgData(private val context: Context) : LocalData {
    companion object {
        /** True while a sync applies rows: its own Changes.bump() must not start another sync. */
        @Volatile var applying = false
            private set
    }

    override fun changesSince(since: Long): List<Row> =
        LibWimg.native { WimgJni.nativeGetChanges(since) }?.let { RowJson.parse(it) } ?: throw SyncError("failed")

    override fun apply(rows: List<Row>) {
        applying = true
        try {
            // Failed: the mark must not move past these rows, so they come again.
            if (LibWimg.native { WimgJni.nativeApplyChanges(RowJson.encode(rows)) } < 0) throw SyncError("failed")
            WidgetDataWriter.writeSummary(context)
            Changes.bump()
        } finally {
            applying = false
        }
    }
}

/** wimg's own encryption: XChaCha20-Poly1305 with the key derived from the sync key. */
class WimgSealer(private val key: ByteArray) : Sealer {
    private val random = SecureRandom()

    override fun seal(plain: String): String {
        val nonce = ByteArray(24).also { random.nextBytes(it) }
        return LibWimg.native { WimgJni.nativeEncryptField(plain, key, nonce) } ?: throw SyncError("failed")
    }

    override fun open(sealed: String): String? = LibWimg.native { WimgJni.nativeDecryptField(sealed, key) }

    companion object {
        fun of(syncKey: String): WimgSealer? = LibWimg.native { WimgJni.nativeDeriveKey(syncKey) }?.let { WimgSealer(it) }
    }
}
