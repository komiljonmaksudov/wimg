package com.wimg.app.services.sync

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

/**
 * wimg's own sync server (wimg-sync-zig) as a backend. The server speaks rows,
 * `{"table","id","data","updated_at"}` with `data` sealed by wimg, and keeps the
 * newest row per key. iPhones and older Android builds use the same rows, so a
 * record goes up as exactly such a row: wimg's sealing happens here, in that
 * format ([encryptsForUs] from the engine's view), not around the whole body.
 * Per-field times don't survive the server (it has one time per row): a record
 * read from it has every field at the row's time.
 */
class WimgServerBackend(
    private val client: OkHttpClient,
    private val baseUrl: String,
    private val syncKey: String,
    private val sealer: Sealer,
    private val now: () -> Long = System::currentTimeMillis,
    /** Why a call failed: an HTTP code or an exception class, never the URL (it holds the key). */
    private val log: (String) -> Unit = {},
) : SyncBackend {
    override val encryptsForUs = true
    override val batchSize = 200

    /** Rows in the last answer (the first pull shows "150 von 584"). */
    @Volatile var lastCount = 0
        private set

    override fun put(key: String, body: String) = putMany(listOf(key to body))

    override fun putMany(items: List<Pair<String, String>>) {
        post(items.map { (_, body) -> rowOf(Body.decode(body) ?: throw SyncError("bad_request"), sealer) })
    }

    override fun delete(key: String) {
        val (table, id) = split(key) ?: throw SyncError("bad_request")
        post(listOf(deletionRow(table, id, now(), sealer)))
    }

    override fun get(key: String): String? =
        fetch(0).firstOrNull { it.key == key }?.body

    override fun changes(mark: String, limit: Int): Page {
        val since = mark.toLongOrNull() ?: 0L
        val changes = fetch(since)
        lastCount = changes.size
        // The server answers everything since the mark at once: one page.
        val newest = changes.maxOfOrNull { it.at } ?: since
        return Page(changes.sortedBy { it.at }, newest.toString(), more = false, reset = false)
    }

    private fun fetch(since: Long): List<Change> {
        val body = call(Request.Builder().url("$baseUrl/sync/$syncKey?since=$since").get().build())
        return changesOf(body, sealer)
    }

    private fun post(rows: List<JsonObject>) {
        val body = buildJsonObject { put("rows", JsonArray(rows)) }.toString()
        call(Request.Builder().url("$baseUrl/sync/$syncKey").post(body.toRequestBody("application/json".toMediaType())).build())
    }

    private fun call(req: Request): String = try {
        client.newCall(req).execute().use { r ->
            when {
                // Refused rows or a request too big: the engine sends them one by one, skips the one refused.
                r.code == 400 || r.code == 413 -> { log("HTTP ${r.code}"); throw SyncError("bad_request") }
                !r.isSuccessful -> { log("HTTP ${r.code}"); throw SyncError("failed") }
                else -> r.body?.string() ?: throw SyncError("failed")
            }
        }
    } catch (e: SyncError) {
        throw e
    } catch (e: Exception) {
        log(e.javaClass.simpleName)
        throw SyncError("failed")
    }

    companion object {
        private val DELETED = buildJsonObject { put("deleted", 1) }

        fun split(key: String): Pair<String, String>? {
            val i = key.indexOf('/')
            return if (i <= 0) null else key.substring(0, i) to key.substring(i + 1)
        }

        /** A record as the server's row: data sealed, the newest field time as the row's time. */
        fun rowOf(b: Body, sealer: Sealer) = buildJsonObject {
            put("table", b.table)
            put("id", b.id)
            put("data", sealer.seal(b.data.toString()))
            put("updated_at", b.newest)
        }

        /** A delete as wimg's marker row ({"deleted":1}), as the apps already send it. */
        fun deletionRow(table: String, id: String, at: Long, sealer: Sealer) = buildJsonObject {
            put("table", table)
            put("id", id)
            put("data", sealer.seal(DELETED.toString()))
            put("updated_at", at)
        }

        /** The server's rows as changes. A row this key can't open is left out. */
        fun changesOf(json: String, sealer: Sealer): List<Change> = runCatching {
            Json.parseToJsonElement(json).jsonObject["rows"]!!.jsonArray.mapNotNull { e ->
                val o = e.jsonObject
                val table = o["table"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
                val id = o["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
                val at = o["updated_at"]?.jsonPrimitive?.longOrNull ?: 0L
                val sealed = (o["data"] as? JsonPrimitive)?.contentOrNull ?: return@mapNotNull null
                val data = sealer.open(sealed)?.let { runCatching { Json.parseToJsonElement(it).jsonObject }.getOrNull() } ?: return@mapNotNull null
                val key = SyncEngine.key(table, id)
                if (table == "transactions" && data == DELETED) Change(key, at, null)
                else Change(key, at, Body(table, id, data, data.keys.associateWith { at }).encode())
            }
        }.getOrDefault(emptyList())
    }
}
