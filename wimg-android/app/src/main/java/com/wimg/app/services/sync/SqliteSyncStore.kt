package com.wimg.app.services.sync

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

/**
 * The engine's state for one backend in its own small database (`sync-<name>.db`):
 * what the backend holds per key, the outbox, the feed mark. Device-only, never
 * synced; deleted when that sync is turned off or its key changes.
 */
class SqliteSyncStore(context: Context, name: String) : SyncStore {
    companion object {
        fun file(name: String) = "sync-$name.db"
        fun delete(context: Context, name: String) { context.deleteDatabase(file(name)) }
    }

    private val db: SQLiteDatabase = object : SQLiteOpenHelper(context, file(name), null, 1) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL("CREATE TABLE meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)")
            db.execSQL("CREATE TABLE known (key TEXT PRIMARY KEY, body TEXT, deleted_at INTEGER NOT NULL DEFAULT 0)")
            db.execSQL("CREATE TABLE outbox (seq INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT NOT NULL UNIQUE, body TEXT, delete_at INTEGER NOT NULL DEFAULT 0)")
            db.execSQL("CREATE TABLE local_ts (key TEXT PRIMARY KEY, ts INTEGER NOT NULL)")
        }
        override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) {}
    }.writableDatabase

    private fun meta(k: String): String? = db.rawQuery("SELECT v FROM meta WHERE k = ?", arrayOf(k)).use { if (it.moveToFirst()) it.getString(0) else null }
    private fun setMeta(k: String, v: String) { db.insertWithOnConflict("meta", null, ContentValues().apply { put("k", k); put("v", v) }, SQLiteDatabase.CONFLICT_REPLACE) }

    override var mark: String
        get() = meta("mark").orEmpty()
        set(v) = setMeta("mark", v)
    override var localMark: Long
        get() = meta("local_mark")?.toLongOrNull() ?: 0L
        set(v) = setMeta("local_mark", v.toString())

    override fun known(key: String): Known? = db.rawQuery("SELECT body, deleted_at FROM known WHERE key = ?", arrayOf(key)).use {
        if (!it.moveToFirst()) null else Known(if (it.isNull(0)) null else Body.decode(it.getString(0)), it.getLong(1))
    }
    override fun setKnown(key: String, k: Known?) {
        if (k == null) { db.delete("known", "key = ?", arrayOf(key)); return }
        db.insertWithOnConflict("known", null, ContentValues().apply { put("key", key); put("body", k.body?.encode()); put("deleted_at", k.deletedAt) }, SQLiteDatabase.CONFLICT_REPLACE)
    }
    override fun forgetKnown() { db.delete("known", null, null) }

    private fun pendingOf(c: android.database.Cursor) = Pending(c.getString(0), if (c.isNull(1)) null else Body.decode(c.getString(1)), c.getLong(2))
    override fun pending(key: String): Pending? = db.rawQuery("SELECT key, body, delete_at FROM outbox WHERE key = ?", arrayOf(key)).use { if (it.moveToFirst()) pendingOf(it) else null }
    override fun setPending(key: String, p: Pending?) {
        db.delete("outbox", "key = ?", arrayOf(key))
        if (p != null) db.insert("outbox", null, ContentValues().apply { put("key", key); put("body", p.body?.encode()); put("delete_at", p.deleteAt) })
    }
    override fun outbox(): List<Pending> = db.rawQuery("SELECT key, body, delete_at FROM outbox ORDER BY seq", null).use { c ->
        buildList { while (c.moveToNext()) add(pendingOf(c)) }
    }
    fun outboxSize(): Int = db.rawQuery("SELECT COUNT(*) FROM outbox", null).use { if (it.moveToFirst()) it.getInt(0) else 0 }

    override fun localTs(key: String): Long = db.rawQuery("SELECT ts FROM local_ts WHERE key = ?", arrayOf(key)).use { if (it.moveToFirst()) it.getLong(0) else 0L }
    override fun setLocalTs(key: String, ts: Long) { db.insertWithOnConflict("local_ts", null, ContentValues().apply { put("key", key); put("ts", ts) }, SQLiteDatabase.CONFLICT_REPLACE) }

    override fun <T> tx(block: () -> T): T {
        db.beginTransaction()
        try {
            val r = block()
            db.setTransactionSuccessful()
            return r
        } finally {
            db.endTransaction()
        }
    }

    fun close() = db.close()
}
