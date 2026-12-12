package com.wimg.app.services.sync

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

// wimg's sync, independent of where the records go. Plain Kotlin: no Android in
// here, so the rules are tested on the JVM against a fake backend.
//
// One record per row of wimg's sync contract (libwimg wimg_get_changes /
// wimg_apply_changes): key "<table>/<id>", body {"v","table","id","data","f"} where
// "f" holds a time per field. A backend keeps one write per record (Eigenheim's
// rule; wimg-sync's server keeps the newest row); two devices that changed
// different fields of the same row offline both keep their field, because each
// device merges the record the feed brings with its own and writes the result back.
//
// A backend is one small class (SyncBackend). Backends that don't encrypt end to
// end get wimg's own encryption around every body (SealedBackend).

/** One row as libwimg hands it out and takes it back. */
data class Row(val table: String, val id: String, val data: JsonObject, val updatedAt: Long)

/**
 * A backend's error. Codes (Eigenheim's, which the others map onto): ask, refused,
 * locked, no_key, full, bad_request, failed.
 */
class SyncError(val code: String) : Exception(code)

data class Change(val key: String, val at: Long, val body: String?) // body null: deleted
/** One page of the change feed. `reset`: the mark is from another store, read everything again. */
data class Page(val changes: List<Change>, val mark: String, val more: Boolean, val reset: Boolean)

/**
 * Where records go. Four calls and one flag; everything else (consent, keys,
 * live updates) is the backend's own business around it. Each call throws
 * [SyncError]. A mark is opaque and belongs to this device.
 */
interface SyncBackend {
    /** True when the backend itself encrypts end to end (Eigenheim). Otherwise wimg seals each body. */
    val encryptsForUs: Boolean
    fun put(key: String, body: String)
    fun delete(key: String)
    fun get(key: String): String?
    fun changes(mark: String, limit: Int): Page
    /** Puts that may go in one [putMany] (1: one by one; Eigenheim counts every write). */
    val batchSize: Int get() = 1
    /** Several puts in one request; all or none. */
    fun putMany(items: List<Pair<String, String>>) = items.forEach { (k, b) -> put(k, b) }
}

/** wimg's own encryption (XChaCha20-Poly1305 from the sync key, libwimg crypto.zig). */
interface Sealer {
    fun seal(plain: String): String
    /** Null: not ours (another key) or damaged. */
    fun open(sealed: String): String?
}

/** Every body sealed with wimg's key on the way out, opened on the way in. */
class SealedBackend(private val inner: SyncBackend, private val sealer: Sealer) : SyncBackend {
    override val encryptsForUs = true
    override fun put(key: String, body: String) = inner.put(key, sealer.seal(body))
    override val batchSize get() = inner.batchSize
    override fun putMany(items: List<Pair<String, String>>) = inner.putMany(items.map { (k, b) -> k to sealer.seal(b) })
    override fun delete(key: String) = inner.delete(key)
    override fun get(key: String): String? = inner.get(key)?.let { sealer.open(it) ?: throw SyncError("bad_key") }
    override fun changes(mark: String, limit: Int): Page {
        val p = inner.changes(mark, limit)
        // A body this key can't open is left out, never applied as it is.
        return p.copy(changes = p.changes.mapNotNull { c -> if (c.body == null) c else sealer.open(c.body)?.let { c.copy(body = it) } })
    }

    companion object {
        fun around(backend: SyncBackend, sealer: Sealer): SyncBackend = if (backend.encryptsForUs) backend else SealedBackend(backend, sealer)
    }
}

/** wimg's own data (libwimg). */
interface LocalData {
    /** Rows with updated_at >= [since] (0: everything). */
    fun changesSince(since: Long): List<Row>
    fun apply(rows: List<Row>)
}

/** A record's content: the row's fields and when each was last set. */
data class Body(val table: String, val id: String, val data: JsonObject, val f: Map<String, Long>) {
    val newest: Long get() = f.values.maxOrNull() ?: 0L

    fun encode(): String = buildJsonObject {
        put("v", 1)
        put("table", table)
        put("id", id)
        put("data", data)
        put("f", JsonObject(f.toSortedMap().mapValues { JsonPrimitive(it.value) }))
    }.toString()

    companion object {
        fun decode(s: String): Body? = runCatching {
            val o = Json.parseToJsonElement(s).jsonObject
            Body(
                o["table"]!!.jsonPrimitive.content,
                o["id"]!!.jsonPrimitive.content,
                o["data"]!!.jsonObject,
                o["f"]?.jsonObject?.mapValues { it.value.jsonPrimitive.longOrNull ?: 0L }.orEmpty(),
            )
        }.getOrNull()
    }
}

/** What the backend was last seen to hold for a key: a body, or a delete. */
data class Known(val body: Body?, val deletedAt: Long = 0)

/** A local change waiting for "ok": a body to put, or a delete. */
data class Pending(val key: String, val body: Body?, val deleteAt: Long = 0)

/** The engine's own state, on this device only (marks are never synced). */
interface SyncStore {
    var mark: String
    var localMark: Long
    fun known(key: String): Known?
    fun setKnown(key: String, k: Known?)
    fun forgetKnown()
    fun pending(key: String): Pending?
    fun setPending(key: String, p: Pending?)
    /** Oldest first. */
    fun outbox(): List<Pending>
    /** The local row's updated_at as last seen (a forced apply must go past it). */
    fun localTs(key: String): Long
    fun setLocalTs(key: String, ts: Long)
    fun <T> tx(block: () -> T): T
}

data class SyncResult(val pulled: Int, val pushed: Int, val error: String? = null)

class SyncEngine(
    private val space: SyncBackend,
    private val store: SyncStore,
    private val local: LocalData,
    /** Tables this backend leaves out (Eigenheim: wimg Sync's device list). */
    private val skip: Set<String> = emptySet(),
    private val log: (String) -> Unit = {},
) {
    companion object {
        /** wimg Sync's device list: only meaningful on wimg's own server. */
        val WIMG_SYNC_ONLY = setOf("sync_devices")
        const val PAGE = 200

        fun key(table: String, id: String) = "$table/$id"

        /** A deleted manual entry: libwimg's marker row. */
        fun isDeletion(r: Row) = r.table == "transactions" && r.data["deleted"]?.jsonPrimitive?.longOrNull == 1L && r.data.size == 1

        /**
         * Field by field: the newer time wins. Same time, different values: the
         * larger value as text, so every device picks the same one.
         */
        fun merge(a: Body, b: Body): Body {
            val fields = (a.data.keys + b.data.keys)
            val data = LinkedHashMap<String, JsonElement>()
            val f = HashMap<String, Long>()
            for (k in fields) {
                val ta = if (k in a.data) a.f[k] ?: 0L else -1L
                val tb = if (k in b.data) b.f[k] ?: 0L else -1L
                val va = a.data[k]
                val vb = b.data[k]
                val pickA = when {
                    ta > tb -> true
                    tb > ta -> false
                    else -> va == vb || (va.toString() > vb.toString())
                }
                val v = if (pickA) va else vb
                if (v != null) data[k] = v
                // A tie between two values: the pick is newer than both, so every
                // backend takes it (wimg-sync keeps only a newer row).
                f[k] = maxOf(ta, tb) + if (ta == tb && va != vb) 1 else 0
            }
            return Body(b.table, b.id, JsonObject(data), f)
        }
    }

    /**
     * Local changes into the outbox, the feed merged and applied, then the
     * outbox written. Merging before writing means a local change never just
     * overwrites a newer field from another device.
     */
    fun sync(
        onPulled: (applied: Int) -> Unit = {},
        onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
    ): SyncResult = try {
        capture(store.localMark)
        val (pulled, reset) = pull(onPulled)
        // After a reset the vault is new to us: offer every local row again.
        if (reset) capture(0)
        val pushed = flush(onProgress)
        SyncResult(pulled, pushed)
    } catch (e: SyncError) {
        SyncResult(0, 0, e.code)
    }

    /** Local rows changed since [since] into the outbox (only what really changed). */
    fun capture(since: Long) {
        val rows = local.changesSince(since)
        store.tx {
            var newest = since
            for (r in rows) {
                newest = maxOf(newest, r.updatedAt)
                if (r.table in skip) continue
                val key = key(r.table, r.id)
                store.setLocalTs(key, maxOf(store.localTs(key), r.updatedAt))
                val pend = store.pending(key)
                val known = store.known(key)
                if (isDeletion(r)) {
                    val alreadyGone = if (pend != null) pend.body == null else known != null && known.body == null
                    if (!alreadyGone) store.setPending(key, Pending(key, null, r.updatedAt))
                    continue
                }
                // The local version as the vault knows it (or will, once the outbox goes).
                val last = if (pend != null) pend.body else known?.body
                if (last != null && last.data == r.data) continue
                val f = r.data.keys.associateWith { k ->
                    if (last != null && k in last.data && last.data[k] == r.data[k]) last.f[k] ?: r.updatedAt else r.updatedAt
                }
                store.setPending(key, Pending(key, Body(r.table, r.id, r.data, f)))
            }
            store.localMark = newest
        }
    }

    /** Reads the feed from the saved mark, page by page. Returns (records applied, reset seen). */
    fun pull(onPulled: (Int) -> Unit = {}): Pair<Int, Boolean> {
        var mark = store.mark
        var applied = 0
        var reset = false
        while (true) {
            val page = space.changes(mark, PAGE)
            if (page.reset) {
                reset = true
                store.tx { store.forgetKnown() }
            }
            val rows = ArrayList<Row>()
            val writes = ArrayList<() -> Unit>()
            for (c in page.changes) decide(c, rows, writes)
            // In parts, so a first pull can show how far it is.
            rows.chunked(PAGE).forEach { part ->
                local.apply(part)
                applied += part.size
                onPulled(applied)
            }
            // The mark only after its page is applied.
            store.tx {
                writes.forEach { it() }
                store.mark = page.mark
            }
            mark = page.mark
            if (!page.more) break
        }
        return applied to reset
    }

    private fun decide(c: Change, rows: MutableList<Row>, writes: MutableList<() -> Unit>) {
        val slash = c.key.indexOf('/')
        if (slash <= 0) return
        val table = c.key.substring(0, slash)
        val id = c.key.substring(slash + 1)
        if (table in skip) return
        val key = c.key
        val pend = store.pending(key)
        val known = store.known(key)
        val localTs = store.localTs(key)

        if (c.body == null) {
            if (known != null && known.body == null) return
            writes += { store.setKnown(key, Known(null, c.at)) }
            // A local edit newer than the delete brings the row back.
            if (pend?.body != null && pend.body.newest > c.at) return
            if (pend != null && pend.body == null) { writes += { store.setPending(key, null) }; return }
            if (table == "transactions") {
                val ts = maxOf(c.at, localTs + 1)
                rows += Row(table, id, buildJsonObject { put("deleted", 1) }, ts)
                writes += { store.setLocalTs(key, ts) }
            }
            writes += { store.setPending(key, null) }
            return
        }

        val remote = Body.decode(c.body)
        if (remote == null) { log("eigenheim: unreadable record $key"); return }
        if (known?.body == remote) return // our own write, or nothing new
        writes += { store.setKnown(key, Known(remote)) }

        // Deleted here (waiting to go, or already in the vault before this edit won there).
        val goneHere = if (pend != null) pend.body == null else known != null && known.body == null
        if (goneHere) {
            val deletedAt = pend?.deleteAt ?: known!!.deletedAt
            // The delete stands unless the other device edited later: send it again.
            if (deletedAt >= remote.newest) {
                writes += { store.setPending(key, Pending(key, null, deletedAt)) }
                return
            }
            writes += { store.setPending(key, null) }
        }
        val mine = if (goneHere) null else pend?.body ?: known?.body
        val merged = if (mine == null) remote else merge(mine, remote)
        if (mine == null || merged.data != mine.data) {
            // libwimg keeps the newer updated_at: go past the local row's.
            val ts = maxOf(merged.newest, localTs + 1)
            rows += Row(table, id, merged.data, ts)
            writes += { store.setLocalTs(key, ts) }
        }
        writes += { store.setPending(key, if (merged == remote) null else Pending(key, merged)) }
    }

    /** Writes the outbox. A key leaves it only after "ok". */
    fun flush(onProgress: (Int, Int) -> Unit = { _, _ -> }): Int {
        val list = store.outbox()
        var done = 0
        fun sent(p: Pending) {
            store.tx {
                // Only if nothing newer came in meanwhile.
                if (store.pending(p.key) == p) store.setPending(p.key, null)
                store.setKnown(p.key, if (p.body == null) Known(null, p.deleteAt) else Known(p.body))
            }
            done++
            onProgress(done, list.size)
        }
        fun one(p: Pending) {
            try {
                if (p.body == null) space.delete(p.key) else space.put(p.key, p.body.encode())
            } catch (e: SyncError) {
                // A record the backend can't take (a bug on our side): keep it, go on.
                if (e.code == "bad_request") { log("sync: bad_request for ${p.key}"); return }
                throw e
            }
            sent(p)
        }
        var i = 0
        while (i < list.size) {
            // Puts in a row go together (order kept: a delete is never passed).
            val run = list.subList(i, list.size).takeWhile { it.body != null }.take(space.batchSize)
            when {
                run.isEmpty() -> { one(list[i]); i++; continue }
                run.size == 1 -> one(run[0])
                else -> try {
                    space.putMany(run.map { it.key to it.body!!.encode() })
                    run.forEach { sent(it) }
                } catch (e: SyncError) {
                    if (e.code != "bad_request") throw e
                    run.forEach { one(it) } // find the one it refused
                }
            }
            i += run.size
        }
        return done
    }
}

/** libwimg's change JSON ({"rows":[…]}) and back. */
object RowJson {
    fun parse(s: String): List<Row> = runCatching {
        Json.parseToJsonElement(s).jsonObject["rows"]!!.jsonArray.mapNotNull { e ->
            val o = e.jsonObject
            val data = o["data"] as? JsonObject ?: return@mapNotNull null
            Row(o["table"]!!.jsonPrimitive.content, o["id"]!!.jsonPrimitive.content, data, o["updated_at"]!!.jsonPrimitive.longOrNull ?: 0L)
        }
    }.getOrDefault(emptyList())

    fun encode(rows: List<Row>): String = buildJsonObject {
        put("rows", kotlinx.serialization.json.JsonArray(rows.map { r ->
            buildJsonObject {
                put("table", r.table)
                put("id", r.id)
                put("data", r.data)
                put("updated_at", r.updatedAt)
            }
        }))
    }.toString()

    /** An Eigenheim app space page: {"changes":[{"key","at","body"}|{"key","at","deleted":true}],"mark","more","reset"}. */
    fun page(s: String): Page {
        val o = Json.parseToJsonElement(s).jsonObject
        val changes = o["changes"]?.jsonArray.orEmpty().map { e ->
            val c = e.jsonObject
            val deleted = c["deleted"]?.jsonPrimitive?.booleanOrNull == true
            Change(c["key"]!!.jsonPrimitive.content, c["at"]?.jsonPrimitive?.longOrNull ?: 0L, if (deleted) null else c["body"]?.jsonPrimitive?.contentOrNull)
        }
        return Page(
            changes,
            o["mark"]?.jsonPrimitive?.contentOrNull.orEmpty(),
            o["more"]?.jsonPrimitive?.booleanOrNull == true,
            o["reset"]?.jsonPrimitive?.booleanOrNull == true,
        )
    }
}
