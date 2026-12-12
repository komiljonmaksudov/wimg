package com.wimg.app.services.sync

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

// Fakes of the four calls, of libwimg and of the store. FakeVault is one device's
// copy of the vault; Eigenheim's own sync between devices is `reconcile`, which
// follows the contract: the write with more writes in its history wins, a tie
// goes the same way everywhere.

class FakeVault : SyncBackend {
    override val encryptsForUs = true
    data class Rec(val body: String?, val at: Long, val writes: Int, val seq: Long)
    val recs = LinkedHashMap<String, Rec>()
    var seq = 0L
    var clock = 1_000L
    var failNext: String? = null
    var failPutsAfter = Int.MAX_VALUE
    var resetNext = false
    var calls = 0

    private fun check() { calls++; failNext?.let { failNext = null; throw SyncError(it) } }

    private fun write(key: String, body: String?) {
        val old = recs[key]
        clock = maxOf(clock + 1, (old?.at ?: 0) + 1)
        recs[key] = Rec(body, clock, (old?.writes ?: 0) + 1, ++seq)
    }

    override fun put(key: String, body: String) {
        check()
        if (key == refuse) throw SyncError("bad_request")
        if (failPutsAfter-- <= 0) throw SyncError("full")
        write(key, body)
    }
    var batches = 0
    override var batchSize = 1
    var refuse: String? = null // a key put refuses with bad_request (alone or in a batch)
    override fun putMany(items: List<Pair<String, String>>) {
        batches++
        if (items.any { it.first == refuse }) { check(); throw SyncError("bad_request") }
        items.forEach { (k, b) -> put(k, b) } // like Eigenheim's default: one put each
    }
    override fun delete(key: String) { check(); write(key, null) }
    override fun get(key: String): String? { check(); return recs[key]?.body }
    override fun changes(mark: String, limit: Int): Page {
        check()
        val from = if (resetNext) { resetNext = false; -1L } else mark.toLongOrNull() ?: -1L
        val list = recs.entries.filter { it.value.seq > from }.sortedBy { it.value.seq }
        val pageList = list.take(limit)
        val last = pageList.lastOrNull()?.value?.seq ?: maxOf(from, 0)
        return Page(
            pageList.map { Change(it.key, it.value.at, it.value.body) },
            last.toString(),
            more = list.size > limit,
            reset = from == -1L && mark.isNotEmpty(),
        )
    }

    /** Eigenheim syncing two devices: per key, the winner lands on both. */
    fun reconcile(other: FakeVault) {
        for (k in (recs.keys + other.recs.keys)) {
            val a = recs[k]; val b = other.recs[k]
            val win = when {
                a == null -> b!!
                b == null -> a
                a.body == b.body -> continue
                a.writes != b.writes -> if (a.writes > b.writes) a else b
                else -> if ((a.body ?: "") > (b.body ?: "")) a else b
            }
            if (a?.body != win.body || a == null) recs[k] = win.copy(seq = ++seq)
            if (b?.body != win.body || b == null) other.recs[k] = win.copy(seq = ++other.seq)
        }
    }
}

/** libwimg as far as sync sees it: last write wins by updated_at. */
class FakeLocal : LocalData {
    val rows = LinkedHashMap<String, Row>()
    var failApply = false
    override fun changesSince(since: Long) = rows.values.filter { it.updatedAt >= since }
    override fun apply(rows: List<Row>) {
        if (failApply) throw SyncError("failed")
        for (r in rows) {
            val k = "${r.table}/${r.id}"
            val old = this.rows[k]
            if (old == null || r.updatedAt > old.updatedAt) this.rows[k] = r
        }
    }
    fun edit(id: String, ts: Long, vararg fields: Pair<String, Any>) {
        val k = "transactions/$id"
        val old = rows[k]?.data ?: JsonObject(emptyMap())
        val data = LinkedHashMap(old)
        if (data["deleted"] != null) data.clear()
        fields.forEach { (f, v) -> data[f] = if (v is Number) JsonPrimitive(v) else JsonPrimitive(v.toString()) }
        rows[k] = Row("transactions", id, JsonObject(data), ts)
    }
    fun delete(id: String, ts: Long) {
        rows["transactions/$id"] = Row("transactions", id, JsonObject(mapOf("deleted" to JsonPrimitive(1))), ts)
    }
    fun field(id: String, f: String) = rows["transactions/$id"]?.data?.get(f)?.jsonPrimitive?.content
    fun gone(id: String) = rows["transactions/$id"]?.data?.get("deleted") != null
}

class MemStore : SyncStore {
    override var mark = ""
    override var localMark = 0L
    val known = HashMap<String, Known>()
    val pend = LinkedHashMap<String, Pending>()
    val lts = HashMap<String, Long>()
    override fun known(key: String) = known[key]
    override fun setKnown(key: String, k: Known?) { if (k == null) known.remove(key) else known[key] = k }
    override fun forgetKnown() = known.clear()
    override fun pending(key: String) = pend[key]
    override fun setPending(key: String, p: Pending?) { pend.remove(key); if (p != null) pend[key] = p }
    override fun outbox() = pend.values.toList()
    override fun localTs(key: String) = lts[key] ?: 0L
    override fun setLocalTs(key: String, ts: Long) { lts[key] = ts }
    override fun <T> tx(block: () -> T) = block()
}

class Device {
    val vault = FakeVault()
    val local = FakeLocal()
    val store = MemStore()
    val engine = SyncEngine(vault, store, local, skip = SyncEngine.WIMG_SYNC_ONLY)
    fun sync() = engine.sync()
}

class SyncEngineTest {
    @Test fun `a local change goes to the vault and leaves the outbox only after ok`() {
        val d = Device()
        d.local.edit("t1", 10, "description" to "Bäcker", "category" to 0)
        d.vault.failNext = "locked"
        assertEquals("locked", d.sync().error)
        // Still waiting, nothing lost.
        d.engine.capture(d.store.localMark)
        assertEquals(1, d.store.outbox().size)
        val r = d.sync()
        assertNull(r.error)
        assertEquals(1, r.pushed)
        assertTrue(d.store.outbox().isEmpty())
        assertTrue(d.vault.recs["transactions/t1"]!!.body!!.contains("Bäcker"))
        // Nothing changed: nothing is written again (the feed's echo of our own write too).
        val writes = d.vault.recs["transactions/t1"]!!.writes
        d.sync(); d.sync()
        assertEquals(writes, d.vault.recs["transactions/t1"]!!.writes)
    }

    @Test fun `full keeps every change and says so`() {
        val d = Device()
        repeat(5) { d.local.edit("t$it", 10L + it, "category" to it) }
        d.vault.failPutsAfter = 2
        val r = d.sync()
        assertEquals("full", r.error)
        assertEquals(3, d.store.outbox().size) // 2 went, 3 kept
        d.vault.failPutsAfter = Int.MAX_VALUE
        assertNull(d.sync().error)
        assertEquals(5, d.vault.recs.size)
    }

    @Test fun `paging reads every page and keeps the mark of the last applied one`() {
        val a = Device(); val b = Device()
        repeat(450) { a.local.edit("t$it", 10L + it, "amount_cents" to -it) }
        a.sync(); a.vault.reconcile(b.vault)
        // The second page fails: the first page stays applied, its mark saved.
        var pages = 0
        val failing = object : SyncBackend by b.vault {
            override fun changes(mark: String, limit: Int): Page {
                if (++pages == 2) throw SyncError("failed")
                return b.vault.changes(mark, limit)
            }
        }
        val e1 = SyncEngine(failing, b.store, b.local)
        assertEquals("failed", e1.sync().error)
        assertEquals(SyncEngine.PAGE, b.local.rows.size)
        assertTrue(b.store.mark.isNotEmpty())
        // Next time from that mark: the rest arrives, nothing twice.
        assertNull(b.sync().error)
        assertEquals(450, b.local.rows.size)
        assertEquals("-449", b.local.field("t449", "amount_cents"))
    }

    @Test fun `reset reads everything again and offers local rows the vault lacks`() {
        val d = Device()
        d.local.edit("t1", 10, "category" to 1)
        d.sync()
        // A new vault (reinstall of Eigenheim): it holds nothing of ours.
        d.vault.recs.clear()
        d.vault.resetNext = true
        d.local.edit("t2", 20, "category" to 2)
        assertNull(d.sync().error)
        assertEquals(setOf("transactions/t1", "transactions/t2"), d.vault.recs.keys)
    }

    @Test fun `two devices change different fields offline and both keep their field`() {
        val a = Device(); val b = Device()
        a.local.edit("t1", 10, "description" to "Rewe", "category" to 0, "excluded" to 0)
        a.sync(); a.vault.reconcile(b.vault); b.sync()
        assertEquals("Rewe", b.local.field("t1", "description"))

        // Offline: A sets the category, B excludes it.
        a.local.edit("t1", 100, "category" to 2)
        b.local.edit("t1", 110, "excluded" to 1)
        a.sync(); b.sync()
        a.vault.reconcile(b.vault) // one of the two writes wins in the vault

        // Each device merges what the feed brings and writes the result back.
        repeat(3) { a.sync(); b.sync(); a.vault.reconcile(b.vault) }
        for (d in listOf(a, b)) {
            assertEquals("2", d.local.field("t1", "category"))
            assertEquals("1", d.local.field("t1", "excluded"))
        }
        assertEquals(a.vault.recs["transactions/t1"]!!.body, b.vault.recs["transactions/t1"]!!.body)
    }

    @Test fun `a write that lost in the vault is merged back, not dropped`() {
        val a = Device(); val b = Device()
        a.local.edit("t1", 10, "category" to 0, "description" to "Kiosk")
        a.sync(); a.vault.reconcile(b.vault); b.sync()
        // B writes the record twice (more writes in its history), A once, later.
        b.local.edit("t1", 50, "description" to "Kiosk am Eck"); b.sync()
        b.local.edit("t1", 60, "description" to "Kiosk am Eck 2"); b.sync()
        a.local.edit("t1", 200, "category" to 5); a.sync()
        a.vault.reconcile(b.vault)
        assertTrue(a.vault.recs["transactions/t1"]!!.body!!.contains("Kiosk am Eck 2")) // B won
        repeat(2) { a.sync(); b.sync(); a.vault.reconcile(b.vault) }
        for (d in listOf(a, b)) {
            assertEquals("5", d.local.field("t1", "category"))
            assertEquals("Kiosk am Eck 2", d.local.field("t1", "description"))
        }
    }

    @Test fun `a later edit beats an earlier delete, a later delete beats an earlier edit`() {
        val a = Device(); val b = Device()
        a.local.edit("m1", 10, "description" to "Bar", "source" to "manual")
        a.local.edit("m2", 10, "description" to "Taxi", "source" to "manual")
        a.sync(); a.vault.reconcile(b.vault); b.sync()

        // m1: A deletes at 100, B edits at 200 → back on both.
        // m2: B edits at 100, A deletes at 200 → gone on both.
        a.local.delete("m1", 100); b.local.edit("m1", 200, "description" to "Bar (Rechnung)")
        b.local.edit("m2", 100, "description" to "Taxi Flughafen"); a.local.delete("m2", 200)
        a.sync(); b.sync(); a.vault.reconcile(b.vault)
        repeat(3) { a.sync(); b.sync(); a.vault.reconcile(b.vault) }

        for (d in listOf(a, b)) {
            assertEquals("Bar (Rechnung)", d.local.field("m1", "description"))
            assertTrue("m2 gone", d.local.gone("m2"))
        }
    }

    @Test fun `first sync merges both ways`() {
        val a = Device(); val b = Device()
        a.local.edit("t1", 10, "category" to 1)
        a.sync(); a.vault.reconcile(b.vault)
        b.local.edit("t2", 20, "category" to 2) // B had data before it turned Eigenheim on
        b.sync(); a.vault.reconcile(b.vault); a.sync()
        for (d in listOf(a, b)) {
            assertEquals("1", d.local.field("t1", "category"))
            assertEquals("2", d.local.field("t2", "category"))
        }
    }

    @Test fun `merge picks the newer field and breaks ties the same way on both sides`() {
        fun body(v: String, t: Long) = Body("transactions", "x", JsonObject(mapOf("category" to JsonPrimitive(v))), mapOf("category" to t))
        assertEquals("3", SyncEngine.merge(body("2", 10), body("3", 11)).data["category"]!!.jsonPrimitive.content)
        assertEquals("2", SyncEngine.merge(body("2", 12), body("3", 11)).data["category"]!!.jsonPrimitive.content)
        val ab = SyncEngine.merge(body("2", 10), body("3", 10))
        val ba = SyncEngine.merge(body("3", 10), body("2", 10))
        assertEquals(ab.data, ba.data)
    }

    @Test fun `wimg Sync's device list stays out of the vault`() {
        val d = Device()
        d.local.rows["sync_devices/p1"] = Row("sync_devices", "p1", JsonObject(mapOf("name" to JsonPrimitive("Poco"))), 5)
        d.sync()
        assertTrue(d.vault.recs.isEmpty())
    }

    @Test fun `page json and row json round trip`() {
        val p = RowJson.page("""{"changes":[{"key":"transactions/a","at":5,"body":"{}"},{"key":"transactions/b","at":6,"deleted":true}],"mark":"m1","more":true,"reset":false}""")
        assertEquals(2, p.changes.size)
        assertNull(p.changes[1].body)
        assertEquals("m1", p.mark)
        assertTrue(p.more)
        val rows = listOf(Row("accounts", "a1", JsonObject(mapOf("name" to JsonPrimitive("Giro"))), 7))
        assertEquals(rows, RowJson.parse(RowJson.encode(rows)))
    }
}

/** Reversible stand-in for wimg's XChaCha20 (the real one is libwimg, tested in Zig). */
class FakeSealer(private val tag: String = "k1") : Sealer {
    override fun seal(plain: String) = "sealed[$tag]" + plain.reversed()
    override fun open(sealed: String): String? = if (sealed.startsWith("sealed[$tag]")) sealed.removePrefix("sealed[$tag]").reversed() else null
}

/** A store that doesn't encrypt (a plain folder, Drive). */
class PlainStore : SyncBackend by FakeVault() {
    val inner = FakeVault()
    override val encryptsForUs = false
    override fun put(key: String, body: String) = inner.put(key, body)
    override fun delete(key: String) = inner.delete(key)
    override fun get(key: String) = inner.get(key)
    override fun changes(mark: String, limit: Int) = inner.changes(mark, limit)
}

class SyncBackendTest {
    @Test fun `a backend that doesn't encrypt only ever sees sealed bodies`() {
        val plain = PlainStore()
        val backend = SealedBackend.around(plain, FakeSealer())
        val local = FakeLocal()
        local.edit("t1", 10, "description" to "Apotheke")
        val e = SyncEngine(backend, MemStore(), local)
        assertNull(e.sync().error)
        val stored = plain.inner.recs["transactions/t1"]!!.body!!
        assertTrue(stored.startsWith("sealed[k1]"))
        assertTrue("no plain text in the store", !stored.contains("Apotheke"))

        // A second device with the same key reads it; one with another key skips it.
        val other = FakeLocal()
        assertNull(SyncEngine(backend, MemStore(), other).sync().error)
        assertEquals("Apotheke", other.field("t1", "description"))
        val stranger = FakeLocal()
        SyncEngine(SealedBackend.around(plain, FakeSealer("k2")), MemStore(), stranger).sync()
        assertTrue(stranger.rows.isEmpty())
    }

    @Test fun `Eigenheim-like backends are not sealed twice`() {
        val v = FakeVault()
        assertTrue(SealedBackend.around(v, FakeSealer()) === v)
    }

    @Test fun `wimg-sync rows keep the format iPhones read, both ways`() {
        val sealer = FakeSealer()
        val body = Body("transactions", "t1", JsonObject(mapOf("category" to JsonPrimitive(3), "excluded" to JsonPrimitive(0))), mapOf("category" to 50L, "excluded" to 20L))
        val row = WimgServerBackend.rowOf(body, sealer)
        assertEquals(setOf("table", "id", "data", "updated_at"), row.keys)
        assertEquals("50", row["updated_at"]!!.jsonPrimitive.content)
        assertEquals("""{"category":3,"excluded":0}""", sealer.open(row["data"]!!.jsonPrimitive.content))

        val foreign = "{\"table\":\"transactions\",\"id\":\"x\",\"data\":\"sealed[other]abc\",\"updated_at\":70}"
        val answer = "{\"rows\":[" + row + "," + WimgServerBackend.deletionRow("transactions", "m1", 60, sealer) + "," + foreign + "]}"
        val changes = WimgServerBackend.changesOf(answer, sealer)
        assertEquals(2, changes.size) // the row of another key is left out
        val back = Body.decode(changes[0].body!!)!!
        assertEquals(body.data, back.data)
        assertEquals(mapOf("category" to 50L, "excluded" to 50L), back.f) // one time per row on that server
        assertEquals("transactions/m1", changes[1].key)
        assertNull(changes[1].body)
    }
}

class SyncBatchTest {
    @Test fun `many changes go up in batches, one refused row doesn't block the rest`() {
        val d = Device()
        d.vault.batchSize = 200
        for (n in 1..450) d.local.edit("t$n", 10, "amount" to n)
        d.vault.refuse = "transactions/t7"
        val r = d.sync()
        assertNull(r.error)
        assertEquals(449, d.vault.recs.size)
        assertTrue("batched: ${d.vault.batches}", d.vault.batches <= 3)
        assertEquals(1, d.store.outbox().size) // the refused one is kept
    }

    @Test fun `a failed local apply doesn't move the mark, the rows come again`() {
        val a = Device(); val b = Device()
        a.local.edit("t1", 10, "amount" to 5)
        a.sync()
        b.vault.recs.putAll(a.vault.recs); b.vault.seq = a.vault.seq
        b.local.failApply = true
        assertEquals("failed", b.sync().error)
        assertNull(b.local.rows["transactions/t1"])
        b.local.failApply = false
        assertNull(b.sync().error)
        assertEquals("5", b.local.field("t1", "amount"))
    }
}

class SyncTieTest {
    @Test fun `same time and different value send the pick up newer than both`() {
        // The Poco on 2026-12-12: rules sorted bookings without moving updated_at,
        // the server still had category 0 at the same time.
        val d = Device()
        val server = Body("transactions", "t1", JsonObject(mapOf("category" to JsonPrimitive(0))), mapOf("category" to 100L))
        d.vault.put(SyncEngine.key("transactions", "t1"), server.encode())
        d.local.rows["transactions/t1"] = Row("transactions", "t1", JsonObject(mapOf("category" to JsonPrimitive(2))), 100)
        assertNull(d.sync().error)
        val up = Body.decode(d.vault.recs["transactions/t1"]!!.body!!)!!
        assertEquals("2", up.data["category"]!!.jsonPrimitive.content)
        assertEquals(101L, up.newest) // a server that keeps only newer rows takes it
        assertEquals("2", d.local.field("t1", "category"))
    }
}
