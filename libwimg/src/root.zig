const std = @import("std");
const dbg = @import("dbg.zig");
const types = @import("types.zig");
const db_mod = @import("db.zig");
const parser = @import("parser.zig");
const categories = @import("categories.zig");
const summary = @import("summary.zig");
const period = @import("period.zig");
const practice = @import("practice.zig");
const tour = @import("tour.zig");
const crypto = @import("crypto.zig");
const recurring = @import("recurring.zig");
const import_mod = @import("import.zig");

const Db = db_mod.Db;
const Transaction = types.Transaction;
const ImportResult = types.ImportResult;

const fints_mod = @import("fints.zig");
const fints_report_mod = @import("fints_report.zig");
const fints_http_mod = @import("fints_http.zig");
const mt940_mod = @import("mt940.zig");
const camt_mod = @import("camt.zig");
const banks_mod = @import("banks.zig");

// --- Error reporting ---
var error_buf: [512]u8 = undefined;
var error_len: u32 = 0;

fn setError(comptime fmt: []const u8, args: anytype) void {
    const slice = std.fmt.bufPrint(&error_buf, fmt, args) catch {
        const msg = "error: format failed";
        @memcpy(error_buf[0..msg.len], msg);
        error_len = msg.len;
        return;
    };
    error_len = @intCast(slice.len);
}

/// Log a SQLite error with the actual error message from sqlite3_errmsg.
/// Sets the error buffer AND logs to console so failures are always visible.
fn sqliteError(comptime context: []const u8, handle: anytype) void {
    const sqlite_c = @import("sqlite_c.zig");
    const h: *sqlite_c.sqlite3 = switch (@TypeOf(handle)) {
        *sqlite_c.sqlite3 => handle,
        *db_mod.Db => handle.handle,
        else => {
            setError(context, .{});
            return;
        },
    };
    if (sqlite_c.sqlite3_errmsg(h)) |msg| {
        setError(context ++ ": {s}", .{msg});
    } else {
        setError(context, .{});
    }
}

// --- Memory for returned JSON (freed with wimg_free) ---
var ret_buf: [64 * 1024 * 1024]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&ret_buf);

// Global database instance
var global_db: ?Db = null;
/// Bumped whenever the database is opened or closed. A bank fetch gives libwimg's
/// lock back during network requests; if the database changed meanwhile (data
/// reset, practice), it stops instead of writing into the wrong one.
var db_gen: u32 = 0;

/// One bank call at a time: the session and the bank buffers are shared, and a
/// call waiting on the network no longer holds the apps' lock.
var fints_running = std.atomic.Value(bool).init(false);

fn fintsEnter(comptime name: []const u8) bool {
    if (fints_running.cmpxchgStrong(false, true, .acquire, .monotonic) != null) {
        setError(name ++ ": another bank request is running", .{});
        return false;
    }
    return true;
}

fn fintsLeave() void {
    fints_running.store(false, .release);
}

/// The fetch's database is gone or was swapped while the lock was given back.
fn dbChanged(gen: u32) bool {
    return global_db == null or db_gen != gen;
}

/// Copies a field out of `jsonExtractString`'s shared ring (other calls reuse it
/// while a bank call waits on the network). Too long for `buf`: null.
fn keepField(buf: []u8, s: []const u8) ?[]const u8 {
    if (s.len > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

// --- C ABI Exports ---

/// Get the last error message. Returns pointer to error string.
/// First 4 bytes = u32 length, then the string data.
export fn wimg_get_error() ?[*]const u8 {
    if (error_len == 0) return null;

    const out = fba.allocator().alloc(u8, error_len + 4) catch return null;
    const len_bytes: [4]u8 = @bitCast(error_len);
    out[0] = len_bytes[0];
    out[1] = len_bytes[1];
    out[2] = len_bytes[2];
    out[3] = len_bytes[3];
    @memcpy(out[4 .. 4 + error_len], error_buf[0..error_len]);
    return out.ptr;
}

/// Initialize the database. Returns 0 on success, -1 on error.
export fn wimg_init(path: [*:0]const u8) i32 {
    // Practice ("Zeig's mir"): only the practice database, never the real one.
    if (!practice.allowsPath(std.mem.sliceTo(path, 0))) {
        setError("wimg_init: refused outside the practice folder", .{});
        return -1;
    }
    if (global_db != null) {
        global_db.?.close();
    }

    db_gen +%= 1;
    global_db = Db.init(path) catch |err| {
        setError("wimg_init: db.init failed: {s}", .{@errorName(err)});
        return -1;
    };

    // Rules learned from a booking word ("BELASTUNG") filed whole kinds of
    // bookings into one category: undo them, then sort those bookings again.
    if (global_db.?.dropGenericLearnedRules() > 0) _ = wimg_auto_categorize();
    // Rules shipped with a new version: sort the uncategorised bookings with them.
    if (global_db.?.addNewDefaultRules() > 0) _ = wimg_auto_categorize();

    return 0;
}

/// Import a CSV file. Auto-detects format. Returns a pointer to a JSON string
/// with the import result, or null on error.
export fn wimg_import_csv(data: [*]const u8, len: u32) ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_import_csv: database not initialized", .{});
        return null;
    };

    const csv_data = data[0..len];

    // Batch-parse CSV into transactions (10K buffer reused per batch)
    const max_txns = 10000;
    const txn_buf = fba.allocator().alloc(Transaction, max_txns) catch {
        setError("wimg_import_csv: failed to allocate transaction buffer", .{});
        return null;
    };
    defer fba.allocator().free(txn_buf);

    var cursor = parser.ParseCursor{};
    var result = ImportResult{
        .total_rows = 0,
        .imported = 0,
        .skipped_duplicates = 0,
        .errors = 0,
    };
    var categorized: u32 = 0;
    var account_created = false;

    while (cursor.byte_offset < csv_data.len) {
        var batch_result: ImportResult = undefined;
        parser.parseCsvBatch(csv_data, &cursor, txn_buf, &batch_result);

        if (batch_result.imported == 0 and batch_result.total_rows == 0) break;

        // Insert batch into DB
        var batch_imported: u32 = 0;
        var batch_duplicates: u32 = 0;
        var batch_insert_errors: u32 = 0;

        for (txn_buf[0..batch_result.imported]) |*txn| {
            const inserted = database.insertTransaction(txn) catch {
                batch_insert_errors += 1;
                if (result.errors + batch_insert_errors <= 3) {
                    sqliteError("wimg_import_csv: insert failed", database.handle);
                }
                continue;
            };
            if (inserted) {
                batch_imported += 1;
            } else {
                batch_duplicates += 1;
            }
        }

        // Auto-categorize this batch
        for (txn_buf[0..batch_result.imported]) |*txn| {
            if (txn.category != .uncategorized) continue;
            const matched = categories.matchRules(database.handle, txn.descriptionSlice());
            if (matched != .uncategorized) {
                database.setCategoryById(&txn.id, matched) catch continue;
                categorized += 1;
            }
        }

        // Accumulate totals
        result.total_rows += batch_result.total_rows;
        result.imported += batch_imported;
        result.skipped_duplicates += batch_duplicates;
        result.errors += batch_result.errors + batch_insert_errors;
    }

    const format = cursor.format;

    // New bookings can complete a fixed cost or show a new price: detect again,
    // so Wiederkehrend and the price notice don't wait for "Erneut erkennen".
    if (result.imported > 0) _ = recurring.detectRecurring(&database) catch 0;

    // Auto-create account entry for this bank format (once)
    if (!account_created) {
        const account_info = accountInfoForFormat(format);
        database.ensureAccount(account_info.id, account_info.name, account_info.color) catch {};
        account_created = true;
    }

    // Serialize result to JSON (with format and categorized count)
    var json_buf: [512]u8 = undefined;
    const json_len = formatImportResultEx(&json_buf, &result, format, categorized) orelse {
        setError("wimg_import_csv: failed to format result JSON", .{});
        return null;
    };

    return makeLengthPrefixed(json_buf[0..json_len]);
}

// --- Statement files (MT940, CAMT) ---

/// At most this many bookings per statement file (a few years of a busy account).
const statement_max = 5000;

/// Preview of a statement file (MT940 or CAMT, recognized by content):
/// {"format","account","total_rows","duplicates","transactions":[…]}. Null with
/// the error "not a statement" for anything else, so the shell can try CSV.
/// `duplicates` counts what the import will skip (same account, day and amount).
export fn wimg_parse_statement(data: [*]const u8, len: u32) ?[*]const u8 {
    const bytes = data[0..len];
    const fmt = import_mod.detect(bytes) orelse {
        setError("not a statement", .{});
        return null;
    };
    const account = import_mod.accountFor(bytes, fmt);
    const txns = fba.allocator().alloc(Transaction, statement_max) catch {
        setError("wimg_parse_statement: out of memory", .{});
        return null;
    };
    defer fba.allocator().free(txns);
    const parsed = import_mod.parseStatement(bytes, fmt, account, txns);
    const list = txns[0..parsed.count];

    var duplicates: u32 = 0;
    if (global_db) |db_val| {
        var database = db_val;
        if (fba.allocator().alloc(bool, list.len)) |twin| {
            defer fba.allocator().free(twin);
            import_mod.markTwins(&database, list, twin);
            for (twin) |b| duplicates += @intFromBool(b);
        } else |_| {}
        for (list) |*txn| {
            if (txn.category != .uncategorized) continue;
            const matched = categories.matchRules(database.handle, txn.descriptionSlice());
            if (matched != .uncategorized) txn.category = matched;
        }
    }

    const buf_size: usize = 4 * 1024 * 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_parse_statement: failed to allocate output buffer", .{});
        return null;
    };
    var pos: usize = 4;
    const hdr = std.fmt.bufPrint(buf[4..], "{{\"format\":\"{s}\",\"account\":", .{fmt.name()}) catch {
        fba.allocator().free(buf);
        return null;
    };
    pos += hdr.len;
    pos += jsonQuoted(buf[pos .. buf_size + 4], account) orelse {
        fba.allocator().free(buf);
        return null;
    };
    const mid = std.fmt.bufPrint(buf[pos .. buf_size + 4], ",\"total_rows\":{d},\"duplicates\":{d},\"transactions\":[", .{ list.len, duplicates }) catch {
        fba.allocator().free(buf);
        return null;
    };
    pos += mid.len;
    for (list, 0..) |*txn, i| {
        const written = formatPreviewTransaction(buf[pos .. buf_size + 4], i == 0, &txn.id, txn.date.year, txn.date.month, txn.date.day, txn.descriptionSlice(), txn.amount_cents, &txn.currency, @backingInt(txn.category), txn.accountSlice()) orelse {
            setError("wimg_parse_statement: too many bookings for the preview", .{});
            fba.allocator().free(buf);
            return null;
        };
        pos += written;
    }
    if (pos + 2 > buf_size + 4) {
        fba.allocator().free(buf);
        return null;
    }
    buf[pos] = ']';
    buf[pos + 1] = '}';
    pos += 2;
    const body_len: u32 = @intCast(pos - 4);
    std.mem.writeInt(u32, buf[0..4], body_len, .little);
    return buf.ptr;
}

/// Imports a statement file (MT940 or CAMT) into the account of its bank (the
/// same account a FinTS connection to that bank fills). A booking whose twin
/// (account, day, amount) is already here is skipped, so a file next to fetched
/// bookings, or the same file twice, adds nothing twice. Sets the account balance
/// from the statement when it is newer. Same JSON as wimg_import_csv.
export fn wimg_import_statement(data: [*]const u8, len: u32) ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_import_statement: database not initialized", .{});
        return null;
    };
    const bytes = data[0..len];
    const fmt = import_mod.detect(bytes) orelse {
        setError("not a statement", .{});
        return null;
    };
    const account = import_mod.accountFor(bytes, fmt);
    const txns = fba.allocator().alloc(Transaction, statement_max) catch {
        setError("wimg_import_statement: out of memory", .{});
        return null;
    };
    defer fba.allocator().free(txns);
    const twin = fba.allocator().alloc(bool, statement_max) catch {
        setError("wimg_import_statement: out of memory", .{});
        return null;
    };
    defer fba.allocator().free(twin);

    const parsed = import_mod.parseStatement(bytes, fmt, account, txns);
    database.ensureAccount(account, account, "#4361ee") catch {};
    const applied = import_mod.apply(&database, txns[0..parsed.count], .day_and_amount, twin);
    if (applied.imported > 0) _ = recurring.detectRecurring(&database) catch 0;
    if (parsed.balance_date > 0) {
        var date_buf: [10]u8 = undefined;
        const d = parsed.balance_date;
        const date_str = std.fmt.bufPrint(&date_buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ d / 10000, (d / 100) % 100, d % 100 }) catch "";
        if (date_str.len > 0) database.setAccountBalance(account, parsed.balance_cents, date_str) catch {};
    }

    var json_buf: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"total_rows\":{d},\"imported\":{d},\"skipped_duplicates\":{d},\"errors\":{d},\"format\":\"{s}\",\"categorized\":0}}", .{
        parsed.count, applied.imported, applied.duplicates, parsed.errors, fmt.name(),
    }) catch return null;
    return makeLengthPrefixed(json);
}

/// `"text"` with JSON escaping, for small strings like an account name.
fn jsonQuoted(out: []u8, s: []const u8) ?usize {
    if (out.len < 2) return null;
    out[0] = '"';
    var pos: usize = 1;
    for (s) |ch| {
        if (pos + 7 > out.len) return null;
        switch (ch) {
            '"', '\\' => {
                out[pos] = '\\';
                out[pos + 1] = ch;
                pos += 2;
            },
            0...0x1f => {
                const w = std.fmt.bufPrint(out[pos..], "\\u{x:0>4}", .{ch}) catch return null;
                pos += w.len;
            },
            else => {
                out[pos] = ch;
                pos += 1;
            },
        }
    }
    out[pos] = '"';
    return pos + 1;
}

/// Parse CSV without importing into the database (preview only).
/// Returns a length-prefixed JSON string with format, total_rows, and transactions array.
export fn wimg_parse_csv(data: [*]const u8, len: u32) ?[*]const u8 {
    const csv_data = data[0..len];

    const max_txns = 2000;
    const txn_buf = fba.allocator().alloc(Transaction, max_txns) catch {
        setError("wimg_parse_csv: failed to allocate transaction buffer", .{});
        return null;
    };
    defer fba.allocator().free(txn_buf);

    var result: ImportResult = undefined;
    const format = parser.parseCsv(csv_data, txn_buf, &result);

    // Apply rule-based categorization (preview includes predicted categories)
    if (global_db) |database| {
        for (txn_buf[0..result.imported]) |*txn| {
            if (txn.category != .uncategorized) continue;
            const matched = categories.matchRules(database.handle, txn.descriptionSlice());
            if (matched != .uncategorized) {
                txn.category = matched;
            }
        }
    }

    // Serialize to JSON using manual building (same pattern as db.zig)
    const buf_size: usize = 1024 * 1024; // 1 MB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_parse_csv: failed to allocate output buffer", .{});
        return null;
    };

    var pos: usize = 4; // skip length prefix
    const out = buf[4..];

    // Header: {"format":"...","total_rows":N,"transactions":[
    const hdr = std.fmt.bufPrint(out, "{{\"format\":\"{s}\",\"total_rows\":{d},\"transactions\":[", .{
        format.name(), result.total_rows,
    }) catch {
        setError("wimg_parse_csv: failed to format header", .{});
        fba.allocator().free(buf);
        return null;
    };
    pos += hdr.len;

    // Write each transaction using db.zig helpers
    for (txn_buf[0..result.imported], 0..) |*txn, i| {
        const s = buf[pos .. buf_size + 4];
        const written = formatPreviewTransaction(
            s,
            i == 0,
            &txn.id,
            txn.date.year,
            txn.date.month,
            txn.date.day,
            txn.descriptionSlice(),
            txn.amount_cents,
            &txn.currency,
            @backingInt(txn.category),
            txn.accountSlice(),
        ) orelse {
            setError("wimg_parse_csv: buffer overflow at transaction {d}", .{i});
            fba.allocator().free(buf);
            return null;
        };
        pos += written;
    }

    // Close: ]}
    if (pos + 2 > buf_size + 4) {
        fba.allocator().free(buf);
        return null;
    }
    buf[pos] = ']';
    buf[pos + 1] = '}';
    pos += 2;

    const json_len = pos - 4;
    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Format a single transaction as JSON for the preview response.
/// Reuses db.zig helpers for amount formatting and JSON escaping.
fn formatPreviewTransaction(
    buf: []u8,
    first: bool,
    id: *const [32]u8,
    year: u16,
    month: u8,
    day: u8,
    desc: []const u8,
    amount_cents: i64,
    currency: *const [3]u8,
    category: u8,
    account: []const u8,
) ?usize {
    var pos: usize = 0;

    if (!first) {
        if (pos >= buf.len) return null;
        buf[pos] = ',';
        pos += 1;
    }

    // {"id":"
    const p1 = "{\"id\":\"";
    if (pos + p1.len + 32 > buf.len) return null;
    @memcpy(buf[pos .. pos + p1.len], p1);
    pos += p1.len;
    @memcpy(buf[pos .. pos + 32], id);
    pos += 32;

    // ","date":"YYYY-MM-DD"
    const p2 = "\",\"date\":\"";
    if (pos + p2.len + 10 > buf.len) return null;
    @memcpy(buf[pos .. pos + p2.len], p2);
    pos += p2.len;
    // Manual date formatting
    buf[pos] = '0' + @as(u8, @intCast(year / 1000));
    buf[pos + 1] = '0' + @as(u8, @intCast((year / 100) % 10));
    buf[pos + 2] = '0' + @as(u8, @intCast((year / 10) % 10));
    buf[pos + 3] = '0' + @as(u8, @intCast(year % 10));
    buf[pos + 4] = '-';
    buf[pos + 5] = '0' + month / 10;
    buf[pos + 6] = '0' + month % 10;
    buf[pos + 7] = '-';
    buf[pos + 8] = '0' + day / 10;
    buf[pos + 9] = '0' + day % 10;
    pos += 10;

    // ","description":"
    const p3 = "\",\"description\":\"";
    if (pos + p3.len > buf.len) return null;
    @memcpy(buf[pos .. pos + p3.len], p3);
    pos += p3.len;
    pos += db_mod.jsonEscapeString(buf[pos..], desc) orelse return null;

    // ","amount":
    const p4 = "\",\"amount\":";
    if (pos + p4.len > buf.len) return null;
    @memcpy(buf[pos .. pos + p4.len], p4);
    pos += p4.len;
    pos += db_mod.formatAmount(buf[pos..], amount_cents) orelse return null;

    // ,"currency":"EUR"
    const p5 = ",\"currency\":\"";
    if (pos + p5.len + 3 > buf.len) return null;
    @memcpy(buf[pos .. pos + p5.len], p5);
    pos += p5.len;
    @memcpy(buf[pos .. pos + 3], currency);
    pos += 3;

    // ","category":N
    const p6 = "\",\"category\":";
    if (pos + p6.len > buf.len) return null;
    @memcpy(buf[pos .. pos + p6.len], p6);
    pos += p6.len;
    pos += db_mod.formatInt(buf[pos..], category) orelse return null;

    // ,"account":"..."
    const p7 = ",\"account\":\"";
    if (pos + p7.len > buf.len) return null;
    @memcpy(buf[pos .. pos + p7.len], p7);
    pos += p7.len;
    pos += db_mod.jsonEscapeString(buf[pos..], account) orelse return null;

    const p8 = "\"}";
    if (pos + p8.len > buf.len) return null;
    @memcpy(buf[pos .. pos + p8.len], p8);
    pos += p8.len;

    return pos;
}

/// Re-run auto-categorization on all uncategorized transactions.
/// Returns number of newly categorized transactions, or -1 on error.
export fn wimg_auto_categorize() i32 {
    var database = global_db orelse {
        setError("wimg_auto_categorize: database not initialized", .{});
        return -1;
    };

    const sql =
        \\SELECT id, description FROM transactions WHERE category = 0;
    ;

    var stmt: ?*@import("sqlite_c.zig").sqlite3_stmt = null;
    const c = @import("sqlite_c.zig");
    const rc = c.sqlite3_prepare_v2(database.handle, sql, -1, &stmt, null);
    if (rc != c.SQLITE_OK or stmt == null) {
        sqliteError("wimg_auto_categorize: prepare failed", database.handle);
        return -1;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    const s = stmt.?;
    var count: i32 = 0;

    while (c.sqlite3_step(s) == c.SQLITE_ROW) {
        const id_ptr = c.sqlite3_column_text(s, 0) orelse continue;
        const desc_ptr = c.sqlite3_column_text(s, 1) orelse continue;
        const desc_len: usize = @intCast(c.sqlite3_column_bytes(s, 1));

        const matched = categories.matchRules(database.handle, desc_ptr[0..desc_len]);
        if (matched != .uncategorized) {
            const id_slice: *const [32]u8 = @ptrCast(id_ptr);
            database.setCategoryById(id_slice, matched) catch continue;
            count += 1;
        }
    }

    return count;
}

/// Get all transactions as a JSON array.
export fn wimg_get_transactions() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_transactions: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 8 * 1024 * 1024; // 8 MB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_transactions: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getTransactionsJson(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_transactions: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_transactions: buffer too small (4MB exceeded)", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Set the category for a transaction; the merchant's other bookings without
/// a real category follow. Returns how many others moved, -1 on error.
export fn wimg_set_category(id: [*]const u8, id_len: u32, category: u8) i32 {
    var database = global_db orelse {
        setError("wimg_set_category: database not initialized", .{});
        return -1;
    };
    const moved = database.setCategory(id, id_len, category) catch |err| {
        setError("wimg_set_category: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return @intCast(moved);
}

/// Set the excluded flag for a transaction.
export fn wimg_set_excluded(id: [*]const u8, id_len: u32, excluded: u8) i32 {
    var database = global_db orelse {
        setError("wimg_set_excluded: database not initialized", .{});
        return -1;
    };
    database.setExcluded(id, id_len, excluded) catch |err| {
        setError("wimg_set_excluded: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

// --- Debts ---

/// Get all debts as JSON array.
export fn wimg_get_debts() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_debts: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 32 * 1024; // 32 KB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_debts: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getDebtsJson(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_debts: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_debts: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Add a debt. JSON input: {"id":"...","name":"...","total":1234.56,"monthly":100.00}
export fn wimg_add_debt(data: [*]const u8, len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_add_debt: database not initialized", .{});
        return -1;
    };

    // Simple JSON parsing: find id, name, total, monthly fields
    const json = data[0..len];

    const id = jsonExtractString(json, "\"id\"") orelse {
        setError("wimg_add_debt: missing id field", .{});
        return -1;
    };
    const name_val = jsonExtractString(json, "\"name\"") orelse {
        setError("wimg_add_debt: missing name field", .{});
        return -1;
    };
    const total = jsonExtractNumber(json, "\"total\"") orelse {
        setError("wimg_add_debt: missing total field", .{});
        return -1;
    };
    const monthly = jsonExtractNumber(json, "\"monthly\"") orelse 0;

    database.insertDebt(
        id.ptr,
        @intCast(id.len),
        name_val.ptr,
        @intCast(name_val.len),
        total,
        monthly,
    ) catch |err| {
        setError("wimg_add_debt: insert failed: {s}", .{@errorName(err)});
        return -1;
    };

    return 0;
}

/// Mark a debt as partially paid.
export fn wimg_mark_debt_paid(id: [*]const u8, id_len: u32, amount_cents: i64) i32 {
    var database = global_db orelse {
        setError("wimg_mark_debt_paid: database not initialized", .{});
        return -1;
    };

    database.markDebtPaid(id, id_len, amount_cents) catch |err| {
        setError("wimg_mark_debt_paid: failed: {s}", .{@errorName(err)});
        return -1;
    };

    return 0;
}

/// Delete a debt.
export fn wimg_delete_debt(id: [*]const u8, id_len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_delete_debt: database not initialized", .{});
        return -1;
    };

    database.deleteDebt(id, id_len) catch |err| {
        setError("wimg_delete_debt: failed: {s}", .{@errorName(err)});
        return -1;
    };

    return 0;
}

// --- Savings Goals ---

export fn wimg_get_goals() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_goals: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 32 * 1024; // 32 KB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_goals: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getGoalsJson(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_goals: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_goals: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Add a savings goal. JSON input: {"id":"...","name":"...","icon":"...","target":1234,"deadline":"2026-12-31"}
export fn wimg_add_goal(data: [*]const u8, len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_add_goal: database not initialized", .{});
        return -1;
    };

    const json = data[0..len];

    const id = jsonExtractString(json, "\"id\"") orelse {
        setError("wimg_add_goal: missing id field", .{});
        return -1;
    };
    const name_val = jsonExtractString(json, "\"name\"") orelse {
        setError("wimg_add_goal: missing name field", .{});
        return -1;
    };
    const icon_val = jsonExtractString(json, "\"icon\"") orelse "🎯";
    const target = jsonExtractNumber(json, "\"target\"") orelse {
        setError("wimg_add_goal: missing target field", .{});
        return -1;
    };
    const deadline_val = jsonExtractString(json, "\"deadline\"");

    database.insertGoal(
        id.ptr,
        @intCast(id.len),
        name_val.ptr,
        @intCast(name_val.len),
        icon_val.ptr,
        @intCast(icon_val.len),
        target,
        if (deadline_val) |dl| dl.ptr else null,
        if (deadline_val) |dl| @intCast(dl.len) else 0,
    ) catch |err| {
        setError("wimg_add_goal: insert failed: {s}", .{@errorName(err)});
        return -1;
    };

    return 0;
}

/// Contribute to a savings goal.
export fn wimg_contribute_goal(id: [*]const u8, id_len: u32, amount_cents: i64) i32 {
    var database = global_db orelse {
        setError("wimg_contribute_goal: database not initialized", .{});
        return -1;
    };

    database.contributeGoal(id, id_len, amount_cents) catch |err| {
        setError("wimg_contribute_goal: failed: {s}", .{@errorName(err)});
        return -1;
    };

    return 0;
}

/// Delete a savings goal.
export fn wimg_delete_goal(id: [*]const u8, id_len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_delete_goal: database not initialized", .{});
        return -1;
    };

    database.deleteGoal(id, id_len) catch |err| {
        setError("wimg_delete_goal: failed: {s}", .{@errorName(err)});
        return -1;
    };

    return 0;
}

/// Undo the last action. Returns pointer to length-prefixed JSON, or null if nothing to undo.
// --- Recurring: user decisions (board 26) ---

fn recurringCall(comptime name: []const u8, r: anyerror!void) i32 {
    r catch |err| {
        setError(name ++ ": failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

/// "Nicht wiederkehrend" (hidden != 0) or "Wieder anzeigen".
export fn wimg_set_recurring_hidden(id: [*]const u8, id_len: u32, hidden: u8) i32 {
    var database = global_db orelse return -1;
    return recurringCall("wimg_set_recurring_hidden", database.setRecurringHidden(id[0..id_len], hidden != 0));
}

/// Edit panel: empty name / category < 0 / empty interval = as detected;
/// fixed_cents == minInt(i64) = automatic amount.
export fn wimg_edit_recurring(id: [*]const u8, id_len: u32, name: [*]const u8, name_len: u32, category: i32, interval: [*]const u8, interval_len: u32, fixed_cents: i64) i32 {
    var database = global_db orelse return -1;
    var nbuf: [256]u8 = undefined;
    const n = parser.toUtf8(&nbuf, name[0..name_len]);
    const fixed: ?i64 = if (fixed_cents == std.math.minInt(i64)) null else fixed_cents;
    return recurringCall("wimg_edit_recurring", database.editRecurring(id[0..id_len], nbuf[0..n], category, interval[0..interval_len], fixed));
}

/// "Stimmt, neuer Preis".
export fn wimg_accept_recurring_price(id: [*]const u8, id_len: u32) i32 {
    var database = global_db orelse return -1;
    return recurringCall("wimg_accept_recurring_price", database.acceptRecurringPrice(id[0..id_len]));
}

/// "Einmalige Zahlung" (oneoff != 0) or "gehört dazu"; run detection afterwards.
export fn wimg_set_recurring_oneoff(pattern_id: [*]const u8, pattern_len: u32, tx_id: [*]const u8, tx_len: u32, oneoff: u8) i32 {
    var database = global_db orelse return -1;
    return recurringCall("wimg_set_recurring_oneoff", database.setRecurringOneoff(pattern_id[0..pattern_len], tx_id[0..tx_len], oneoff != 0));
}

// --- Rules + manual entries (board 22) ---

/// All categorisation rules as length-prefixed JSON [{id, pattern, category, priority}].
export fn wimg_get_rules() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_rules: database not initialized", .{});
        return null;
    };
    const buf_size: usize = 64 * 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_rules: failed to allocate buffer", .{});
        return null;
    };
    const n = (database.getRulesJson(buf.ptr + 4, buf_size) catch null) orelse {
        setError("wimg_get_rules: query failed", .{});
        fba.allocator().free(buf);
        return null;
    };
    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(n)));
    @memcpy(buf[0..4], &len_bytes);
    return buf.ptr;
}

// --- Gehaltsmonat (periods) ---

fn lengthPrefixed(name: []const u8, size: usize, comptime fill: fn ([]u8) ?usize) ?[*]const u8 {
    const buf = fba.allocator().alloc(u8, size + 4) catch {
        setError("{s}: failed to allocate buffer", .{name});
        return null;
    };
    const n = fill(buf[4..]) orelse {
        setError("{s}: failed", .{name});
        fba.allocator().free(buf);
        return null;
    };
    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(n)));
    @memcpy(buf[0..4], &len_bytes);
    return buf.ptr;
}

var periods_args: struct { today: u32 = 0, count: u32 = 0 } = .{};

/// Periods for Übersicht, Rückblick, Umsätze, widgets: the chosen mode, the
/// salary wimg found (if any) and [count] periods, newest first. today = YYYYMMDD.
export fn wimg_get_periods(today_ymd: u32, count: u32) ?[*]const u8 {
    if (global_db == null) {
        setError("wimg_get_periods: database not initialized", .{});
        return null;
    }
    periods_args = .{ .today = today_ymd, .count = @min(count, 48) };
    return lengthPrefixed("wimg_get_periods", 64 * 1024, struct {
        fn fill(out: []u8) ?usize {
            var database = global_db.?;
            return period.periodsJson(&database, periods_args.today, periods_args.count, out);
        }
    }.fill);
}

/// Summary of any range of days (YYYYMMDD, inclusive), like wimg_get_summary_filtered.
export fn wimg_get_summary_range(from_ymd: u32, to_ymd: u32, acct: [*]const u8, acct_len: u32) ?[*]const u8 {
    const database = global_db orelse {
        setError("wimg_get_summary_range: database not initialized", .{});
        return null;
    };
    const buf_size: usize = 8 * 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_summary_range: failed to allocate buffer", .{});
        return null;
    };
    const n = summary.getSummaryJsonRange(database.handle, from_ymd, to_ymd, buf.ptr + 4, buf_size, acct, acct_len) orelse {
        sqliteError("wimg_get_summary_range: failed", database.handle);
        fba.allocator().free(buf);
        return null;
    };
    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(n)));
    @memcpy(buf[0..4], &len_bytes);
    return buf.ptr;
}

/// "Ein Monat beginnt": "calendar", "salary" or "day" (with [day] 1–28). Synced.
export fn wimg_set_period_mode(mode_ptr: [*]const u8, mode_len: u32, day: u32) i32 {
    var database = global_db orelse {
        setError("wimg_set_period_mode: database not initialized", .{});
        return -1;
    };
    const mode = mode_ptr[0..mode_len];
    if (std.meta.stringToEnum(period.Mode, mode) == null) {
        setError("wimg_set_period_mode: unknown mode", .{});
        return -1;
    }
    database.setSetting("period_mode", mode) catch return -1;
    if (day >= 1 and day <= 28) {
        var b: [4]u8 = undefined;
        const d = std.fmt.bufPrint(&b, "{d}", .{day}) catch return -1;
        database.setSetting("period_day", d) catch return -1;
    }
    return 0;
}

/// "Ist das dein Gehalt?" for a payer key: 1 = yes, 0 = no, 2 = only this one.
export fn wimg_salary_answer(key_ptr: [*]const u8, key_len: u32, answer: u8) i32 {
    var database = global_db orelse {
        setError("wimg_salary_answer: database not initialized", .{});
        return -1;
    };
    period.answerSalary(&database, key_ptr[0..key_len], answer) catch |err| {
        setError("wimg_salary_answer: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

// --- wimg Sync devices ---

/// This device is still linked: {"id","name","kind"}. 0 = ok, 1 = another
/// device removed it (stop syncing), -1 = error.
export fn wimg_touch_device(data: [*]const u8, len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_touch_device: database not initialized", .{});
        return -1;
    };
    const json = data[0..len];
    const id = jsonExtractString(json, "\"id\"") orelse {
        setError("wimg_touch_device: missing id", .{});
        return -1;
    };
    const ok = database.touchDevice(id, jsonExtractString(json, "\"name\"") orelse "", jsonExtractString(json, "\"kind\"") orelse "") catch |err| {
        setError("wimg_touch_device: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return if (ok) 0 else 1;
}

/// Linked devices: [{"id","name","kind","last_seen"}], most recently seen first.
export fn wimg_get_devices() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_devices: database not initialized", .{});
        return null;
    };
    const buf_size: usize = 32 * 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_devices: failed to allocate buffer", .{});
        return null;
    };
    const n = (database.getDevicesJson(buf[4..]) catch null) orelse {
        setError("wimg_get_devices: query failed", .{});
        fba.allocator().free(buf);
        return null;
    };
    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(n)));
    @memcpy(buf[0..4], &len_bytes);
    return buf.ptr;
}

/// Removes a device from wimg Sync; it stops syncing once it pulls the change.
export fn wimg_remove_device(id: [*]const u8, id_len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_remove_device: database not initialized", .{});
        return -1;
    };
    database.removeDevice(id[0..id_len]) catch |err| {
        setError("wimg_remove_device: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

/// Deletes a rule; reset != 0 also makes the transactions it sorted uncategorised.
export fn wimg_delete_rule(id: i64, reset: u8) i32 {
    var database = global_db orelse {
        setError("wimg_delete_rule: database not initialized", .{});
        return -1;
    };
    database.deleteRule(id, reset != 0) catch |err| {
        setError("wimg_delete_rule: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

/// Adds a transaction entered by hand (e.g. cash). [date] is "YYYY-MM-DD".
/// Its id includes the time of entry, so two identical entries on one day stay
/// two; it is never matched or overwritten by a bank import.
export fn wimg_add_manual_transaction(date_ptr: [*]const u8, date_len: u32, desc_ptr: [*]const u8, desc_len: u32, amount_cents: i64, category: u8, acct_ptr: [*]const u8, acct_len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_add_manual_transaction: database not initialized", .{});
        return -1;
    };
    const date_s = date_ptr[0..date_len];
    if (date_s.len != 10) {
        setError("wimg_add_manual_transaction: bad date", .{});
        return -1;
    }
    const date = types.Date{
        .year = std.fmt.parseInt(u16, date_s[0..4], 10) catch return -1,
        .month = std.fmt.parseInt(u8, date_s[5..7], 10) catch return -1,
        .day = std.fmt.parseInt(u8, date_s[8..10], 10) catch return -1,
    };
    const account = acct_ptr[0..acct_len];
    var txn: Transaction = undefined;
    txn.date = date;
    txn.amount_cents = amount_cents;
    txn.currency = "EUR".*;
    txn.category = types.Category.fromInt(category);
    parser.setAccount(&txn, account);
    txn.description_len = @intCast(parser.toUtf8(&txn.description, desc_ptr[0..desc_len]));
    var seed_buf: [300]u8 = undefined;
    const seed = std.fmt.bufPrint(&seed_buf, "manual:{d}:{s}", .{ db_mod.nowMs(), txn.descriptionSlice() }) catch txn.descriptionSlice();
    txn.id = parser.computeHash(date, seed, amount_cents, account);
    database.ensureAccount(account, account, "#8A857C") catch {};
    _ = database.insertTransaction(&txn) catch |err| {
        setError("wimg_add_manual_transaction: failed: {s}", .{@errorName(err)});
        return -1;
    };
    database.markManual(&txn.id) catch {};
    return 0;
}

/// Deletes a manual entry for good, on every device (sync carries a deletion
/// marker). Bank bookings can't be deleted. 0 ok, 1 not a manual entry, -1 error.
export fn wimg_delete_transaction(id: [*]const u8, id_len: u32) i32 {
    var database = global_db orelse return -1;
    const ok = database.deleteManualTransaction(id[0..id_len]) catch return -1;
    return if (ok) 0 else 1;
}

/// Edits a manual entry. Date "YYYY-MM-DD". 0 ok, 1 not a manual entry, -1 error.
export fn wimg_update_manual_transaction(id: [*]const u8, id_len: u32, date_ptr: [*]const u8, date_len: u32, desc_ptr: [*]const u8, desc_len: u32, amount_cents: i64, category: u8, acct_ptr: [*]const u8, acct_len: u32) i32 {
    var database = global_db orelse return -1;
    const d = date_ptr[0..date_len];
    if (d.len != 10) return -1;
    const year = std.fmt.parseInt(u16, d[0..4], 10) catch return -1;
    const month = std.fmt.parseInt(u8, d[5..7], 10) catch return -1;
    const day = std.fmt.parseInt(u8, d[8..10], 10) catch return -1;
    var desc_buf: [256]u8 = undefined;
    const n = parser.toUtf8(&desc_buf, desc_ptr[0..desc_len]);
    const account = acct_ptr[0..acct_len];
    database.ensureAccount(account, account, "#8A857C") catch {};
    const ok = database.updateManualTransaction(id[0..id_len], year, month, day, desc_buf[0..n], amount_cents, category, account) catch return -1;
    return if (ok) 0 else 1;
}

export fn wimg_undo() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_undo: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_undo: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.undo(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_undo: failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Redo the last undone action. Returns pointer to length-prefixed JSON, or null if nothing to redo.
export fn wimg_redo() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_redo: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_redo: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.redo(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_redo: failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

// --- Sync ---

/// Get all rows changed since `since_ts` (unix ms). Returns length-prefixed JSON.
export fn wimg_get_changes(since_ts: i64) ?[*]const u8 {
    if (practice.active()) {
        setError("wimg_get_changes: off in practice", .{});
        return null;
    }
    var database = global_db orelse {
        setError("wimg_get_changes: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 8 * 1024 * 1024; // 8 MB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_changes: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getChangesJson(since_ts, buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_changes: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_changes: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Apply incoming sync changes (JSON). Returns count of applied rows, or -1 on error.
export fn wimg_apply_changes(data: [*]const u8, len: u32) i32 {
    if (practice.active()) {
        setError("wimg_apply_changes: off in practice", .{});
        return -1;
    }
    var database = global_db orelse {
        setError("wimg_apply_changes: database not initialized", .{});
        return -1;
    };

    const result = database.applyChanges(data[0..len]) catch |err| {
        setError("wimg_apply_changes: failed: {s}", .{@errorName(err)});
        return -1;
    };

    return result;
}

// --- Accounts ---

/// Get all accounts as JSON array.
export fn wimg_get_accounts() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_accounts: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 8 * 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_accounts: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getAccountsJson(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_accounts: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_accounts: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Add an account. JSON input: {"id":"...","name":"...","color":"#..."}
export fn wimg_add_account(data: [*]const u8, len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_add_account: database not initialized", .{});
        return -1;
    };

    const json = data[0..len];
    const id = jsonExtractString(json, "\"id\"") orelse {
        setError("wimg_add_account: missing id field", .{});
        return -1;
    };
    const name_val = jsonExtractString(json, "\"name\"") orelse {
        setError("wimg_add_account: missing name field", .{});
        return -1;
    };
    const color = jsonExtractString(json, "\"color\"") orelse "#4361ee";

    database.insertAccount(
        id.ptr,
        @intCast(id.len),
        name_val.ptr,
        @intCast(name_val.len),
        color.ptr,
        @intCast(color.len),
    ) catch |err| {
        setError("wimg_add_account: insert failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

/// Update an account. JSON input: {"id":"...","name":"...","color":"#..."}
export fn wimg_update_account(data: [*]const u8, len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_update_account: database not initialized", .{});
        return -1;
    };

    const json = data[0..len];
    const id = jsonExtractString(json, "\"id\"") orelse {
        setError("wimg_update_account: missing id field", .{});
        return -1;
    };
    const name_val = jsonExtractString(json, "\"name\"") orelse {
        setError("wimg_update_account: missing name field", .{});
        return -1;
    };
    const color = jsonExtractString(json, "\"color\"") orelse "#4361ee";

    database.updateAccount(
        id.ptr,
        @intCast(id.len),
        name_val.ptr,
        @intCast(name_val.len),
        color.ptr,
        @intCast(color.len),
    ) catch |err| {
        setError("wimg_update_account: update failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

/// Delete an account by ID.
export fn wimg_delete_account(id: [*]const u8, id_len: u32) i32 {
    var database = global_db orelse {
        setError("wimg_delete_account: database not initialized", .{});
        return -1;
    };

    database.deleteAccount(id, id_len) catch |err| {
        setError("wimg_delete_account: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

/// "Konten ein- und ausblenden": a hidden account leaves "Alle Konten" lists and sums.
export fn wimg_set_account_hidden(id: [*]const u8, id_len: u32, hidden: u8) i32 {
    var database = global_db orelse {
        setError("wimg_set_account_hidden: database not initialized", .{});
        return -1;
    };
    database.setAccountHidden(id[0..id_len], hidden != 0) catch |err| {
        setError("wimg_set_account_hidden: failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

/// Get transactions filtered by account. Pass empty string / 0 len for all.
export fn wimg_get_transactions_filtered(acct: [*]const u8, acct_len: u32) ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_transactions_filtered: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 8 * 1024 * 1024; // 8 MB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_transactions_filtered: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getTransactionsJsonFiltered(buf.ptr + 4, buf_size, acct, acct_len) catch |err| {
        setError("wimg_get_transactions_filtered: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_transactions_filtered: buffer too small (4MB exceeded)", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Not-yet-booked transactions from the last bank fetch (device-only, never summed).
/// Uncategorised spending grouped by merchant, largest first:
/// [{"key","title","count","total","id"}]. `wimg_set_category(id, …)` sorts
/// the whole group (same keyword).
export fn wimg_get_uncategorized(acct: [*]const u8, acct_len: u32, from_ymd: u32, to_ymd: u32) ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_uncategorized: database not initialized", .{});
        return null;
    };
    const buf_size: usize = 256 * 1024; // at most 400 groups
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_uncategorized: failed to allocate buffer", .{});
        return null;
    };
    const json_len = database.uncategorizedGroupsJson(buf[4..], acct, acct_len, from_ymd, to_ymd) catch |err| {
        setError("wimg_get_uncategorized: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_uncategorized: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };
    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    @memcpy(buf[0..4], &len_bytes);
    return buf.ptr;
}

export fn wimg_get_pending(acct: [*]const u8, acct_len: u32) ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_pending: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 512 * 1024; // pending lists are short
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_pending: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getPendingJsonFiltered(buf.ptr + 4, buf_size, acct, acct_len) catch |err| {
        setError("wimg_get_pending: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_pending: buffer too small (4MB exceeded)", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Get summary filtered by account.
export fn wimg_get_summary_filtered(year: u32, month: u32, acct: [*]const u8, acct_len: u32) ?[*]const u8 {
    const database = global_db orelse {
        setError("wimg_get_summary_filtered: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 8 * 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_summary_filtered: failed to allocate buffer", .{});
        return null;
    };

    const json_len = summary.getSummaryJsonFiltered(
        database.handle,
        @intCast(year),
        @intCast(month),
        buf.ptr + 4,
        buf_size,
        acct,
        acct_len,
    ) orelse {
        sqliteError("wimg_get_summary_filtered: failed", database.handle);
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

// --- Recurring ---

/// Detect recurring payment patterns from transaction history.
/// Returns count of patterns detected, or -1 on error.
export fn wimg_detect_recurring() i32 {
    var database = global_db orelse {
        setError("wimg_detect_recurring: database not initialized", .{});
        return -1;
    };

    const count = recurring.detectRecurring(&database) catch |err| {
        setError("wimg_detect_recurring: failed: {s}", .{@errorName(err)});
        return -1;
    };

    return count;
}

/// Get all active recurring patterns as JSON array.
/// Payments that belong to one recurring pattern, newest first, as a
/// length-prefixed JSON array: [{"id","date","amount"}]. Unknown ids give [].
export fn wimg_get_recurring_payments(id_ptr: [*]const u8, id_len: u32) ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_recurring_payments: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 256 * 1024;
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_recurring_payments: failed to allocate buffer", .{});
        return null;
    };

    const json_len = recurring.paymentsJson(&database, id_ptr[0..id_len], buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_recurring_payments: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_recurring_payments: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    @memcpy(buf[0..4], &len_bytes);
    return buf.ptr;
}

export fn wimg_get_recurring() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_recurring: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 32 * 1024; // 32 KB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_recurring: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getRecurringJson(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_recurring: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_recurring: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Get all category metadata as a JSON array (static, no DB needed).
/// Returns length-prefixed JSON: [{"id":0,"name":"...","color":"#...","icon":"..."}, ...]
export fn wimg_get_categories() ?[*]const u8 {
    const Category = types.Category;
    const all_cats = [_]Category{
        .uncategorized, .groceries,     .dining,        .transport,
        .housing,       .utilities,     .entertainment, .shopping,
        .health,        .insurance,     .income,        .transfer,
        .cash,          .subscriptions, .travel,        .education,
        .other,
    };

    var buf: [4096]u8 = undefined;
    var pos: usize = 0;

    buf[pos] = '[';
    pos += 1;

    for (all_cats, 0..) |cat, i| {
        if (i > 0) {
            buf[pos] = ',';
            pos += 1;
        }

        const p1 = "{\"id\":";
        @memcpy(buf[pos .. pos + p1.len], p1);
        pos += p1.len;
        pos += db_mod.formatInt(buf[pos..], @as(u32, @backingInt(cat))) orelse return null;

        const p2 = ",\"name\":\"";
        @memcpy(buf[pos .. pos + p2.len], p2);
        pos += p2.len;

        const name = cat.germanName();
        pos += db_mod.jsonEscapeString(buf[pos..], name) orelse return null;

        const p3 = "\",\"color\":\"";
        @memcpy(buf[pos .. pos + p3.len], p3);
        pos += p3.len;

        const color = cat.color();
        @memcpy(buf[pos .. pos + color.len], color);
        pos += color.len;

        const p4 = "\",\"icon\":\"";
        @memcpy(buf[pos .. pos + p4.len], p4);
        pos += p4.len;

        const icon = cat.icon();
        pos += db_mod.jsonEscapeString(buf[pos..], icon) orelse return null;

        const p5 = "\"}";
        @memcpy(buf[pos .. pos + p5.len], p5);
        pos += p5.len;
    }

    buf[pos] = ']';
    pos += 1;

    return makeLengthPrefixed(buf[0..pos]);
}

// --- Lifecycle ---

/// Close the database and free resources.
/// Close the database and free resources.
export fn wimg_close() void {
    if (global_db) |*database| {
        database.close();
        global_db = null;
        db_gen +%= 1;
    }
}

/// Free a pointer previously returned by other wimg_ functions.
// ============================================================
// Practice ("Zeig's mir" tours, docs/show-me-tours.md)
// ============================================================

/// Practice mode on for this process: from now on only a database inside `dir`
/// opens, and sync and bank calls refuse. Close the real database first
/// (Android: the practice process never opened it). 0 ok, -1 bad folder.
export fn wimg_practice_begin(dir_ptr: [*]const u8, dir_len: u32) i32 {
    if (!practice.begin(dir_ptr[0..dir_len])) {
        setError("wimg_practice_begin: folder missing", .{});
        return -1;
    }
    if (global_db) |*d| {
        d.close();
        global_db = null;
    }
    return 0;
}

/// Leaves practice: closes the practice database. The shell deletes the folder
/// and opens the real database again (iOS); Android's practice process just ends.
export fn wimg_practice_end() void {
    if (global_db) |*d| {
        d.close();
        global_db = null;
    }
    practice.end();
}

export fn wimg_practice_active() i32 {
    return if (practice.active()) 1 else 0;
}

/// Made-up data for demo mode and practice (one set for both apps; was
/// DemoDataService in each). Four months up to `today_ymd`: salary on the 27th,
/// rent, subscriptions, shops, a cash account, and for the Unkategorisiert tour
/// one merchant with four uncategorised bookings today ("KIOSK AM BAHNHOF").
/// Deterministic for a day. Gehaltsmonat on. 0 ok, -1 on error.
export fn wimg_seed_demo(today_ymd: u32) i32 {
    if (global_db == null) {
        setError("wimg_seed_demo: database not initialized", .{});
        return -1;
    }
    const S = struct {
        var csv: [128 * 1024]u8 = undefined;
    };
    var w = std.Io.Writer.fixed(&S.csv);
    seedCsv(&w, today_ymd) catch {
        setError("wimg_seed_demo: csv too big", .{});
        return -1;
    };
    const csv = w.buffered();
    const res = wimg_import_csv(csv.ptr, @intCast(csv.len)) orelse return -1;
    wimg_free(res, 0);

    // A second account: cash entered by hand.
    const cash = [_]struct { back: u32, desc: []const u8, cents: i64 }{
        .{ .back = 2, .desc = "WOCHENMARKT", .cents = -1840 },
        .{ .back = 6, .desc = "BAECKEREI MUSTERMANN", .cents = -760 },
        .{ .back = 11, .desc = "FLOHMARKT", .cents = -2500 },
    };
    for (cash) |c| {
        var db: [10]u8 = undefined;
        const d = std.fmt.bufPrint(&db, "{s}", .{isoDate(seedDaysBefore(today_ymd, c.back))}) catch continue;
        const acct = "Bargeld";
        _ = wimg_add_manual_transaction(d.ptr, @intCast(d.len), c.desc.ptr, @intCast(c.desc.len), c.cents, 0, acct.ptr, acct.len);
    }
    _ = wimg_auto_categorize();
    _ = wimg_detect_recurring();
    const mode = "salary";
    _ = wimg_set_period_mode(mode.ptr, mode.len, 0);
    const key = "MUSTER GMBH GEHALT";
    _ = wimg_salary_answer(key.ptr, key.len, 1);
    return 0;
}

/// The tours: [{id, title, desc, seconds, steps}] for the "Zeig's mir" list.
export fn wimg_tour_list() ?[*]const u8 {
    const S = struct {
        var buf: [8 * 1024]u8 = undefined;
    };
    var w = std.Io.Writer.fixed(&S.buf);
    w.writeByte('[') catch return null;
    for (tour.tours, 0..) |t, i| {
        if (i > 0) w.writeByte(',') catch return null;
        w.writeAll(std.mem.trim(u8, t.json, " \n")) catch return null;
    }
    w.writeByte(']') catch return null;
    return makeLengthPrefixed(w.buffered());
}

/// One tour's JSON (steps with target, text, event; the end card), null if unknown.
export fn wimg_tour_get(id_ptr: [*]const u8, id_len: u32) ?[*]const u8 {
    const json = tour.find(id_ptr[0..id_len]) orelse {
        setError("wimg_tour_get: unknown tour", .{});
        return null;
    };
    return makeLengthPrefixed(json);
}

/// The step after an event (0-based; = step count when done, -1 when skipped).
/// Events: the current step's event, "reset", "skip"; others change nothing.
export fn wimg_tour_step(id_ptr: [*]const u8, id_len: u32, step: i32, ev_ptr: [*]const u8, ev_len: u32) i32 {
    return tour.next(id_ptr[0..id_len], step, ev_ptr[0..ev_len]);
}

const month_names = [_][]const u8{ "", "JANUAR", "FEBRUAR", "MAERZ", "APRIL", "MAI", "JUNI", "JULI", "AUGUST", "SEPTEMBER", "OKTOBER", "NOVEMBER", "DEZEMBER" };

fn daysIn(y: u32, m: u32) u32 {
    return switch (m) {
        2 => if ((y % 4 == 0 and y % 100 != 0) or y % 400 == 0) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

fn seedDaysBefore(ymd: u32, n: u32) u32 {
    var y = ymd / 10000;
    var m = (ymd / 100) % 100;
    var d = ymd % 100;
    var left = n;
    while (left > 0) : (left -= 1) {
        if (d > 1) d -= 1 else {
            if (m > 1) m -= 1 else {
                m = 12;
                y -= 1;
            }
            d = daysIn(y, m);
        }
    }
    return y * 10000 + m * 100 + d;
}

fn isoDate(ymd: u32) [10]u8 {
    var b: [10]u8 = undefined;
    _ = std.fmt.bufPrint(&b, "{d:0>4}-{d:0>2}-{d:0>2}", .{ ymd / 10000, (ymd / 100) % 100, ymd % 100 }) catch unreachable;
    return b;
}

fn seedRow(w: *std.Io.Writer, ymd: u32, desc: []const u8, cents: i64) !void {
    const a: u64 = @abs(cents);
    const eur = a / 100;
    try w.print("\"{d:0>2}.{d:0>2}.{d:0>4}\";\"{d:0>2}.{d:0>2}.{d:0>4}\";\"Lastschrift\";\"{s}\";\"{s}", .{
        ymd % 100, (ymd / 100) % 100, ymd / 10000, ymd % 100, (ymd / 100) % 100, ymd / 10000, desc, if (cents < 0) "-" else "",
    });
    if (eur >= 1000) try w.print("{d}.{d:0>3}", .{ eur / 1000, eur % 1000 }) else try w.print("{d}", .{eur});
    try w.print(",{d:0>2}\"\n", .{a % 100});
}

fn seedCsv(w: *std.Io.Writer, today: u32) !void {
    var prng = std.Random.DefaultPrng.init(today);
    const r = prng.random();
    try w.writeAll("\"Buchungstag\";\"Wertstellung (Valuta)\";\"Vorgang\";\"Buchungstext\";\"Umsatz in EUR\"\n");
    const fixed = [_]struct { desc: []const u8, cents: ?i64, day: ?u32 }{
        .{ .desc = "MUSTER GMBH GEHALT {M} {Y}", .cents = 325_000, .day = 27 },
        .{ .desc = "MIETE {M} {Y} HAUSVERWALTUNG MUSTERSTADT", .cents = -95_000, .day = null },
        .{ .desc = "GRUENSTROM AG STROM GAS", .cents = null, .day = null },
        .{ .desc = "FLIMMERKISTE STREAMING", .cents = -1_799, .day = null },
        .{ .desc = "KLANGWELLE STREAMING", .cents = -999, .day = null },
        .{ .desc = "MUSTER VERSICHERUNG AG", .cents = -8_950, .day = null },
        .{ .desc = "RUNDFUNKBEITRAG", .cents = -1_836, .day = null },
        .{ .desc = "FUNKLINE MOBILFUNK", .cents = -3_999, .day = null },
    };
    const frequent = [_]struct { desc: []const u8, min: i64, max: i64, fmin: u32, fmax: u32 }{
        .{ .desc = "SUPERMARKT AM PARK {ID}//MUSTERSTADT/DE", .min = -8_500, .max = -1_500, .fmin = 3, .fmax = 4 },
        .{ .desc = "KORNFELD SUPERMARKT", .min = -4_500, .max = -1_200, .fmin = 2, .fmax = 3 },
        .{ .desc = "FRISCHE ECKE SUPERMARKT {ID}", .min = -5_500, .max = -800, .fmin = 2, .fmax = 3 },
        .{ .desc = "DROGERIE SONNENSCHEIN", .min = -2_500, .max = -500, .fmin = 1, .fmax = 2 },
        .{ .desc = "MUSTERSTADT VERKEHRSBETRIEBE", .min = -4_500, .max = -1_500, .fmin = 1, .fmax = 2 },
    };
    const occasional = [_]struct { desc: []const u8, min: i64, max: i64 }{
        .{ .desc = "PIZZERIA BELLA LUNA", .min = -3_500, .max = -1_200 },
        .{ .desc = "KAUFHAUS ZENTRUM", .min = -12_000, .max = -1_500 },
        .{ .desc = "DROGERIE AM ECK", .min = -2_000, .max = -500 },
        .{ .desc = "APOTHEKE AM MARKT", .min = -3_000, .max = -500 },
        .{ .desc = "MUSTERVERSAND ERSTATTUNG", .min = 1_990, .max = 4_990 },
    };
    var y = today / 10000;
    var m = (today / 100) % 100;
    var off: u32 = 0;
    while (off < 4) : (off += 1) {
        const max_day = daysIn(y, m);
        const base = y * 10000 + m * 100;
        for (fixed) |f| {
            const day = f.day orelse r.intRangeAtMost(u32, 1, @min(5, max_day));
            const cents = f.cents orelse r.intRangeAtMost(i64, -11_500, -9_500);
            var db: [96]u8 = undefined;
            const desc = seedFill(&db, f.desc, month_names[m], y, 0);
            if (base + @min(day, max_day) <= today) try seedRow(w, base + @min(day, max_day), desc, cents);
        }
        for (frequent) |f| {
            var k = r.intRangeAtMost(u32, f.fmin, f.fmax);
            while (k > 0) : (k -= 1) {
                const day = r.intRangeAtMost(u32, 1, max_day);
                var db: [96]u8 = undefined;
                const desc = seedFill(&db, f.desc, "", y, r.intRangeAtMost(u32, 10000, 99999));
                if (base + day <= today) try seedRow(w, base + day, desc, r.intRangeAtMost(i64, f.min, f.max));
            }
        }
        for (occasional) |o| {
            var k = r.intRangeAtMost(u32, 0, 2);
            while (k > 0) : (k -= 1) {
                const day = r.intRangeAtMost(u32, @min(5, max_day), max_day);
                if (base + day <= today) try seedRow(w, base + day, o.desc, r.intRangeAtMost(i64, o.min, o.max));
            }
        }
        if (m > 1) m -= 1 else {
            m = 12;
            y -= 1;
        }
    }
    // The Unkategorisiert tour: one merchant, four bookings, all today so they
    // are in the current period whatever day it is.
    for ([_]i64{ -2_890, -3_450, -2_190, -3_980 }) |cents| try seedRow(w, today, "KIOSK AM BAHNHOF", cents);
}

/// `{M}` → month name, `{Y}` → year, `{ID}` → id.
fn seedFill(buf: []u8, tmpl: []const u8, month: []const u8, year: u32, id: u32) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    var i: usize = 0;
    while (i < tmpl.len) {
        if (std.mem.startsWith(u8, tmpl[i..], "{M}")) {
            w.writeAll(month) catch break;
            i += 3;
        } else if (std.mem.startsWith(u8, tmpl[i..], "{Y}")) {
            w.print("{d}", .{year}) catch break;
            i += 3;
        } else if (std.mem.startsWith(u8, tmpl[i..], "{ID}")) {
            w.print("{d}", .{id}) catch break;
            i += 4;
        } else {
            w.writeByte(tmpl[i]) catch break;
            i += 1;
        }
    }
    return w.buffered();
}

export fn wimg_free(ptr: [*]const u8, len: u32) void {
    _ = len;
    _ = ptr;
    fba.reset();
}

// --- Snapshots ---

/// Take a monthly snapshot for the given year/month. Returns 0 on success, -1 on error.
export fn wimg_take_snapshot(year: u32, month: u32) i32 {
    var database = global_db orelse {
        setError("wimg_take_snapshot: database not initialized", .{});
        return -1;
    };

    database.takeSnapshot(year, month) catch |err| {
        setError("wimg_take_snapshot: failed: {s}", .{@errorName(err)});
        return -1;
    };

    return 0;
}

/// Get all snapshots as length-prefixed JSON array.
export fn wimg_get_snapshots() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_get_snapshots: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 64 * 1024; // 64 KB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_get_snapshots: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.getSnapshotsJson(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_get_snapshots: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_get_snapshots: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

// --- Export ---

/// Export all transactions as CSV. Returns length-prefixed CSV string.
export fn wimg_export_csv() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_export_csv: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 8 * 1024 * 1024; // 8 MB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_export_csv: failed to allocate buffer", .{});
        return null;
    };

    const csv_len = database.exportTransactionsCsv(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_export_csv: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_export_csv: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(csv_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Export the full database as JSON. Returns length-prefixed JSON string.
export fn wimg_export_db() ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_export_db: database not initialized", .{});
        return null;
    };

    const buf_size: usize = 8 * 1024 * 1024; // 8 MB
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_export_db: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.exportDbJson(buf.ptr + 4, buf_size) catch |err| {
        setError("wimg_export_db: query failed: {s}", .{@errorName(err)});
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_export_db: buffer too small", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

/// Run arbitrary SQL and return JSON result. Input: null-terminated SQL string.
/// Returns length-prefixed JSON: {"columns":[...],"rows":[...],"count":N,"truncated":bool}
export fn wimg_query(sql_ptr: [*]const u8, sql_len: u32) ?[*]const u8 {
    var database = global_db orelse {
        setError("wimg_query: database not initialized", .{});
        return null;
    };

    // Copy SQL to a null-terminated buffer
    const sql_buf = fba.allocator().alloc(u8, sql_len + 1) catch {
        setError("wimg_query: alloc failed", .{});
        return null;
    };
    defer fba.allocator().free(sql_buf);
    @memcpy(sql_buf[0..sql_len], sql_ptr[0..sql_len]);
    sql_buf[sql_len] = 0;

    const buf_size: usize = 2 * 1024 * 1024; // 2 MB result buffer
    const buf = fba.allocator().alloc(u8, buf_size + 4) catch {
        setError("wimg_query: failed to allocate buffer", .{});
        return null;
    };

    const json_len = database.rawQuery(@ptrCast(sql_buf.ptr), buf.ptr + 4, buf_size) catch |err| {
        // Try to get SQLite error message
        if (database.lastError()) |errmsg| {
            const msg = std.mem.span(errmsg);
            setError("wimg_query: {s}", .{msg});
        } else {
            setError("wimg_query: {s}", .{@errorName(err)});
        }
        fba.allocator().free(buf);
        return null;
    } orelse {
        setError("wimg_query: result too large for buffer", .{});
        fba.allocator().free(buf);
        return null;
    };

    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(json_len)));
    buf[0] = len_bytes[0];
    buf[1] = len_bytes[1];
    buf[2] = len_bytes[2];
    buf[3] = len_bytes[3];

    return buf.ptr;
}

// --- Crypto (E2E encryption for sync) ---

/// Derive a 32-byte encryption key from a sync key using HKDF-SHA256.
/// Returns a length-prefixed 32-byte key, or null on error.
export fn wimg_derive_key(sync_key_ptr: [*]const u8, sync_key_len: u32) ?[*]const u8 {
    if (practice.active()) {
        setError("wimg_derive_key: off in practice", .{});
        return null;
    }
    const sync_key = sync_key_ptr[0..sync_key_len];
    const key = crypto.deriveKey(sync_key);
    return makeLengthPrefixed(&key);
}

/// Encrypt plaintext using XChaCha20-Poly1305.
/// Takes plaintext + 32-byte key + 24-byte nonce.
/// Returns length-prefixed base64(nonce + ciphertext + tag), or null on error.
export fn wimg_encrypt_field(
    pt_ptr: [*]const u8,
    pt_len: u32,
    key_ptr: [*]const u8,
    nonce_ptr: [*]const u8,
) ?[*]const u8 {
    const plaintext = pt_ptr[0..pt_len];
    const key: [32]u8 = key_ptr[0..32].*;
    const nonce: [24]u8 = nonce_ptr[0..24].*;

    // Encrypted output: nonce(24) + ciphertext(pt_len) + tag(16)
    const enc_size = 24 + pt_len + 16;
    const enc_buf = fba.allocator().alloc(u8, enc_size) catch {
        setError("wimg_encrypt_field: alloc failed", .{});
        return null;
    };

    const enc_len = crypto.encryptField(plaintext, key, nonce, enc_buf) catch {
        setError("wimg_encrypt_field: encryption failed", .{});
        return null;
    };

    // Base64 encode
    const b64_len = std.base64.standard.Encoder.calcSize(enc_len);
    const b64_buf = fba.allocator().alloc(u8, b64_len) catch {
        setError("wimg_encrypt_field: b64 alloc failed", .{});
        return null;
    };
    const encoded = std.base64.standard.Encoder.encode(b64_buf, enc_buf[0..enc_len]);

    return makeLengthPrefixed(encoded);
}

/// Decrypt a base64-encoded ciphertext using XChaCha20-Poly1305.
/// Takes base64(nonce + ciphertext + tag) + 32-byte key.
/// Returns length-prefixed plaintext, or null on error.
export fn wimg_decrypt_field(
    ct_ptr: [*]const u8,
    ct_len: u32,
    key_ptr: [*]const u8,
) ?[*]const u8 {
    const b64_input = ct_ptr[0..ct_len];
    const key: [32]u8 = key_ptr[0..32].*;

    // Decode base64
    const decoded_size = std.base64.standard.Decoder.calcSizeForSlice(b64_input) catch {
        setError("wimg_decrypt_field: invalid base64", .{});
        return null;
    };
    const decoded_buf = fba.allocator().alloc(u8, decoded_size) catch {
        setError("wimg_decrypt_field: alloc failed", .{});
        return null;
    };
    std.base64.standard.Decoder.decode(decoded_buf, b64_input) catch {
        setError("wimg_decrypt_field: base64 decode failed", .{});
        return null;
    };

    // Decrypt: input is nonce(24) + ciphertext + tag(16), so plaintext = decoded_size - 40
    const pt_len_max = if (decoded_size > 40) decoded_size - 40 else 0;
    const pt_buf = fba.allocator().alloc(u8, pt_len_max) catch {
        setError("wimg_decrypt_field: pt alloc failed", .{});
        return null;
    };

    const pt_len = crypto.decryptField(decoded_buf[0..decoded_size], key, pt_buf) catch {
        setError("wimg_decrypt_field: decryption failed", .{});
        return null;
    };

    return makeLengthPrefixed(pt_buf[0..pt_len]);
}

// --- FinTS (native-only) ---

// Global FinTS session state — only exists on native targets
var fints_session: fints_mod.FintsSession = fints_mod.FintsSession.init("", "", "", "");

comptime {
    @export(&wimg_fints_connect, .{ .name = "wimg_fints_connect" });
    @export(&wimg_fints_send_tan, .{ .name = "wimg_fints_send_tan" });
    @export(&wimg_fints_fetch, .{ .name = "wimg_fints_fetch" });
    @export(&wimg_fints_get_banks, .{ .name = "wimg_fints_get_banks" });
    @export(&wimg_fints_get_tan_media, .{ .name = "wimg_fints_get_tan_media" });
    @export(&wimg_fints_set_tan_medium, .{ .name = "wimg_fints_set_tan_medium" });
    @export(&wimg_set_http_callback, .{ .name = "wimg_set_http_callback" });
    @export(&wimg_set_lock_callbacks, .{ .name = "wimg_set_lock_callbacks" });
    @export(&wimg_fints_report, .{ .name = "wimg_fints_report" });
}

/// The bank error report as {"to","subject","body"} for a mailto the user sends
/// themselves. Input: "app\nstep\nblz\nerror" (blz of the bank that failed, may
/// be empty; the error may span the rest). Uses the current session (bank, offered methods); scrubbed in
/// fints_report.zig: no PIN, login name, IBAN or account number.
fn wimg_fints_report(data: [*]const u8, len: u32) callconv(.c) ?[*]const u8 {
    const input = data[0..len];
    var it = std.mem.splitScalar(u8, input, '\n');
    const app = it.next() orelse "";
    const step = it.next() orelse "";
    const blz = it.next() orelse "";
    const err = it.rest();
    const S = struct {
        var body_buf: [8192]u8 = undefined;
        var json_buf: [65536]u8 = undefined; // escapes can grow a byte to 6
    };
    var bw = std.Io.Writer.fixed(&S.body_buf);
    fints_report_mod.body(&bw, &fints_session, app, step, blz, err[0..@min(err.len, 2000)]) catch {};
    const name = if (banks_mod.findByBlz(if (blz.len == 8) blz else fints_session.blz[0..])) |b| b.nameSlice() else "Bank";
    var w = std.Io.Writer.fixed(&S.json_buf);
    w.writeAll("{\"to\":\"" ++ fints_report_mod.address ++ "\",\"subject\":\"wimg-Bericht: ") catch return null;
    writeJsonEscaped(&w, name) catch return null;
    w.writeAll("\",\"body\":\"") catch return null;
    writeJsonEscaped(&w, bw.buffered()) catch return null;
    w.writeAll("\"}") catch return null;
    return makeLengthPrefixed(w.buffered());
}

/// The apps' lock, handed back by bank calls while they wait on the network or
/// on app approval (fints_http.zig). Unset: bank calls keep the lock throughout.
fn wimg_set_lock_callbacks(release: ?fints_http_mod.ReleaseFn, reacquire: ?fints_http_mod.ReacquireFn) callconv(.c) void {
    fints_http_mod.setLockCallbacks(release, reacquire);
}

fn wimg_set_http_callback(cb: fints_http_mod.HttpCallback) callconv(.c) void {
    fints_http_mod.setCallback(cb);
}

/// Send HKEND to close the current dialog. Best-effort, ignores errors.
fn sendDialogEnd(session: *fints_mod.FintsSession, sec_func: []const u8, msg_buf: *[8192]u8, resp_buf: []u8) void {
    const end_len = fints_mod.buildDialogEndWithSecFunc(session, sec_func, msg_buf) orelse return;
    _ = fints_http_mod.sendFintsMessage(
        std.heap.page_allocator,
        session.urlSlice(),
        msg_buf[0..end_len],
        resp_buf,
    ) catch {};
}

fn classifyHhduc(payload: []const u8) []const u8 {
    if (payload.len >= 4) {
        const type_len: usize = (@as(usize, payload[0]) << 8) | @as(usize, payload[1]);
        if (type_len > 0 and 2 + type_len + 2 <= payload.len) {
            const mime = payload[2 .. 2 + type_len];
            if (std.mem.startsWith(u8, mime, "image/")) {
                return "matrix-container-image";
            }
        }
    }
    if (payload.len >= 4 and payload[0] == 0x89 and payload[1] == 'P' and payload[2] == 'N' and payload[3] == 'G') {
        return "png-binary";
    }
    if (payload.len >= 2 and payload[0] == 0xFF and payload[1] == 0xD8) {
        return "jpeg-binary";
    }
    if (std.mem.startsWith(u8, payload, "GIF87a") or std.mem.startsWith(u8, payload, "GIF89a")) {
        return "gif-binary";
    }
    if (std.mem.startsWith(u8, payload, "data:image/")) {
        return "image-data-uri";
    }
    if (std.mem.startsWith(u8, payload, "iVBO")) {
        return "png-base64-ascii";
    }
    if (std.mem.startsWith(u8, payload, "CHLGUC")) {
        return "hhd-uc-chlguc";
    }
    if (payload.len > 0 and payload[0] >= 32 and payload[0] <= 126) {
        return "ascii-text";
    }
    return "binary-unknown";
}

fn looksLikeImageBytes(data: []const u8) bool {
    if (data.len >= 4 and data[0] == 0x89 and data[1] == 'P' and data[2] == 'N' and data[3] == 'G') return true;
    if (data.len >= 2 and data[0] == 0xFF and data[1] == 0xD8) return true;
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) return true;
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return true;
    if (std.mem.startsWith(u8, data, "BM")) return true; // BMP
    return false;
}

fn maybeDecodeBase64Image(source: []const u8, decoded_buf: []u8) ?[]const u8 {
    if (source.len < 16) return null;
    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(source) catch return null;
    if (decoded_len == 0 or decoded_len > decoded_buf.len) return null;
    decoder.decode(decoded_buf[0..decoded_len], source) catch return null;
    const decoded = decoded_buf[0..decoded_len];
    if (looksLikeImageBytes(decoded)) return decoded;
    return null;
}

fn pngHasIend(data: []const u8) bool {
    if (data.len < 12) return false;
    // IEND chunk marker appears as 49 45 4E 44
    return std.mem.indexOf(u8, data, "IEND") != null;
}

fn extractMatrixImagePayload(raw: []const u8) ?[]const u8 {
    if (raw.len < 6) return null;
    const type_len: usize = (@as(usize, raw[0]) << 8) | @as(usize, raw[1]);
    if (type_len == 0 or 2 + type_len + 2 > raw.len) return null;
    const mime_start: usize = 2;
    const mime_end: usize = mime_start + type_len;
    const mime = raw[mime_start..mime_end];
    if (!std.mem.startsWith(u8, mime, "image/")) return null;

    const content_len_start: usize = mime_end;
    const content_len_be: usize = (@as(usize, raw[content_len_start]) << 8) | @as(usize, raw[content_len_start + 1]);
    const content_len_le: usize = (@as(usize, raw[content_len_start + 1]) << 8) | @as(usize, raw[content_len_start]);
    const content_start: usize = content_len_start + 2;
    const remaining = raw.len - content_start;

    const content_len: usize = blk: {
        if (content_len_be > 0 and content_len_be <= remaining) break :blk content_len_be;
        if (content_len_le > 0 and content_len_le <= remaining) break :blk content_len_le;
        // Some banks provide malformed/variant length fields; fall back to full remainder.
        break :blk remaining;
    };
    if (content_len == 0) return null;

    return raw[content_start .. content_start + content_len];
}

fn normalizePhotoTanPayload(raw: []const u8, decoded_buf: []u8) []const u8 {
    if (extractMatrixImagePayload(raw)) |img_payload| {
        if (maybeDecodeBase64Image(img_payload, decoded_buf)) |decoded| {
            return decoded;
        }
        if (looksLikeImageBytes(img_payload)) {
            return img_payload;
        }
        return img_payload;
    }

    var source = raw;
    if (std.mem.startsWith(u8, source, "data:image/")) {
        if (std.mem.indexOf(u8, source, ",")) |comma| {
            source = source[comma + 1 ..];
        }
    }

    if (maybeDecodeBase64Image(source, decoded_buf)) |decoded| {
        return decoded;
    }
    return raw;
}

fn isNoChallenge(challenge: []const u8) bool {
    if (challenge.len == 0) return true;
    var start: usize = 0;
    while (start < challenge.len and (challenge[start] == ' ' or challenge[start] == '\t' or challenge[start] == '\r' or challenge[start] == '\n')) : (start += 1) {}
    if (start >= challenge.len) return true;
    return std.ascii.startsWithIgnoreCase(challenge[start..], "nochallenge");
}

/// Update selected TAN security function from sync response (python-fints style).
/// Prefers the 3920 parameters; falls back to scanning the 3920 text.
fn selectTanSecFuncFromSync(sync_resp: *const fints_mod.ParsedResponse, session: *fints_mod.FintsSession) void {
    defer fints_mod.applySelectedTanMethod(session);
    // ING lists two-step methods in 3920 but only accepts one-step (999, read
    // only); a two-step login gets 9800/9010. python-fints special-cases it too.
    if (std.mem.eql(u8, &session.blz, fints_mod.ing_blz)) {
        @memcpy(session.tan_sec_func[0..3], "999");
        session.tan_sec_func_len = 3;
        return;
    }
    if (fints_mod.selectTanMethodFromCodes(sync_resp, session)) |sf| {
        @memcpy(session.tan_sec_func[0..3], &sf);
        session.tan_sec_func_len = 3;
        return;
    }

    var selected_buf: [3]u8 = undefined;
    var has_selected = false;
    for (sync_resp.codes[0..sync_resp.code_count]) |*c| {
        if (!std.mem.eql(u8, c.codeSlice(), "3920")) continue;
        const txt = c.textSlice();
        var i: usize = 0;
        while (i + 2 < txt.len) : (i += 1) {
            const a = txt[i];
            const b = txt[i + 1];
            const d = txt[i + 2];
            if (a < '0' or a > '9' or b < '0' or b > '9' or d < '0' or d > '9') continue;

            const token = txt[i .. i + 3];
            // Keep one-step only as fallback; prefer first advertised two-step mechanism.
            if (std.mem.eql(u8, token, "999")) continue;
            @memcpy(selected_buf[0..3], token);
            has_selected = true;
            break;
        }
        // Some banks (e.g. Comdirect) return only procedure labels ("photoTAN")
        // instead of numeric IDs in 3920 text. Map known labels to sec_func IDs.
        if (!has_selected) {
            if (categories.containsIgnoreCase(txt, "phototan") or categories.containsIgnoreCase(txt, "photo tan")) {
                @memcpy(selected_buf[0..3], "902");
                has_selected = true;
            } else if (categories.containsIgnoreCase(txt, "mobiletan") or categories.containsIgnoreCase(txt, "sms")) {
                @memcpy(selected_buf[0..3], "901");
                has_selected = true;
            }
        }
        if (has_selected) break;
    }

    if (has_selected) {
        @memcpy(session.tan_sec_func[0..3], selected_buf[0..3]);
        session.tan_sec_func_len = 3;
    }
}

fn extractTouchdownToken(resp: *const fints_mod.ParsedResponse, out_buf: []u8) []const u8 {
    for (resp.codes[0..resp.code_count]) |*c| {
        if (!std.mem.eql(u8, c.codeSlice(), "3040")) continue;
        // The structured parameter is the token itself, already escaped for the
        // wire: taken as it is (a token like "2026-11-16-12.30?:45" has colons).
        const param = std.mem.trim(u8, c.parameterSlice(), " \t\r\n");
        if (param.len > 0 and param.len <= out_buf.len) {
            @memcpy(out_buf[0..param.len], param);
            return out_buf[0..param.len];
        }
        // Only a text: the token is its tail after ":" or "=".
        const token = normalizeTouchdownToken(c.textSlice(), out_buf);
        if (token.len > 0) return token;
    }
    return "";
}

fn normalizeTouchdownToken(raw: []const u8, out_buf: []u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";

    var token = trimmed;

    // If localized text embeds the token, keep the tail after ":" or "=".
    if (std.mem.lastIndexOfScalar(u8, token, ':')) |idx| {
        if (idx + 1 < token.len) token = token[idx + 1 ..];
    } else if (std.mem.lastIndexOfScalar(u8, token, '=')) |idx| {
        if (idx + 1 < token.len) token = token[idx + 1 ..];
    }

    token = std.mem.trim(u8, token, " \t\r\n'\"");
    if (token.len == 0 or token.len > out_buf.len) return "";

    // Reject obvious non-token values.
    if (std.mem.indexOfScalar(u8, token, ' ') != null) return "";

    @memcpy(out_buf[0..token.len], token);
    return out_buf[0..token.len];
}

/// Connect to a bank via FinTS. Input JSON: {"blz":"...","user":"...","pin":"..."}
/// Returns length-prefixed JSON: {"status":"ok"} or {"status":"tan_required","challenge":"..."}
fn wimg_fints_connect(data: [*]const u8, len: u32) callconv(.c) ?[*]const u8 {
    if (practice.active()) {
        setError("wimg_fints_connect: off in practice", .{});
        return null;
    }
    if (!fintsEnter("wimg_fints_connect")) return null;
    defer fintsLeave();
    defer wipeJsonRing(); // an escaped PIN/TAN was unescaped there
    fints_tan_answer_len = 0; // a new session: nothing kept from an old TAN answer
    const json = data[0..len];

    // Own copies: the values are used again after network requests (retry).
    var blz_buf: [64]u8 = undefined;
    var user_buf: [256]u8 = undefined;
    var pin_buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &pin_buf); // the PIN
    var product_buf: [64]u8 = undefined;
    var kept_buf: [256]u8 = undefined;
    const blz = keepField(&blz_buf, jsonExtractString(json, "\"blz\"") orelse "") orelse "";
    if (blz.len == 0) {
        setError("wimg_fints_connect: missing blz field", .{});
        return null;
    }
    const user = keepField(&user_buf, jsonExtractString(json, "\"user\"") orelse {
        setError("wimg_fints_connect: missing user field", .{});
        return null;
    }) orelse {
        setError("wimg_fints_connect: user field too long", .{});
        return null;
    };
    const pin = keepField(&pin_buf, jsonExtractString(json, "\"pin\"") orelse {
        setError("wimg_fints_connect: missing pin field", .{});
        return null;
    }) orelse {
        setError("wimg_fints_connect: pin field too long", .{});
        return null;
    };
    const product = keepField(&product_buf, jsonExtractString(json, "\"product\"") orelse "F7C4049477F6136957A46EC28") orelse "F7C4049477F6136957A46EC28";

    // Look up bank
    const bank = banks_mod.findByBlz(blz) orelse {
        setError("wimg_fints_connect: unknown BLZ {s}", .{blz});
        return null;
    };

    // Initialize session (bank_family auto-detected from URL in FintsSession.init)
    fints_session = fints_mod.FintsSession.init(blz, bank.urlSlice(), user, pin);
    const prod_len = @min(product.len, 25);
    @memcpy(fints_session.product_id[0..prod_len], product[0..prod_len]);
    fints_session.product_id_len = @intCast(prod_len);

    dbg.print("[FinTS Zig] bank_family={s} for BLZ {s}\n", .{
        @tagName(fints_session.bank_family),
        blz,
    });

    // Step 1: First dialog (sec_func=999): BPD, UPD, TAN methods. With the system
    // id the app kept from an earlier sync it asks for no new one (no HKSYN); if
    // the bank refuses that id, once more with a fresh sync.
    var msg_buf: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &msg_buf); // signed requests carry the PIN
    var resp_buf: [65536]u8 = undefined;
    const kept_id = keepField(&kept_buf, jsonExtractString(json, "\"system_id\"") orelse "") orelse "";
    var use_kept = kept_id.len > 1 and kept_id.len <= fints_session.system_id.len;
    var sync_resp = fints_mod.ParsedResponse.init();
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        if (attempt > 0) {
            fints_session = fints_mod.FintsSession.init(blz, bank.urlSlice(), user, pin);
            @memcpy(fints_session.product_id[0..prod_len], product[0..prod_len]);
            fints_session.product_id_len = @intCast(prod_len);
        }
        if (use_kept) {
            @memcpy(fints_session.system_id[0..kept_id.len], kept_id);
            fints_session.system_id_len = @intCast(kept_id.len);
        }
        const sync_len = (if (use_kept) fints_mod.buildBpdInit(&fints_session, &msg_buf) else fints_mod.buildSyncInit(&fints_session, &msg_buf)) orelse {
            setError("wimg_fints_connect: failed to build sync init", .{});
            return null;
        };

        const sync_resp_len = fints_http_mod.sendFintsMessage(
            std.heap.page_allocator,
            fints_session.urlSlice(),
            msg_buf[0..sync_len],
            &resp_buf,
        ) catch {
            setError("wimg_fints_connect: sync HTTP request failed", .{});
            return null;
        };

        sync_resp = fints_mod.ParsedResponse.init();
        fints_mod.parseResponse(&fints_session, resp_buf[0..sync_resp_len], &sync_resp);
        selectTanSecFuncFromSync(&sync_resp, &fints_session);
        fints_session.msg_num += 1;

        dbg.print("[FinTS Zig] sync ({s}) resp_len={d}, codes={d}, has_tan={}\n", .{
            if (use_kept) "kept system id" else "new system id",
            sync_resp_len,
            sync_resp.code_count,
            fints_session.has_pending_tan,
        });
        dbg.print("[FinTS Zig] dialog_id='{s}' (len={d})\n", .{
            fints_session.dialogIdSlice(),
            fints_session.dialog_id_len,
        });
        dbg.print("[FinTS Zig] system_id='{s}' (len={d})\n", .{
            fints_session.systemIdSlice(),
            fints_session.system_id_len,
        });
        for (sync_resp.codes[0..sync_resp.code_count]) |*c| {
            dbg.print("[FinTS Zig] sync code: {s} '{s}'\n", .{ c.codeSlice(), c.textSlice() });
        }

        // Close the first dialog with its security function (999), whatever TAN method comes later.
        _ = sendDialogEnd(&fints_session, "999", &msg_buf, &resp_buf);

        if (sync_resp.hasError() and use_kept and attempt == 0 and !isLoginRejected(&sync_resp)) {
            use_kept = false;
            continue;
        }
        break;
    }

    // Check sync result
    if (sync_resp.hasError()) {
        fints_session.clearPin();
        var err_buf: [4096]u8 = undefined;
        return makeLengthPrefixed(stepFailureJson("Sync failed", "Synchronisierung", &sync_resp, &err_buf));
    }

    // Return status with tan_medium_required flag so UI knows if picker is needed
    // The system id goes back to the app, to be kept for the next sign-in.
    var ok_buf: [256]u8 = undefined;
    var sid_esc: [96]u8 = undefined;
    const sid_len = db_mod.jsonEscapeString(&sid_esc, fints_session.systemIdSlice()) orelse 0;
    const debug_json = std.fmt.bufPrint(&ok_buf, "{{\"status\":\"ok\",\"tan_medium_required\":{},\"system_id\":\"{s}\"}}", .{
        fints_session.tan_medium_required,
        sid_esc[0..sid_len],
    }) catch "{\"status\":\"ok\"}";

    // Reset dialog state for fetch (keeps system_id, PIN, product_id)
    fints_session.resetDialog();
    fints_session.has_pending_tan = false; // nochallenge from sync is irrelevant

    return makeLengthPrefixed(debug_json);
}

/// Submit a TAN. Input JSON: {"tan":"123456"}
/// Returns length-prefixed JSON: {"status":"ok"} or {"status":"error","message":"..."}
fn wimg_fints_send_tan(data: [*]const u8, len: u32) callconv(.c) ?[*]const u8 {
    if (practice.active()) {
        setError("wimg_fints_send_tan: off in practice", .{});
        return null;
    }
    if (!fintsEnter("wimg_fints_send_tan")) return null;
    defer fintsLeave();
    defer wipeJsonRing(); // an escaped PIN/TAN was unescaped there
    const json = data[0..len];
    var tan_buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &tan_buf); // the TAN
    const tan = keepField(&tan_buf, jsonExtractString(json, "\"tan\"") orelse {
        setError("wimg_fints_send_tan: missing tan field", .{});
        return null;
    }) orelse {
        setError("wimg_fints_send_tan: tan field too long", .{});
        return null;
    };
    if (fints_session.challenge_ref_len == 0) {
        return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"Missing TAN task reference (challenge_ref)\"}");
    }
    if (fints_session.pin_len == 0) {
        return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"PIN missing in session, please reconnect\"}");
    }

    var msg_buf: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &msg_buf); // signed requests carry the PIN
    // Static and large: the answer may be the whole statement (kept for the fetch).
    const resp_buf = &fints_fetch_resp_store;
    fints_tan_answer_len = 0;
    var tan_payload = tan;
    const decoupled_start = fints_session.decoupled;
    const max_polls: u8 = if (fints_session.decoupled_max_poll_number > 0) fints_session.decoupled_max_poll_number else 10;
    const first_wait: u8 = if (fints_session.wait_before_first_poll > 0) fints_session.wait_before_first_poll else 4;
    const next_wait: u8 = if (fints_session.wait_before_next_poll > 0) fints_session.wait_before_next_poll else 2;
    var poll_count: u8 = 0;
    var waited_secs: u16 = 0;
    // One call blocks the caller's thread: stop polling after a minute and let the
    // user tap "Status prüfen" again (banks allow up to 180 polls).
    const max_wait_per_call: u16 = 60;

    while (true) {
        const msg_len = fints_mod.buildTanResponse(&fints_session, tan_payload, &msg_buf) orelse {
            setError("wimg_fints_send_tan: failed to build TAN response", .{});
            return null;
        };
        dbg.print("[FinTS Zig] send tan: task_reference='{s}' (len={d})\n", .{
            fints_session.challenge_ref[0..fints_session.challenge_ref_len],
            fints_session.challenge_ref_len,
        });
        // Never the request itself: it carries the PIN and the TAN.
        dbg.print("[FinTS Zig] send tan msg_len={d}\n", .{msg_len});

        const resp_len = fints_http_mod.sendFintsMessage(
            std.heap.page_allocator,
            fints_session.urlSlice(),
            msg_buf[0..msg_len],
            resp_buf,
        ) catch {
            setError("wimg_fints_send_tan: HTTP request failed", .{});
            return null;
        };

        var resp = fints_mod.ParsedResponse.init();
        fints_mod.parseResponse(&fints_session, resp_buf[0..resp_len], &resp);
        fints_session.msg_num += 1;

        dbg.print("[FinTS Zig] fetch hkkaz: resp_len={d}, codes={d}, mt940_len={d}, has_tan={}\n", .{
            resp_len,
            resp.code_count,
            resp.mt940_len,
            fints_session.has_pending_tan,
        });
        for (resp.codes[0..resp.code_count]) |*c| {
            dbg.print("[FinTS Zig] fetch hkkaz code: {s} '{s}'\n", .{ c.codeSlice(), c.textSlice() });
        }
        if (resp.mt940_len == 0) {
            const p_len = @min(resp_len, 260);
            dbg.print("[FinTS Zig] fetch hkkaz resp[0..{d}]='{s}'\n", .{ p_len, resp_buf[0..p_len] });
        } else {
            const p_len = @min(@as(usize, resp.mt940_len), 120);
            dbg.print("[FinTS Zig] fetch hkkaz mt940[0..{d}]='{s}'\n", .{ p_len, resp.mt940_data[0..p_len] });
        }

        dbg.print("[FinTS Zig] send tan: resp_len={d}, codes={d}, has_tan={}, challenge_len={d}, hhduc_len={d}\n", .{
            resp_len,
            resp.code_count,
            fints_session.has_pending_tan,
            fints_session.challenge_len,
            fints_session.challenge_hhduc_len,
        });
        for (resp.codes[0..resp.code_count]) |*c| {
            dbg.print("[FinTS Zig] send tan code: {s} '{s}'\n", .{ c.codeSlice(), c.textSlice() });
        }
        const p_len = @min(resp_len, 300);
        dbg.print("[FinTS Zig] send tan resp[0..{d}]='{s}'\n", .{ p_len, resp_buf[0..p_len] });

        if (resp.hasError()) {
            var result_buf: [1024]u8 = undefined;
            if (resp.code_count > 0) {
                const c = resp.codes[resp.code_count - 1];
                // Escaped: bank texts are ISO-8859-1 and may hold quotes (invalid JSON before).
                var tw = std.Io.Writer.fixed(&result_buf);
                tw.print("{{\"status\":\"error\",\"message\":\"{s} ", .{c.codeSlice()}) catch return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"TAN rejected\"}");
                writeJsonEscaped(&tw, c.textSlice()) catch return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"TAN rejected\"}");
                tw.writeAll("\"}") catch return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"TAN rejected\"}");
                return makeLengthPrefixed(tw.buffered());
            }
            return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"TAN rejected\"}");
        }

        // The TAN answer already carries the statement: the TAN step is done,
        // and the answer is kept for the next fetch (asking again would only
        // bring another TAN question at banks that want one per request).
        const has_statement = resp.mt940_len > 0 or resp.camt_len > 0;
        if (has_statement) {
            fints_session.has_pending_tan = false;
            fints_session.challenge_len = 0;
            fints_session.challenge_hhduc_len = 0;
            fints_tan_answer_len = resp_len;
        }

        // Decoupled status: 3956 = not approved yet (the HITAN of a status reply
        // usually has no challenge text, so the code decides, not the text).
        const approval_pending = decoupled_start and resp.hasCode("3956");

        // Some flows return another TAN/challenge step.
        if ((fints_session.has_pending_tan or approval_pending) and !has_statement) {
            var result_buf: [16384]u8 = undefined;
            const challenge = fints_session.challenge[0..fints_session.challenge_len];

            // Bank can return HITAN with "nochallenge" (or empty challenge) to signal
            // that no SCA step is required. Do not surface TAN UI in that case.
            if (!approval_pending and isNoChallenge(challenge)) {
                fints_session.has_pending_tan = false;
                fints_session.challenge_len = 0;
                fints_session.challenge_hhduc_len = 0;
                // Approved in the app: the authenticated dialog stays open for HKKAZ.
                if (decoupled_start) fints_session.has_active_dialog = true;
                return makeLengthPrefixed("{\"status\":\"ok\"}");
            }

            // Decoupled process: poll status using HKTAN process S until completion or timeout.
            if (approval_pending or (decoupled_start and fints_session.decoupled)) {
                fints_session.decoupled = true; // keep polling with process S
                if (!fints_session.automated_polling_allowed) {
                    const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"decoupled\":{}}}", .{
                        jsonEscChallenge(challenge),
                        true,
                    }) catch return makeLengthPrefixed("{\"status\":\"tan_required\",\"decoupled\":true}");
                    return makeLengthPrefixed(result_json);
                }
                if (poll_count >= max_polls or waited_secs >= max_wait_per_call) {
                    const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"decoupled\":{}}}", .{
                        jsonEscChallenge(challenge),
                        true,
                    }) catch return makeLengthPrefixed("{\"status\":\"tan_required\",\"decoupled\":true}");
                    return makeLengthPrefixed(result_json);
                }

                const wait_secs: u8 = if (poll_count == 0) first_wait else next_wait;
                poll_count += 1;
                waited_secs += wait_secs;
                if (wait_secs > 0) {
                    // Waiting for approval in the banking app: other pages may read meanwhile.
                    var ts: std.c.timespec = .{ .sec = @intCast(wait_secs), .nsec = 0 };
                    const token = fints_http_mod.releaseLock();
                    _ = std.c.nanosleep(&ts, null);
                    fints_http_mod.reacquireLock(token);
                }
                tan_payload = "";
                continue;
            }

            if (fints_session.challenge_hhduc_len > 0) {
                const hhduc = fints_session.challenge_hhduc[0..fints_session.challenge_hhduc_len];
                var decoded_hhduc_buf: [8192]u8 = undefined;
                const normalized_hhduc = normalizePhotoTanPayload(hhduc, &decoded_hhduc_buf);
                const b64_encoder = std.base64.standard.Encoder;
                var b64_buf: [12288]u8 = undefined;
                const b64_data = b64_encoder.encode(&b64_buf, normalized_hhduc);
                const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"phototan\":\"{s}\",\"decoupled\":{}}}", .{
                    jsonEscChallenge(challenge),
                    b64_data,
                    fints_session.decoupled,
                }) catch return makeLengthPrefixed("{\"status\":\"tan_required\"}");
                return makeLengthPrefixed(result_json);
            }
            const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"decoupled\":{}}}", .{
                jsonEscChallenge(challenge),
                fints_session.decoupled,
            }) catch return makeLengthPrefixed("{\"status\":\"tan_required\"}");
            return makeLengthPrefixed(result_json);
        }

        fints_session.has_pending_tan = false;
        fints_session.has_active_dialog = true; // dialog ready for HKKAZ
        return makeLengthPrefixed("{\"status\":\"ok\"}");
    }
}

/// Pending transactions collected over all pages of one fetch (file-level, too
/// big for the FinTS thread's stack next to the booked buffer).
var fints_pending_store: [300]Transaction = undefined;
/// Booked transactions of one statement page (~800 KB): static, the FinTS
/// thread's 2 MB stack had no room left for it (iOS crashed with SIGBUS).
var fints_txn_store: [2000]Transaction = undefined;

/// Fetch bank statements. Input JSON: {"from":"2026-01-01","to":"2026-03-01"}
/// Opens a new authenticated dialog, sends HKKAZ, parses MT940, inserts transactions.
/// Returns length-prefixed JSON: {"imported":N,"duplicates":N} or {"status":"tan_required",...}
var fints_fetch_resp_store: [4 * 1024 * 1024]u8 = undefined;
/// A TAN answer that already carried the statement (banks that want a TAN per
/// statement request answer the TAN with it). Kept in `fints_fetch_resp_store`
/// for the next `wimg_fints_fetch`, which reads it instead of asking again (and
/// getting another TAN question). 0 = none.
var fints_tan_answer_len: usize = 0;

/// "YYYYMMDD" minus n days, written into out. Null if `date` isn't a date.
fn daysBefore(date: []const u8, n: i64, out: *[8]u8) ?[]const u8 {
    if (date.len != 8) return null;
    const y0 = std.fmt.parseInt(i64, date[0..4], 10) catch return null;
    const m0 = std.fmt.parseInt(i64, date[4..6], 10) catch return null;
    const d0 = std.fmt.parseInt(i64, date[6..8], 10) catch return null;
    // days from civil (H. Hinnant), then back
    const y = if (m0 <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m0 + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d0 - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const z = era * 146097 + doe - n;
    const era2 = @divFloor(z, 146097);
    const doe2 = z - era2 * 146097;
    const yoe2 = @divFloor(doe2 - @divFloor(doe2, 1460) + @divFloor(doe2, 36524) - @divFloor(doe2, 146096), 365);
    const doy2 = doe2 - (365 * yoe2 + @divFloor(yoe2, 4) - @divFloor(yoe2, 100));
    const mp2 = @divFloor(5 * doy2 + 2, 153);
    const d2 = doy2 - @divFloor(153 * mp2 + 2, 5) + 1;
    const m2 = if (mp2 < 10) mp2 + 3 else mp2 - 9;
    const y2 = yoe2 + era2 * 400 + (if (m2 <= 2) @as(i64, 1) else 0);
    const w = std.fmt.bufPrint(out, "{d:0>4}{d:0>2}{d:0>2}", .{ @as(u64, @intCast(y2)), @as(u64, @intCast(m2)), @as(u64, @intCast(d2)) }) catch return null;
    return w;
}

const SeenCode = struct { step: []const u8, code: fints_mod.ResponseCode };

/// General notes that never explain a missing statement: "contains warnings",
/// "UPD outdated", TAN methods, "no TAN needed", "more data follows", app approval.
fn isGeneralNote(code: []const u8) bool {
    const general = [_][]const u8{ "3060", "3050", "3920", "3076", "3040", "3955", "3956" };
    for (general) |g| if (std.mem.eql(u8, code, g)) return true;
    return false;
}

/// The one code that says why a fetch got no statement: a real error (9xxx)
/// first, then a specific note (3xxx), then any other non-success code.
fn explainingCode(seen: []const SeenCode) ?*const SeenCode {
    for (seen) |*c| if (c.code.isError()) return c;
    for (seen) |*c| if (!c.code.isSuccess() and !isGeneralNote(c.code.codeSlice())) return c;
    for (seen) |*c| if (!c.code.isSuccess()) return c;
    return null;
}

/// {"status":"error","message":"No statement payload from bank (HKKAZ 3010: …)","codes":"HKKAZ 0020 …; HKCAZ 3060 …"}
fn noStatementJson(seen: []const SeenCode, buf: []u8) []const u8 {
    return bankErrorJson("No statement payload from bank", seen, buf);
}

/// An error answer naming the code that explains it, plus every code (for the log).
fn bankErrorJson(comptime what: []const u8, seen: []const SeenCode, buf: []u8) []const u8 {
    return bankErrorJsonReq(what, seen, "", buf);
}

/// The request's statement and TAN segments for the log: no PIN (that is only in
/// HNSHA), digit runs of 9+ masked down to their last 3 (account number, IBAN;
/// dates and the public BLZ stay readable).
fn requestPreview(msg: []const u8, out: []u8) []const u8 {
    var w = std.Io.Writer.fixed(out);
    for ([_][]const u8{ "HKKAZ:", "HKCAZ:", "HKTAN:" }) |tag| {
        const start = std.mem.indexOf(u8, msg, tag) orelse continue;
        const end = std.mem.indexOfScalarPos(u8, msg, start, '\'') orelse msg.len;
        const seg = msg[start..end];
        var i: usize = 0;
        while (i < seg.len) {
            if (std.ascii.isDigit(seg[i])) {
                var j = i;
                while (j < seg.len and std.ascii.isDigit(seg[j])) j += 1;
                const run = seg[i..j];
                if (run.len >= 9) {
                    for (0..run.len - 3) |_| w.writeByte('*') catch return w.buffered();
                    w.writeAll(run[run.len - 3 ..]) catch return w.buffered();
                } else w.writeAll(run) catch return w.buffered();
                i = j;
            } else {
                w.writeByte(seg[i]) catch return w.buffered();
                i += 1;
            }
        }
        w.writeAll("' ") catch return w.buffered();
    }
    return w.buffered();
}

fn bankErrorJsonReq(comptime what: []const u8, seen: []const SeenCode, request: []const u8, buf: []u8) []const u8 {
    const fallback = "{\"status\":\"error\",\"message\":\"" ++ what ++ "\"}";
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("{\"status\":\"error\",\"message\":\"" ++ what) catch return fallback;
    if (explainingCode(seen)) |c| {
        w.print(" ({s} {s}: ", .{ c.step, c.code.codeSlice() }) catch return fallback;
        writeJsonEscaped(&w, c.code.textSlice()) catch return fallback;
        w.writeAll(")") catch return fallback;
    }
    w.writeAll("\",\"codes\":\"") catch return fallback;
    for (seen, 0..) |*c, i| {
        if (i > 0) w.writeAll("; ") catch break;
        w.print("{s} {s} ", .{ c.step, c.code.codeSlice() }) catch break;
        writeJsonEscaped(&w, c.code.textSlice()) catch break;
    }
    if (request.len > 0) {
        w.writeAll(" || request: ") catch return fallback;
        writeJsonEscaped(&w, request) catch return fallback;
    }
    w.writeAll("\"}") catch return fallback;
    return w.buffered();
}

/// Which statement format a fetch asks for. CAMT first wherever the bank offers
/// it (the German banks' rulebook ends MT940; Commerzbank moved in 2026), sent with
/// the short IBAN:BIC account and twins skipped, because MT940 history may be there
/// already. `{"format":"mt940"}` asks for MT940 (an app's fallback when CAMT fails
/// at a bank). A bank with only CAMT (Atruvia) keeps its plain HKCAZ request;
/// unknown BPD stays MT940.
const FetchFormat = struct { camt: bool, short: bool };

fn chooseFetchFormat(supports_mt940: bool, supports_camt: bool, format: []const u8) FetchFormat {
    if (supports_camt and !supports_mt940) return .{ .camt = true, .short = false };
    if (supports_camt and !std.mem.eql(u8, format, "mt940")) return .{ .camt = true, .short = true };
    return .{ .camt = false, .short = false };
}

test "fetch format: CAMT first, MT940 on request, CAMT-only and unknown banks as before" {
    try std.testing.expectEqual(FetchFormat{ .camt = true, .short = true }, chooseFetchFormat(true, true, ""));
    try std.testing.expectEqual(FetchFormat{ .camt = true, .short = true }, chooseFetchFormat(true, true, "camt"));
    try std.testing.expectEqual(FetchFormat{ .camt = false, .short = false }, chooseFetchFormat(true, true, "mt940"));
    try std.testing.expectEqual(FetchFormat{ .camt = true, .short = false }, chooseFetchFormat(false, true, "mt940"));
    try std.testing.expectEqual(FetchFormat{ .camt = false, .short = false }, chooseFetchFormat(true, false, "camt"));
    try std.testing.expectEqual(FetchFormat{ .camt = false, .short = false }, chooseFetchFormat(false, false, ""));
}

/// Bank texts are often ISO-8859-1: db's escaper keeps UTF-8 and writes lone high bytes as \u00XX.
/// The bank refused the login itself (wrong or blocked PIN, blocked access), as
/// opposed to any other error at sign-in (dialog aborted, maintenance, message
/// error). Only this may make the app forget the stored PIN.
fn isLoginRejected(resp: *const fints_mod.ParsedResponse) bool {
    const pin_codes = [_][]const u8{ "9340", "9910", "9930", "9931", "9932", "9933", "9934", "9935", "9936", "9941", "9942", "9943" };
    for (resp.codes[0..resp.code_count]) |*c| {
        for (pin_codes) |pc| if (std.mem.eql(u8, c.codeSlice(), pc)) return true;
        if (c.isError()) {
            const t = c.textSlice();
            if (containsIgnoreCase(t, "PIN") or containsIgnoreCase(t, "Kennung") or containsIgnoreCase(t, "gesperrt") or containsIgnoreCase(t, "Anmeldename")) return true;
        }
    }
    return false;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > hay.len) return needle.len == 0;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Sign-in failed: "Authentication failed" only when the bank refused the login
/// (the app then forgets the PIN); otherwise a plain bank error with its codes.
fn authFailureJson(resp: *const fints_mod.ParsedResponse, buf: []u8) []const u8 {
    return stepFailureJson("Bank refused the request", "Anmeldung", resp, buf);
}

/// A failed dialog step: "Authentication failed" if the bank refused the login,
/// else [what] with the step's explaining code; all codes listed either way.
fn stepFailureJson(comptime what: []const u8, step: []const u8, resp: *const fints_mod.ParsedResponse, buf: []u8) []const u8 {
    var seen: [24]SeenCode = undefined;
    var n: usize = 0;
    for (resp.codes[0..resp.code_count]) |c| {
        if (n == seen.len) break;
        seen[n] = .{ .step = step, .code = c };
        n += 1;
    }
    if (isLoginRejected(resp)) return bankErrorJson("Authentication failed", seen[0..n], buf);
    return bankErrorJson(what, seen[0..n], buf);
}

/// The bank's challenge text for the app's JSON: quotes, line breaks and
/// ISO-8859-1 bytes escaped (raw, they made the answer unreadable and the app
/// said "Bank nicht erreichbar"). FinTS runs on one thread, so one buffer.
var chal_json_buf: [1100]u8 = undefined;
fn jsonEscChallenge(text: []const u8) []const u8 {
    const n = db_mod.jsonEscapeString(&chal_json_buf, text) orelse 0;
    return chal_json_buf[0..n];
}

fn writeJsonEscaped(w: *std.Io.Writer, text: []const u8) !void {
    const n = db_mod.jsonEscapeString(w.unusedCapacitySlice(), text) orelse return error.WriteFailed;
    w.end += n;
}

fn testCode(code: []const u8, text: []const u8) fints_mod.ResponseCode {
    var c: fints_mod.ResponseCode = undefined;
    @memcpy(&c.code, code[0..4]);
    c.reference_len = 0;
    c.parameter_len = 0;
    @memcpy(c.text[0..text.len], text);
    c.text_len = @intCast(text.len);
    return c;
}

test "no statement: the explaining code wins over general notes, all codes listed" {
    const seen = [_]SeenCode{
        .{ .step = "HKKAZ", .code = testCode("0020", "Auftrag ausgef\xfchrt.") },
        .{ .step = "HKKAZ", .code = testCode("3060", "Bitte beachten Sie die enthaltenen Warnungen/Hinweise.") },
        .{ .step = "HKKAZ", .code = testCode("3010", "Keine Ums\xe4tze im Zeitraum.") },
        .{ .step = "HKCAZ", .code = testCode("3060", "Bitte beachten Sie die enthaltenen Warnungen/Hinweise.") },
    };
    var buf: [4096]u8 = undefined;
    const out = noStatementJson(&seen, &buf);
    try std.testing.expect(std.mem.indexOf(u8, out, "No statement payload from bank (HKKAZ 3010: Keine Ums\\u00e4tze im Zeitraum.)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"codes\":\"HKKAZ 0020 Auftrag ausgef\\u00fchrt.; HKKAZ 3060") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "; HKCAZ 3060 ") != null);
    // A real error beats any note.
    const with_error = [_]SeenCode{ seen[2], .{ .step = "HKCAZ", .code = testCode("9010", "Abbruch") } };
    try std.testing.expect(std.mem.indexOf(u8, noStatementJson(&with_error, &buf), "(HKCAZ 9010: Abbruch)") != null);
    // Only general notes: the first non-success one is still named.
    const only_general = [_]SeenCode{seen[1]};
    try std.testing.expect(std.mem.indexOf(u8, noStatementJson(&only_general, &buf), "(HKKAZ 3060: ") != null);
}

test "request preview: statement and TAN segments, account digits masked, never the signature" {
    var out: [512]u8 = undefined;
    const msg = "HNHBK:1:3+000000000200+300+0+1'HNSHK:2:4+PIN:2+999'HKKAZ:3:5+1234567890::280:20041177+N+20260818+20261116'HKTAN:4:6+4+HKKAZ'HNSHA:5:2+123++geheim'HNHBS:6:1+1'";
    const p = requestPreview(msg, &out);
    try std.testing.expectEqualStrings("HKKAZ:3:5+*******890::280:20041177+N+20260818+20261116' HKTAN:4:6+4+HKKAZ' ", p);
    try std.testing.expect(std.mem.indexOf(u8, p, "geheim") == null);
}

test "sign-in: only a refused login counts as a wrong PIN" {
    var buf: [4096]u8 = undefined;
    var resp = fints_mod.ParsedResponse.init();
    resp.codes[0] = testCode("9800", "Dialog abgebrochen");
    resp.codes[1] = testCode("9050", "Die Nachricht enth\xe4lt Fehler.");
    resp.code_count = 2;
    try std.testing.expect(!isLoginRejected(&resp));
    try std.testing.expect(std.mem.startsWith(u8, authFailureJson(&resp, &buf), "{\"status\":\"error\",\"message\":\"Bank refused the request (Anmeldung 9800: Dialog abgebrochen)"));
    resp.codes[1] = testCode("9931", "Anmeldename oder PIN ist falsch.");
    try std.testing.expect(isLoginRejected(&resp));
    try std.testing.expect(std.mem.startsWith(u8, authFailureJson(&resp, &buf), "{\"status\":\"error\",\"message\":\"Authentication failed"));
    resp.codes[1] = testCode("9999", "Zugang gesperrt");
    try std.testing.expect(isLoginRejected(&resp));
}

/// The database was closed or swapped while a fetch waited on the bank: close
/// the dialog, wipe the PIN, write nothing. The error is set last because the
/// dialog end hands the lock back (another call may set its own error meanwhile).
fn fetchAbandoned(msg_buf: *[8192]u8, resp_buf: []u8) ?[*]const u8 {
    sendDialogEnd(&fints_session, fints_session.tanSecFuncSlice(), msg_buf, resp_buf);
    fints_session.resetDialog();
    fints_session.clearPin();
    setError("wimg_fints_fetch: the database changed during the fetch", .{});
    return null;
}

fn wimg_fints_fetch(data: [*]const u8, len: u32) callconv(.c) ?[*]const u8 {
    if (practice.active()) {
        setError("wimg_fints_fetch: off in practice", .{});
        return null;
    }
    if (!fintsEnter("wimg_fints_fetch")) return null;
    defer fintsLeave();
    // A kept TAN answer belongs to the open dialog; signing in again would
    // overwrite its bytes (same store).
    if (!fints_session.has_active_dialog) fints_tan_answer_len = 0;
    var database = global_db orelse {
        setError("wimg_fints_fetch: database not initialized", .{});
        return null;
    };
    const gen = db_gen;

    const json = data[0..len];
    var from_keep: [32]u8 = undefined;
    var to_keep: [32]u8 = undefined;
    const from_raw = keepField(&from_keep, jsonExtractString(json, "\"from\"") orelse "") orelse "";
    const to_raw = keepField(&to_keep, jsonExtractString(json, "\"to\"") orelse "") orelse "";

    // Convert YYYY-MM-DD to YYYYMMDD for FinTS
    var from_buf: [8]u8 = undefined;
    var to_buf: [8]u8 = undefined;
    var from: []const u8 = if (from_raw.len == 10 and from_raw[4] == '-') blk: {
        @memcpy(from_buf[0..4], from_raw[0..4]);
        @memcpy(from_buf[4..6], from_raw[5..7]);
        @memcpy(from_buf[6..8], from_raw[8..10]);
        break :blk from_buf[0..8];
    } else from_raw;
    const to = if (to_raw.len == 10 and to_raw[4] == '-') blk: {
        @memcpy(to_buf[0..4], to_raw[0..4]);
        @memcpy(to_buf[4..6], to_raw[5..7]);
        @memcpy(to_buf[6..8], to_raw[8..10]);
        break :blk to_buf[0..8];
    } else to_raw;

    var msg_buf: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &msg_buf); // signed requests carry the PIN
    // Static: CAMT answers (Comdirect) exceed 64 KB; too big for the stack.
    const resp_buf = &fints_fetch_resp_store;

    // If we have an active dialog (post-TAN), skip auth init and go straight to HKKAZ
    if (!fints_session.has_active_dialog) {
        // The PIN is wiped after every finished or failed fetch. A sign-in without
        // it is a broken message (Comdirect: 9130 "kein Binaerfeld", 9110): never send one.
        if (fints_session.pin_len == 0) {
            return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"PIN missing in session, please reconnect\"}");
        }
        // Step 1: Open a new authenticated dialog for HKKAZ
        fints_session.resetDialog();

        const auth_len = fints_mod.buildAuthInit(&fints_session, &msg_buf) orelse {
            setError("wimg_fints_fetch: failed to build auth init", .{});
            fints_session.clearPin();
            return null;
        };

        // Debug: log auth init raw message
        // Never the request itself: its signature segment carries the PIN.
        dbg.print("[FinTS Zig] auth init msg_len={d}\n", .{auth_len});
        dbg.print("[FinTS Zig] auth init total_len={d}\n", .{auth_len});

        const auth_resp_len = fints_http_mod.sendFintsMessage(
            std.heap.page_allocator,
            fints_session.urlSlice(),
            msg_buf[0..auth_len],
            resp_buf,
        ) catch {
            setError("wimg_fints_fetch: auth HTTP request failed", .{});
            fints_session.clearPin();
            return null;
        };

        var auth_resp = fints_mod.ParsedResponse.init();
        fints_mod.parseResponse(&fints_session, resp_buf[0..auth_resp_len], &auth_resp);
        fints_session.msg_num += 1;

        dbg.print("[FinTS Zig] fetch auth: resp_len={d}, codes={d}, has_tan={}, dialog_id='{s}'\n", .{
            auth_resp_len,
            auth_resp.code_count,
            fints_session.has_pending_tan,
            fints_session.dialogIdSlice(),
        });
        dbg.print("[FinTS Zig] fetch auth: challenge_len={d}, hhduc_len={d}\n", .{
            fints_session.challenge_len,
            fints_session.challenge_hhduc_len,
        });
        if (fints_session.challenge_hhduc_len > 0) {
            const hh = fints_session.challenge_hhduc[0..fints_session.challenge_hhduc_len];
            const p0: u8 = if (hh.len > 0) hh[0] else 0;
            const p1: u8 = if (hh.len > 1) hh[1] else 0;
            const p2: u8 = if (hh.len > 2) hh[2] else 0;
            const p3: u8 = if (hh.len > 3) hh[3] else 0;
            dbg.print("[FinTS Zig] fetch auth: hhduc kind={s}, first4={x:0>2} {x:0>2} {x:0>2} {x:0>2}\n", .{
                classifyHhduc(hh),
                p0,
                p1,
                p2,
                p3,
            });
            if (hh.len >= 4) {
                const type_len: usize = (@as(usize, hh[0]) << 8) | @as(usize, hh[1]);
                if (type_len > 0 and 2 + type_len <= hh.len) {
                    const mime = hh[2 .. 2 + type_len];
                    if (std.mem.startsWith(u8, mime, "image/")) {
                        dbg.print("[FinTS Zig] fetch auth: hhduc mime={s}\n", .{mime});
                    }
                }
            }
        }
        // Show response codes
        for (auth_resp.codes[0..auth_resp.code_count]) |*c| {
            dbg.print("[FinTS Zig] fetch auth code: {s} '{s}'\n", .{ c.codeSlice(), c.textSlice() });
        }
        const p_len = @min(auth_resp_len, 450);
        dbg.print("[FinTS Zig] fetch auth resp[0..{d}]='{s}'\n", .{ p_len, resp_buf[0..p_len] });

        if (auth_resp.hasError()) {
            // python-fints parity: when bank requests TAN mechanism selection (3920),
            // pick a two-step method and retry auth-init once.
            var requested_tan_method = false;
            for (auth_resp.codes[0..auth_resp.code_count]) |*c| {
                if (std.mem.eql(u8, c.codeSlice(), "3920")) {
                    requested_tan_method = true;
                    break;
                }
            }
            if (requested_tan_method and std.mem.eql(u8, fints_session.tanSecFuncSlice(), "999")) {
                selectTanSecFuncFromSync(&auth_resp, &fints_session);
                fints_session.resetDialog();

                const retry_auth_len = fints_mod.buildAuthInit(&fints_session, &msg_buf) orelse {
                    setError("wimg_fints_fetch: failed to build retry auth init", .{});
                    fints_session.clearPin();
                    return null;
                };
                const retry_auth_resp_len = fints_http_mod.sendFintsMessage(
                    std.heap.page_allocator,
                    fints_session.urlSlice(),
                    msg_buf[0..retry_auth_len],
                    resp_buf,
                ) catch {
                    setError("wimg_fints_fetch: retry auth HTTP request failed", .{});
                    fints_session.clearPin();
                    return null;
                };
                auth_resp = fints_mod.ParsedResponse.init();
                fints_mod.parseResponse(&fints_session, resp_buf[0..retry_auth_resp_len], &auth_resp);
                fints_session.msg_num += 1;
                if (!auth_resp.hasError()) {
                    // Continue normal flow from successful retry.
                } else {
                    fints_session.clearPin();
                    var err_buf: [4096]u8 = undefined;
                    return makeLengthPrefixed(authFailureJson(&auth_resp, &err_buf));
                }
            } else {
                fints_session.clearPin();
                var err_buf: [4096]u8 = undefined;
                return makeLengthPrefixed(authFailureJson(&auth_resp, &err_buf));
            }
        }

        // Handle TAN from auth init
        if (fints_session.has_pending_tan) {
            const challenge = fints_session.challenge[0..fints_session.challenge_len];

            // nochallenge = SCA not required, continue to HKKAZ.
            // A decoupled request (3955) is a real challenge even with empty text.
            if (!fints_session.decoupled and isNoChallenge(challenge)) {
                fints_session.has_pending_tan = false;
            } else {
                // Real TAN challenge (e.g. photoTAN) — return to user for TAN entry
                // Dialog stays open; after sendTan, fetch will be called again with has_active_dialog=true
                var result_buf: [16384]u8 = undefined;

                if (fints_session.challenge_hhduc_len > 0) {
                    const hhduc = fints_session.challenge_hhduc[0..fints_session.challenge_hhduc_len];
                    var decoded_hhduc_buf: [8192]u8 = undefined;
                    const normalized_hhduc = normalizePhotoTanPayload(hhduc, &decoded_hhduc_buf);
                    dbg.print("[FinTS Zig] fetch auth: normalized phototan kind={s}, len={d}\n", .{
                        classifyHhduc(normalized_hhduc),
                        normalized_hhduc.len,
                    });
                    const n0: u8 = if (normalized_hhduc.len > 0) normalized_hhduc[0] else 0;
                    const n1: u8 = if (normalized_hhduc.len > 1) normalized_hhduc[1] else 0;
                    const n2: u8 = if (normalized_hhduc.len > 2) normalized_hhduc[2] else 0;
                    const n3: u8 = if (normalized_hhduc.len > 3) normalized_hhduc[3] else 0;
                    dbg.print("[FinTS Zig] fetch auth: normalized first4={x:0>2} {x:0>2} {x:0>2} {x:0>2}\n", .{ n0, n1, n2, n3 });
                    if (normalized_hhduc.len >= 4 and normalized_hhduc[0] == 0x89 and normalized_hhduc[1] == 'P' and normalized_hhduc[2] == 'N' and normalized_hhduc[3] == 'G') {
                        dbg.print("[FinTS Zig] fetch auth: normalized png has_iend={}\n", .{pngHasIend(normalized_hhduc)});
                    }
                    const b64_encoder = std.base64.standard.Encoder;
                    var b64_buf: [12288]u8 = undefined;
                    const b64_data = b64_encoder.encode(&b64_buf, normalized_hhduc);
                    const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"phototan\":\"{s}\",\"decoupled\":{}}}", .{
                        jsonEscChallenge(challenge),
                        b64_data,
                        fints_session.decoupled,
                    }) catch return null;
                    return makeLengthPrefixed(result_json);
                }

                const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"decoupled\":{}}}", .{
                    jsonEscChallenge(challenge),
                    fints_session.decoupled,
                }) catch return null;
                return makeLengthPrefixed(result_json);
            }
        }
    }

    // Step 2: Send HKKAZ in this dialog (either after nochallenge or after TAN confirmation).
    // Handle continuation pages via touchdown token (HIRMS 3040), like python-fints.
    const FetchMode = enum { mt940, camt };

    var imported: u32 = 0;
    var duplicates: u32 = 0;
    var saw_mt940 = false;
    var cut_short = false;
    var saw_camt = false;
    var pending_count: usize = 0;
    var saw_pending_part = false;
    // Track the latest closing balance across all statement pages. The page with
    // the newest value date carries the current account balance.
    var balance_cents: i64 = 0;
    var balance_date_int: u32 = 0; // YYYYMMDD
    const choice = chooseFetchFormat(fints_session.supports_mt940, fints_session.supports_camt, jsonExtractString(json, "\"format\"") orelse "");
    var fetch_mode: FetchMode = if (choice.camt) .camt else .mt940;
    const camt_short = choice.short;
    var used_camt_fallback = false;
    var used_mt940_fallback = false;
    var page_count: u8 = 0;
    var touchdown_buf: [128]u8 = undefined;
    var touchdown: []const u8 = "";
    var resp = fints_mod.ParsedResponse.init();
    const bank = banks_mod.findByBlz(&fints_session.blz);
    const account_name = if (bank) |b| b.nameSlice() else "FinTS";
    // CAMT next to MT940 history: start shortly before the newest booking already
    // here (small answer, under the 64 KB CAMT buffer); twins are skipped below.
    var camt_from_buf: [8]u8 = undefined;
    var latest_buf: [8]u8 = undefined;
    if (dbChanged(gen)) return fetchAbandoned(&msg_buf, resp_buf);
    if (camt_short) {
        if (database.latestBookingDate(account_name)) |latest| {
            const latest_str = std.fmt.bufPrint(&latest_buf, "{d:0>8}", .{latest}) catch "";
            if (daysBefore(latest_str, 3, &camt_from_buf)) |narrow| {
                if (std.mem.order(u8, narrow, from) == .gt) from = narrow;
            }
        }
    }
    // Every code of every answer in this fetch: when no statement comes back, the
    // reason is often in an earlier answer (HKKAZ) than the last one (HKCAZ fallback).
    var seen: [24]SeenCode = undefined;
    var seen_count: usize = 0;
    // 3905 "Bitte senden Sie die Anfrage erneut": the bank had a problem of its own
    // (Comdirect, 2026-11-16: with 9900 "Interner Fehler"). Ask again later, and
    // don't try the CAMT form, which Comdirect then rejects with a misleading 3010.
    var bank_asks_resend = false;
    var last_request_len: usize = 0;

    while (true) {
        const msg_len = switch (fetch_mode) {
            .mt940 => fints_mod.buildFetchStatements(&fints_session, from, to, touchdown, &msg_buf),
            .camt => if (camt_short)
                fints_mod.buildFetchStatementsCamtShort(&fints_session, from, to, touchdown, &msg_buf)
            else
                fints_mod.buildFetchStatementsCamt(&fints_session, from, to, touchdown, &msg_buf),
        } orelse {
            setError("wimg_fints_fetch: failed to build fetch request", .{});
            fints_session.clearPin();
            return null;
        };
        last_request_len = msg_len;
        // Never the request itself: its signature segment carries the PIN.
        dbg.print("[FinTS Zig] fetch mode={s} msg_len={d}\n", .{ if (fetch_mode == .mt940) "mt940" else "camt", msg_len });
        if (fints_session.account_ktv_len > 0) {
            dbg.print("[FinTS Zig] fetch account_ktv='{s}'\n", .{fints_session.accountKtvSlice()});
        } else {
            dbg.print("[FinTS Zig] fetch account_ktv missing, fallback user_id='{s}'\n", .{fints_session.userIdSlice()});
        }
        if (touchdown.len > 0) {
            dbg.print("[FinTS Zig] fetch touchdown='{s}'\n", .{touchdown});
        }

        // First page answered already with the TAN (wimg_fints_send_tan): read
        // that instead of asking again. It's in resp_buf (same static store).
        const from_tan = fints_tan_answer_len > 0 and touchdown.len == 0;
        const resp_len = if (from_tan) blk: {
            const l = fints_tan_answer_len;
            fints_tan_answer_len = 0;
            break :blk l;
        } else fints_http_mod.sendFintsMessage(
            std.heap.page_allocator,
            fints_session.urlSlice(),
            msg_buf[0..msg_len],
            resp_buf,
        ) catch {
            setError("wimg_fints_fetch: HTTP request failed", .{});
            fints_session.clearPin();
            return null;
        };

        resp = fints_mod.ParsedResponse.init();
        fints_mod.parseResponse(&fints_session, resp_buf[0..resp_len], &resp);
        if (!from_tan) fints_session.msg_num += 1;
        for (resp.codes[0..resp.code_count]) |c| {
            if (seen_count == seen.len) break;
            seen[seen_count] = .{ .step = if (fetch_mode == .camt) "HKCAZ" else "HKKAZ", .code = c };
            seen_count += 1;
        }
        for (resp.codes[0..resp.code_count]) |*c| {
            if (std.mem.eql(u8, c.codeSlice(), "3905")) bank_asks_resend = true;
        }

        // TAN challenge requested for HKKAZ only when no statement payload was returned.
        if (fints_session.has_pending_tan and resp.mt940_len == 0 and resp.camt_len == 0) {
            var result_buf: [16384]u8 = undefined;
            const challenge = fints_session.challenge[0..fints_session.challenge_len];
            if (!fints_session.decoupled and isNoChallenge(challenge)) {
                fints_session.has_pending_tan = false;
                fints_session.challenge_len = 0;
                fints_session.challenge_hhduc_len = 0;
            } else {
                if (fints_session.challenge_hhduc_len > 0) {
                    const hhduc = fints_session.challenge_hhduc[0..fints_session.challenge_hhduc_len];
                    var decoded_hhduc_buf: [8192]u8 = undefined;
                    const normalized_hhduc = normalizePhotoTanPayload(hhduc, &decoded_hhduc_buf);
                    const b64_encoder = std.base64.standard.Encoder;
                    var b64_buf: [12288]u8 = undefined;
                    const b64_data = b64_encoder.encode(&b64_buf, normalized_hhduc);
                    const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"phototan\":\"{s}\",\"decoupled\":{}}}", .{
                        jsonEscChallenge(challenge),
                        b64_data,
                        fints_session.decoupled,
                    }) catch return null;
                    return makeLengthPrefixed(result_json);
                }
                const result_json = std.fmt.bufPrint(&result_buf, "{{\"status\":\"tan_required\",\"challenge\":\"{s}\",\"decoupled\":{}}}", .{
                    jsonEscChallenge(challenge),
                    fints_session.decoupled,
                }) catch return null;
                return makeLengthPrefixed(result_json);
            }
        }

        if (resp.mt940_len > 0) {
            saw_mt940 = true;

            const txn_buf = &fints_txn_store;
            const mt940_result = mt940_mod.parseMt940(
                resp.mt940_data[0..resp.mt940_len],
                account_name,
                txn_buf,
            );
            if (resp.truncated or mt940_result.count >= txn_buf.len) cut_short = true;

            if (mt940_result.closing_balance_date > balance_date_int) {
                balance_date_int = mt940_result.closing_balance_date;
                balance_cents = mt940_result.closing_balance;
            }

            dbg.print("[FinTS Zig] fetch hkkaz mt940 parsed count={d}, errors={d}, mt940_len={d}\n", .{
                mt940_result.count,
                mt940_result.errors,
                resp.mt940_len,
            });
            const preview_len = @min(@as(usize, resp.mt940_len), 180);
            if (preview_len > 0) {
                dbg.print("[FinTS Zig] fetch hkkaz mt940 preview[0..{d}]='{s}'\n", .{
                    preview_len,
                    resp.mt940_data[0..preview_len],
                });
            }

            if (dbChanged(gen)) return fetchAbandoned(&msg_buf, resp_buf);
            const applied = import_mod.apply(&database, txn_buf[0..mt940_result.count], .same_id, &.{});
            imported += applied.imported;
            duplicates += applied.duplicates;
        } else if (resp.camt_len > 0) {
            saw_camt = true;

            const txn_buf = &fints_txn_store;
            // Next to MT940 history (format camt): value dates, like MT940.
            const camt_result = if (camt_short)
                camt_mod.parseCamtValueDated(resp.camt_data[0..resp.camt_len], account_name, txn_buf)
            else
                camt_mod.parseCamt(resp.camt_data[0..resp.camt_len], account_name, txn_buf);
            if (resp.truncated or camt_result.count >= txn_buf.len) cut_short = true;

            if (camt_result.closing_balance_date > balance_date_int) {
                balance_date_int = camt_result.closing_balance_date;
                balance_cents = camt_result.closing_balance;
            }

            dbg.print("[FinTS Zig] fetch hkcaz camt parsed count={d}, errors={d}, camt_len={d}\n", .{
                camt_result.count,
                camt_result.errors,
                resp.camt_len,
            });
            const preview_len = @min(@as(usize, resp.camt_len), 180);
            if (preview_len > 0) {
                dbg.print("[FinTS Zig] fetch hkcaz camt preview[0..{d}]='{s}'\n", .{
                    preview_len,
                    resp.camt_data[0..preview_len],
                });
            }

            // CAMT next to MT940 history: a booking whose twin (same account, day and
            // amount) is already here is skipped (import.zig, TwinRule.day_and_amount).
            if (dbChanged(gen)) return fetchAbandoned(&msg_buf, resp_buf);
            var twin_scratch: [2000]bool = undefined;
            const applied = import_mod.apply(&database, txn_buf[0..camt_result.count], if (camt_short) .day_and_amount else .same_id, &twin_scratch);
            imported += applied.imported;
            duplicates += applied.duplicates;
        }

        // Not yet booked ("vorgemerkt"): parsed apart, never imported as booked.
        if (resp.pending_mt940_len > 0) saw_pending_part = true;
        if (resp.pending_mt940_len > 0 and pending_count < fints_pending_store.len) {
            const r = mt940_mod.parseMt940(resp.pending_mt940_data[0..resp.pending_mt940_len], account_name, fints_pending_store[pending_count..]);
            pending_count += r.count;
        }
        if (resp.pending_camt_len > 0 and pending_count < fints_pending_store.len) {
            const r = camt_mod.parseCamtPending(resp.pending_camt_data[0..resp.pending_camt_len], account_name, fints_pending_store[pending_count..]);
            pending_count += r.count;
        }

        const next_touchdown = extractTouchdownToken(&resp, &touchdown_buf);
        // 3040 says "more to come" but gave no token we can use: the rest of the
        // range is missing, said in the result instead of a quiet success.
        if (next_touchdown.len == 0 and resp.hasCode("3040")) cut_short = true;
        if (next_touchdown.len == 0) {
            // CAMT first gave nothing (and the bank didn't ask to resend): MT940 once.
            if (fetch_mode == .camt and camt_short and !saw_camt and fints_session.supports_mt940 and !bank_asks_resend and !used_mt940_fallback) {
                fetch_mode = .mt940;
                used_mt940_fallback = true;
                touchdown = "";
                page_count = 0;
                dbg.print("[FinTS Zig] fetch fallback: switching from HKCAZ to HKKAZ\n", .{});
                continue;
            }
            if (fetch_mode == .mt940 and !saw_mt940 and fints_session.supports_camt and !bank_asks_resend and !used_mt940_fallback) {
                fetch_mode = .camt;
                used_camt_fallback = true;
                touchdown = "";
                page_count = 0;
                dbg.print("[FinTS Zig] fetch fallback: switching from HKKAZ to HKCAZ\n", .{});
                continue;
            }
            break;
        }
        touchdown = next_touchdown;
        page_count += 1;
        if (page_count >= 30) break; // safety guard against endless touchdown loops
    }

    if (!saw_mt940 and !saw_camt) {
        // Before HKEND overwrites msg_buf: what we asked for, for the log.
        var preview_buf: [1024]u8 = undefined;
        var preview_len = requestPreview(msg_buf[0..last_request_len], &preview_buf).len;
        // The TAN method the bank announced and what we made of it (no PIN, no names).
        const method = fints_mod.findTanMethod(&fints_session, fints_session.tanSecFuncSlice());
        if (std.fmt.bufPrint(preview_buf[preview_len..], "| tan: sec_func={s} hktan=v{d} descr={d} media={d} decoupled={} medium_known={} medium_required={}", .{
            fints_session.tanSecFuncSlice(),
            fints_session.hitan_version,
            fints_session.tan_description_required,
            fints_session.tan_supported_media_number,
            if (method) |m| m.decoupled else false,
            fints_session.tan_medium_name_len > 0,
            fints_session.tan_medium_required,
        })) |t| preview_len += t.len else |_| {}
        const preview = preview_buf[0..preview_len];
        _ = sendDialogEnd(&fints_session, fints_session.tanSecFuncSlice(), &msg_buf, resp_buf);
        fints_session.resetDialog(); // the next fetch signs in again (no PIN-less HKKAZ into a closed dialog)
        fints_session.clearPin();
        var result_buf: [4096]u8 = undefined;
        if (bank_asks_resend) return makeLengthPrefixed(bankErrorJsonReq("Bank asks to try again", seen[0..seen_count], preview, &result_buf));
        return makeLengthPrefixed(bankErrorJsonReq("No statement payload from bank", seen[0..seen_count], preview, &result_buf));
    }

    if (used_camt_fallback) {
        dbg.print("[FinTS Zig] fetch fallback used: HKCAZ/HICAZ path\n", .{});
    }
    dbg.print("[FinTS Zig] fetch hkkaz import result imported={d}, duplicates={d}\n", .{ imported, duplicates });

    // Auto-create account entry
    if (dbChanged(gen)) return fetchAbandoned(&msg_buf, resp_buf);
    database.ensureAccount(account_name, account_name, "#4361ee") catch {};

    // As after a CSV import: new bookings may complete a fixed cost or change its price.
    if (imported > 0) _ = recurring.detectRecurring(&database) catch 0;

    // Persist the statement closing balance so the UI can show a real account
    // balance instead of a meaningless sum of fetched transactions.
    if (balance_date_int > 0) {
        var date_buf: [10]u8 = undefined;
        const y = balance_date_int / 10000;
        const m = (balance_date_int / 100) % 100;
        const d = balance_date_int % 100;
        const date_str = std.fmt.bufPrint(&date_buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ y, m, d }) catch "";
        if (date_str.len > 0) {
            database.setAccountBalance(account_name, balance_cents, date_str) catch {};
        }
    }

    // MT940 without a pending part (Comdirect): the bank still lists its
    // not-yet-booked entries in CAMT (HICAZ DE 4). One extra request for the
    // last 30 days; only that part is used, booked entries stay from MT940
    // (switching them to CAMT would change their texts and ids).
    if (fetch_mode == .mt940 and !saw_pending_part and fints_session.supports_camt and fints_session.account_iban_len > 0) {
        var pfrom_buf: [8]u8 = undefined;
        const pfrom = daysBefore(to, 30, &pfrom_buf) orelse from;
        if (fints_mod.buildPendingCamt(&fints_session, pfrom, to, &msg_buf)) |plen| {
            if (fints_http_mod.sendFintsMessage(std.heap.page_allocator, fints_session.urlSlice(), msg_buf[0..plen], resp_buf)) |rlen| {
                resp = fints_mod.ParsedResponse.init();
                fints_mod.parseResponse(&fints_session, resp_buf[0..rlen], &resp);
                fints_session.msg_num += 1;
                // A bank that wants a TAN for this just gives no pending list. The
                // TAN flag can be left over from the dialog (Comdirect: HITAN with
                // 3076, no TAN needed), so a pending part in the answer always wins.
                fints_session.has_pending_tan = false;
                if (resp.pending_camt_len > 0 and pending_count < fints_pending_store.len) {
                    const r = camt_mod.parseCamtPending(resp.pending_camt_data[0..resp.pending_camt_len], account_name, fints_pending_store[pending_count..]);
                    pending_count += r.count;
                }
            } else |_| {}
        }
    }

    // Whose account it is: never learn a rule from that name (db.isOwnerWord).
    if (dbChanged(gen)) return fetchAbandoned(&msg_buf, resp_buf);
    if (fints_session.owner_name_len > 0) database.rememberOwner(fints_session.owner_name[0..fints_session.owner_name_len]);

    // The bank answered with statements: its pending list replaces ours (an
    // empty one clears it, those have been booked or dropped meanwhile).
    for (fints_pending_store[0..pending_count]) |*t| {
        if (t.category == .uncategorized) t.category = categories.matchRules(database.handle, t.descriptionSlice());
    }
    database.replacePending(account_name, fints_pending_store[0..pending_count]) catch {};

    // End dialog
    _ = sendDialogEnd(&fints_session, fints_session.tanSecFuncSlice(), &msg_buf, resp_buf);
    fints_session.resetDialog(); // the next fetch signs in again (no PIN-less HKKAZ into a closed dialog)
    fints_session.clearPin();

    var result_buf: [256]u8 = undefined;
    // "truncated": part of a page didn't fit and wasn't imported (a fetch of a
    // shorter range gets it). Said instead of hidden.
    const result_json = std.fmt.bufPrint(&result_buf, "{{\"imported\":{d},\"duplicates\":{d},\"pending\":{d},\"truncated\":{}}}", .{ imported, duplicates, pending_count, cut_short }) catch return null;
    return makeLengthPrefixed(result_json);
}

/// Get the list of supported banks as JSON.
/// Returns length-prefixed JSON array.
fn wimg_fints_get_banks() callconv(.c) ?[*]const u8 {
    var buf: [262144]u8 = undefined; // 256KB — ~1750 banks × ~140 bytes each
    const len = banks_mod.toJson(&buf) orelse {
        setError("wimg_fints_get_banks: buffer too small", .{});
        return null;
    };
    return makeLengthPrefixed(buf[0..len]);
}

/// Fetch available TAN media from the bank via HKTAB.
/// Requires an active session (call wimg_fints_connect first).
/// Returns length-prefixed JSON object:
/// - success: {"status":"ok","media":[{"name":"...","status":1},...]}
/// - error:   {"status":"error","message":"..."}
/// Closes the HKTAB dialog, then puts the result in the return arena. Not the
/// other way round: the dialog end hands the lock back, and another call's
/// wimg_free would reset the arena under a pointer already handed out.
fn endTanMedia(msg_buf: *[8192]u8, resp_buf: []u8, result: []const u8) ?[*]const u8 {
    sendDialogEnd(&fints_session, fints_session.tanSecFuncSlice(), msg_buf, resp_buf);
    fints_session.resetDialog();
    return makeLengthPrefixed(result);
}

fn wimg_fints_get_tan_media() callconv(.c) ?[*]const u8 {
    if (practice.active()) {
        setError("wimg_fints_get_tan_media: off in practice", .{});
        return null;
    }
    if (!fintsEnter("wimg_fints_get_tan_media")) return null;
    defer fintsLeave();
    if (!fints_session.tan_medium_required) {
        // Bank does not require TAN medium selection.
        return makeLengthPrefixed("{\"status\":\"ok\",\"media\":[]}");
    }

    if (fints_session.pin_len == 0) {
        return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"PIN missing in session, please reconnect\"}");
    }

    var msg_buf: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &msg_buf); // signed requests carry the PIN
    var resp_buf: [65536]u8 = undefined;

    // HKTAB needs an open dialog. Open one whose HKTAN names HKTAB, which the bank
    // accepts without a TAN, ask for the media, and close it again.
    fints_session.resetDialog();
    const init_len = fints_mod.buildTanMediaDialogInit(&fints_session, &msg_buf) orelse {
        return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"Failed to build TAN media dialog\"}");
    };
    const init_resp_len = fints_http_mod.sendFintsMessage(
        std.heap.page_allocator,
        fints_session.urlSlice(),
        msg_buf[0..init_len],
        &resp_buf,
    ) catch {
        setError("wimg_fints_get_tan_media: dialog init HTTP request failed", .{});
        return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"HKTAB HTTP request failed\"}");
    };
    var init_resp = fints_mod.ParsedResponse.init();
    fints_mod.parseResponse(&fints_session, resp_buf[0..init_resp_len], &init_resp);
    fints_session.msg_num += 1;
    if (init_resp.hasError()) {
        for (init_resp.codes[0..init_resp.code_count]) |*c| {
            dbg.print("[FinTS Zig] HKTAB dialog init code: {s} '{s}'\n", .{ c.codeSlice(), c.textSlice() });
        }
        fints_session.resetDialog();
        return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"TAN-Medien konnten nicht geladen werden\"}");
    }
    // The dialog is closed on every path below; the next fetch opens its own.
    // Every path below goes through endTanMedia: closes the dialog, then the result.

    // Build and send HKTAB request
    const msg_len = fints_mod.buildFetchTanMedia(&fints_session, &msg_buf) orelse {
        setError("wimg_fints_get_tan_media: failed to build HKTAB message", .{});
        return endTanMedia(&msg_buf, &resp_buf, "{\"status\":\"error\",\"message\":\"Failed to build HKTAB message\"}");
    };

    const resp_len = fints_http_mod.sendFintsMessage(
        std.heap.page_allocator,
        fints_session.urlSlice(),
        msg_buf[0..msg_len],
        &resp_buf,
    ) catch {
        setError("wimg_fints_get_tan_media: HTTP request failed", .{});
        return endTanMedia(&msg_buf, &resp_buf, "{\"status\":\"error\",\"message\":\"HKTAB HTTP request failed\"}");
    };

    var resp = fints_mod.ParsedResponse.init();
    fints_mod.parseResponse(&fints_session, resp_buf[0..resp_len], &resp);
    fints_session.msg_num += 1;

    dbg.print("[FinTS Zig] HKTAB resp: tan_media_count={d}\n", .{resp.tan_media_count});

    // Build JSON object with TAN media array
    var json_buf: [3072]u8 = undefined;
    var json_pos: usize = 0;
    const prefix = "{\"status\":\"ok\",\"media\":[";
    if (prefix.len > json_buf.len) return endTanMedia(&msg_buf, &resp_buf, "{\"status\":\"error\",\"message\":\"Internal buffer overflow\"}");
    @memcpy(json_buf[json_pos .. json_pos + prefix.len], prefix);
    json_pos += prefix.len;

    for (resp.tan_media[0..resp.tan_media_count], 0..) |*media, i| {
        if (i > 0) {
            json_buf[json_pos] = ',';
            json_pos += 1;
        }
        const entry_prefix = "{\"name\":\"";
        if (json_pos + entry_prefix.len >= json_buf.len) break;
        @memcpy(json_buf[json_pos .. json_pos + entry_prefix.len], entry_prefix);
        json_pos += entry_prefix.len;
        json_pos += db_mod.jsonEscapeString(json_buf[json_pos..], media.nameSlice()) orelse 0;
        const entry_suffix = "\",\"status\":";
        if (json_pos + entry_suffix.len >= json_buf.len) break;
        @memcpy(json_buf[json_pos .. json_pos + entry_suffix.len], entry_suffix);
        json_pos += entry_suffix.len;
        const status_text = std.fmt.bufPrint(json_buf[json_pos..], "{d}", .{media.status}) catch break;
        json_pos += status_text.len;
        if (json_pos >= json_buf.len) break;
        json_buf[json_pos] = '}';
        json_pos += 1;
    }

    const close = "]}";
    if (json_pos + close.len > json_buf.len) return endTanMedia(&msg_buf, &resp_buf, "{\"status\":\"error\",\"message\":\"Internal buffer overflow\"}");
    @memcpy(json_buf[json_pos .. json_pos + close.len], close);
    json_pos += close.len;

    return endTanMedia(&msg_buf, &resp_buf, json_buf[0..json_pos]);
}

/// Set the selected TAN medium name in the session.
/// Input JSON: {"name":"iPhone von Max"}
/// This must be called before wimg_fints_fetch if the bank requires medium selection.
fn wimg_fints_set_tan_medium(data: [*]const u8, len: u32) callconv(.c) ?[*]const u8 {
    if (practice.active()) {
        setError("wimg_fints_set_tan_medium: off in practice", .{});
        return null;
    }
    const json = data[0..len];
    const name = jsonExtractString(json, "\"name\"") orelse {
        return makeLengthPrefixed("{\"status\":\"error\",\"message\":\"Missing name field\"}");
    };

    const n_len = @min(name.len, fints_session.tan_medium_name.len);
    @memcpy(fints_session.tan_medium_name[0..n_len], name[0..n_len]);
    fints_session.tan_medium_name_len = @intCast(n_len);

    dbg.print("[FinTS Zig] TAN medium set to '{s}'\n", .{fints_session.tan_medium_name[0..n_len]});

    return makeLengthPrefixed("{\"status\":\"ok\"}");
}

// --- Helpers ---

fn makeLengthPrefixed(data: []const u8) ?[*]const u8 {
    const out = fba.allocator().alloc(u8, data.len + 5) catch return null;
    const len_bytes: [4]u8 = @bitCast(@as(u32, @intCast(data.len)));
    out[0] = len_bytes[0];
    out[1] = len_bytes[1];
    out[2] = len_bytes[2];
    out[3] = len_bytes[3];
    @memcpy(out[4 .. 4 + data.len], data);
    out[4 + data.len] = 0;
    return out.ptr;
}

fn formatImportResultEx(buf: *[512]u8, result: *const ImportResult, format: parser.CsvFormat, categorized: u32) ?usize {
    const template = "{{\"total_rows\":{d},\"imported\":{d},\"skipped_duplicates\":{d},\"errors\":{d},\"format\":\"{s}\",\"categorized\":{d}}}";
    const slice = std.fmt.bufPrint(buf, template, .{
        result.total_rows,
        result.imported,
        result.skipped_duplicates,
        result.errors,
        format.name(),
        categorized,
    }) catch return null;
    return slice.len;
}

// --- Simple JSON field extractors (no allocator needed) ---

/// A string value from the apps' JSON, unescaped (\" \\ \/ \n \uXXXX). Without a
/// backslash the slice points into `json`; with one, into a small ring of
/// buffers (one call reads up to five values: blz, user, pin, product, system id).
/// Until 2026-12 escapes were left in, so a PIN or login with " or \ went to
/// the bank wrong (iOS also writes / as \/).
/// Unescaped strings from `jsonExtractString` (a PIN or TAN with a quote or
/// backslash lands here). Wiped after each sign-in and TAN call.
const JsonRing = struct {
    var bufs: [8][1024]u8 = undefined;
    var next: usize = 0;
};

fn wipeJsonRing() void {
    for (&JsonRing.bufs) |*b| std.crypto.secureZero(u8, b);
}

fn jsonExtractString(json: []const u8, key: []const u8) ?[]const u8 {
    const key_pos = std.mem.indexOf(u8, json, key) orelse return null;
    var i = key_pos + key.len;

    // Skip whitespace and colon
    while (i < json.len and (json[i] == ' ' or json[i] == ':' or json[i] == '\t')) : (i += 1) {}

    // Expect opening quote
    if (i >= json.len or json[i] != '"') return null;
    i += 1;

    // Closing quote: the first one not escaped.
    const start = i;
    var escaped = false;
    while (i < json.len) : (i += 1) {
        if (json[i] == '\\') {
            escaped = true;
            i += 1; // skip the escaped character
            continue;
        }
        if (json[i] == '"') break;
    }
    if (i >= json.len) return null;
    const raw = json[start..i];
    if (!escaped) return raw;

    const buf = &JsonRing.bufs[JsonRing.next];
    JsonRing.next = (JsonRing.next + 1) % JsonRing.bufs.len;
    const n = db_mod.jsonUnescapeString(buf, raw) orelse return raw;
    return buf[0..n];
}

test "jsonExtractString unescapes quotes, backslashes and slashes" {
    const json = "{\"user\":\"max\\/1\",\"pin\":\"a\\\"b\\\\c\",\"blz\":\"20041177\"}";
    try std.testing.expectEqualStrings("max/1", jsonExtractString(json, "\"user\"").?);
    try std.testing.expectEqualStrings("a\"b\\c", jsonExtractString(json, "\"pin\"").?);
    try std.testing.expectEqualStrings("20041177", jsonExtractString(json, "\"blz\"").?);
    try std.testing.expectEqualStrings("Bäcker", jsonExtractString("{\"name\":\"B\\u00e4cker\"}", "\"name\"").?);
}

fn jsonExtractNumber(json: []const u8, key: []const u8) ?i64 {
    const key_pos = std.mem.indexOf(u8, json, key) orelse return null;
    var i = key_pos + key.len;

    while (i < json.len and (json[i] == ' ' or json[i] == ':' or json[i] == '\t')) : (i += 1) {}

    // Parse number (may be decimal like 1234.56, convert to cents)
    var negative = false;
    if (i < json.len and json[i] == '-') {
        negative = true;
        i += 1;
    }

    var whole: i64 = 0;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {
        whole = whole * 10 + (json[i] - '0');
    }

    var frac: i64 = 0;
    var frac_digits: u8 = 0;
    if (i < json.len and json[i] == '.') {
        i += 1;
        while (i < json.len and json[i] >= '0' and json[i] <= '9' and frac_digits < 2) : (i += 1) {
            frac = frac * 10 + (json[i] - '0');
            frac_digits += 1;
        }
    }
    if (frac_digits == 1) frac *= 10;

    var cents = whole * 100 + frac;
    if (negative) cents = -cents;
    return cents;
}

const AccountInfo = struct { id: []const u8, name: []const u8, color: []const u8 };

fn accountInfoForFormat(format: parser.CsvFormat) AccountInfo {
    return switch (format) {
        .comdirect => .{ .id = "comdirect", .name = "Comdirect", .color = "#f5a623" },
        .trade_republic => .{ .id = "trade_republic", .name = "Trade Republic", .color = "#1a1a2e" },
        .scalable_capital => .{ .id = "scalable_capital", .name = "Scalable Capital", .color = "#6c5ce7" },
        .revolut => .{ .id = "revolut", .name = "Revolut", .color = "#191c1f" },
        .unknown => .{ .id = "unknown", .name = "Unbekannt", .color = "#4361ee" },
    };
}

test "extractTouchdownToken prefers structured parameter field" {
    var resp = fints_mod.ParsedResponse.init();
    resp.code_count = 1;
    @memcpy(resp.codes[0].code[0..4], "3040");
    @memcpy(resp.codes[0].parameter[0..8], "TD123456");
    resp.codes[0].parameter_len = 8;
    const text = "Weitere Daten folgen:ALT";
    @memcpy(resp.codes[0].text[0..text.len], text);
    resp.codes[0].text_len = @intCast(text.len);

    var out: [64]u8 = undefined;
    const tok = extractTouchdownToken(&resp, &out);
    try std.testing.expectEqualStrings("TD123456", tok);
}

test "extractTouchdownToken parses token from localized text fallback" {
    var resp = fints_mod.ParsedResponse.init();
    resp.code_count = 1;
    @memcpy(resp.codes[0].code[0..4], "3040");
    resp.codes[0].parameter_len = 0;
    const text = "Weitere Daten folgen, Aufsetzpunkt: ABCD-01";
    @memcpy(resp.codes[0].text[0..text.len], text);
    resp.codes[0].text_len = @intCast(text.len);

    var out: [64]u8 = undefined;
    const tok = extractTouchdownToken(&resp, &out);
    try std.testing.expectEqualStrings("ABCD-01", tok);
}

test "extractTouchdownToken ignores non-token text" {
    var resp = fints_mod.ParsedResponse.init();
    resp.code_count = 1;
    @memcpy(resp.codes[0].code[0..4], "3040");
    resp.codes[0].parameter_len = 0;
    const text = "Weitere Daten folgen";
    @memcpy(resp.codes[0].text[0..text.len], text);
    resp.codes[0].text_len = @intCast(text.len);

    var out: [64]u8 = undefined;
    const tok = extractTouchdownToken(&resp, &out);
    try std.testing.expectEqual(@as(usize, 0), tok.len);
}

test "selectTanSecFuncFromSync maps photoTAN label to 902" {
    var s = fints_mod.FintsSession.init("20041177", "https://x.de/f", "u", "p");
    @memcpy(s.tan_sec_func[0..3], "999");
    s.tan_sec_func_len = 3;

    var resp = fints_mod.ParsedResponse.init();
    resp.code_count = 1;
    @memcpy(resp.codes[0].code[0..4], "3920");
    resp.codes[0].parameter_len = 0;
    const txt = "Verfuegbare TAN-Verfahren?: photoTAN.";
    @memcpy(resp.codes[0].text[0..txt.len], txt);
    resp.codes[0].text_len = @intCast(txt.len);

    selectTanSecFuncFromSync(&resp, &s);
    try std.testing.expectEqualStrings("902", s.tanSecFuncSlice());
}

test "daysBefore crosses months, years and leap days" {
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("20261015", daysBefore("20261114", 30, &b).?);
    try std.testing.expectEqualStrings("20251202", daysBefore("20260101", 30, &b).?);
    try std.testing.expectEqualStrings("20240229", daysBefore("20240301", 1, &b).?);
    try std.testing.expect(daysBefore("2026-11", 1, &b) == null);
}

test "challenge text is JSON-escaped for the app" {
    try std.testing.expectEqualStrings("Bitte \\\"Freigabe\\\" \\nf\\u00fcr 50 EUR", jsonEscChallenge("Bitte \"Freigabe\" \nf\xfcr 50 EUR"));
}

test "an import detects fixed costs without Erneut erkennen" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    defer wimg_close();
    const csv =
        "\"Buchungstag\";\"Wertstellung (Valuta)\";\"Vorgang\";\"Buchungstext\";\"Umsatz in EUR\"\n" ++
        "\"03.11.2026\";\"03.11.2026\";\"Lastschrift\";\"MUSTERSTREAM ABO\";\"-12,99\"\n" ++
        "\"03.10.2026\";\"03.10.2026\";\"Lastschrift\";\"MUSTERSTREAM ABO\";\"-12,99\"\n" ++
        "\"03.09.2026\";\"03.09.2026\";\"Lastschrift\";\"MUSTERSTREAM ABO\";\"-12,99\"\n" ++
        "\"03.08.2026\";\"03.08.2026\";\"Lastschrift\";\"MUSTERSTREAM ABO\";\"-12,99\"\n";
    const res = wimg_import_csv(csv.ptr, csv.len) orelse return error.ImportFailed;
    const n = std.mem.readInt(u32, res[0..4], .little);
    wimg_free(res, n + 4);
    const database = global_db.?;
    var stmt: ?*@import("sqlite_c.zig").sqlite3_stmt = null;
    const c = @import("sqlite_c.zig");
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(database.handle, "SELECT COUNT(*) FROM recurring_patterns WHERE active = 1;", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt.?);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt.?));
    try std.testing.expect(c.sqlite3_column_int(stmt.?, 0) >= 1);
}

test "statement file: imported into the bank's account, the same file twice adds nothing" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    defer wimg_close();
    const sta = ":20:STARTUMS\r\n:25:20041177/1234567890\r\n:28C:00001/001\r\n:60F:C261101EUR1000,00\r\n" ++
        ":61:2611030301DR12,99NDDTNONREF\r\n:86:005?00LASTSCHRIFT?20MUSTERSTREAM ABO\r\n" ++
        ":61:2611050501DR45,10NDDTNONREF\r\n:86:005?00LASTSCHRIFT?20MUSTERMARKT EINKAUF\r\n" ++
        ":62F:C261105EUR941,91\r\n-\r\n";
    const r1 = wimg_import_statement(sta.ptr, sta.len) orelse return error.ImportFailed;
    const n1 = std.mem.readInt(u32, r1[0..4], .little);
    defer wimg_free(r1, n1 + 4);
    try std.testing.expect(std.mem.indexOf(u8, r1[4 .. 4 + n1], "\"imported\":2") != null);
    const r2 = wimg_import_statement(sta.ptr, sta.len) orelse return error.ImportFailed;
    const n2 = std.mem.readInt(u32, r2[0..4], .little);
    defer wimg_free(r2, n2 + 4);
    try std.testing.expect(std.mem.indexOf(u8, r2[4 .. 4 + n2], "\"imported\":0,\"skipped_duplicates\":2") != null);
    // The account is the bank's name (the one a FinTS connection would use), with the statement's balance.
    const bank = banks_mod.findByBlz("20041177").?;
    var database = global_db.?;
    const c = @import("sqlite_c.zig");
    var stmt: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(database.handle, "SELECT balance_cents FROM accounts WHERE id = ?1;", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_text(stmt.?, 1, bank.nameSlice().ptr, @intCast(bank.nameSlice().len), c.SQLITE_STATIC);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt.?));
    try std.testing.expectEqual(@as(i64, 94191), c.sqlite3_column_int64(stmt.?, 0));
    _ = &database;
}

test "start-up drops a learned rule on a booking word and sorts its bookings again" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    const c = @import("sqlite_c.zig");
    var database = global_db.?;
    try database.exec("INSERT INTO rules (pattern, category, priority) VALUES ('BELASTUNG', 4, 1);");
    try database.exec("INSERT INTO transactions (id, date_year, date_month, date_day, description, amount_cents, category) VALUES ('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 2026, 11, 3, 'LASTSCHRIFT / BELASTUNG MUSTERSTREAM', -999, 4);");
    std.testing.expectEqual(@as(u32, 1), database.dropGenericLearnedRules()) catch |e| {
        wimg_close();
        return e;
    };
    var st: ?*c.sqlite3_stmt = null;
    _ = c.sqlite3_prepare_v2(database.handle, "SELECT (SELECT COUNT(*) FROM rules WHERE pattern = 'BELASTUNG'), (SELECT category FROM transactions);", -1, &st, null);
    defer _ = c.sqlite3_finalize(st.?);
    _ = c.sqlite3_step(st.?);
    try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_column_int(st.?, 0));
    try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_column_int(st.?, 1));
    wimg_close();
}

test "an older database gets the new rules once, and its bookings are sorted with them" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    const c = @import("sqlite_c.zig");
    var database = global_db.?;
    defer wimg_close();
    // A new database already has them.
    try std.testing.expectEqual(@as(usize, 0), database.addNewDefaultRules());
    // Pretend it was made with the first set only.
    try database.exec("DELETE FROM rules WHERE pattern IN ('BACKWERK', 'KRANKENVERS'); UPDATE meta SET value = '1' WHERE key = 'rules';");
    try database.exec("INSERT INTO transactions (id, date_year, date_month, date_day, description, amount_cents, category) VALUES " ++
        "('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', 2026, 12, 1, 'BackWerk Musterstadt, Musterstadt DE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung', -1110, 0)," ++
        "('cccccccccccccccccccccccccccccccc', 2026, 12, 1, 'BEISPIEL Krankenvers. AG Versicherun gsnr. 123456789 Beitrag', -2933, 0)," ++
        "('dddddddddddddddddddddddddddddddd', 2026, 12, 1, 'BackWerk Musterstadt, Musterstadt DE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung', -500, 6);");
    try std.testing.expectEqual(@as(usize, 2), database.addNewDefaultRules());
    try std.testing.expectEqual(@as(usize, 0), database.addNewDefaultRules());
    _ = wimg_auto_categorize();
    var st: ?*c.sqlite3_stmt = null;
    _ = c.sqlite3_prepare_v2(database.handle, "SELECT category FROM transactions ORDER BY id;", -1, &st, null);
    defer _ = c.sqlite3_finalize(st.?);
    const want = [_]c_int{ 2, 9, 6 }; // dining, insurance (cut word), the user's own choice kept
    for (want) |w| {
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(st.?));
        try std.testing.expectEqual(w, c.sqlite3_column_int(st.?, 0));
    }
}

test "a booking named after the account holder learns no rule and moves nothing else" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    const c = @import("sqlite_c.zig");
    var database = global_db.?;
    defer wimg_close();
    database.rememberOwner("Max Mustermann");
    database.rememberOwner("MAX MUSTERMANN"); // once only
    try database.exec("INSERT INTO transactions (id, date_year, date_month, date_day, description, amount_cents, category) VALUES " ++
        "('eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee', 2026, 12, 1, 'Mustermann Max End-to-End-Ref.: nicht angegeben', -35000, 0)," ++
        "('ffffffffffffffffffffffffffffffff', 2026, 12, 2, 'Mustermann Max Rueckzahlung Essen', 2000, 0);");
    _ = try database.setCategory("eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", 32, 4);
    var st: ?*c.sqlite3_stmt = null;
    _ = c.sqlite3_prepare_v2(database.handle, "SELECT (SELECT COUNT(*) FROM rules WHERE priority = 1), (SELECT category FROM transactions WHERE id LIKE 'f%'), (SELECT value FROM settings WHERE key = 'owner_names');", -1, &st, null);
    defer _ = c.sqlite3_finalize(st.?);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(st.?));
    try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_column_int(st.?, 0));
    try std.testing.expectEqual(@as(c_int, 0), c.sqlite3_column_int(st.?, 1));
    const v = c.sqlite3_column_text(st.?, 2).?;
    try std.testing.expectEqualStrings("Max Mustermann", v[0..@intCast(c.sqlite3_column_bytes(st.?, 2))]);
}

test "uncategorised spending grouped by merchant, largest first; a tap sorts the group" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    var database = global_db.?;
    defer wimg_close();
    database.rememberOwner("Max Mustermann");
    try database.exec("INSERT INTO transactions (id, date_year, date_month, date_day, description, amount_cents, category) VALUES " ++
        "('a1aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 2026, 12, 2, 'Musterbaeck Filiale 3, Musterstadt DE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung', -450, 0)," ++
        "('a2aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 2026, 12, 1, 'Musterbaeck Filiale 7, Musterstadt DE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung', -300, 0)," ++
        "('b1bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', 2026, 12, 1, 'Mustermann Max End-to-End-Ref.: nicht angegeben', -35000, 0)," ++
        "('c1cccccccccccccccccccccccccccccc', 2026, 12, 1, 'Beispiel Erstattung', 2000, 0)," ++
        "('d1dddddddddddddddddddddddddddddd', 2026, 12, 1, 'Beispielladen, Musterstadt DE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung', -999, 7);");
    var buf: [4096]u8 = undefined;
    const n = (try database.uncategorizedGroupsJson(&buf, null, 0, 0, 0)).?;
    try std.testing.expectEqualStrings(
        "[{\"key\":\"id:b1bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"title\":\"Mustermann Max\",\"count\":1,\"total\":-350.00,\"id\":\"b1bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}," ++
            "{\"key\":\"MUSTERBAECK\",\"title\":\"Musterbaeck Filiale 3\",\"count\":2,\"total\":-7.50,\"id\":\"a1aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}]",
        buf[0..n],
    );
    // Only the period Übersicht shows: 2 Dec onwards has one Musterbaeck booking.
    const p = (try database.uncategorizedGroupsJson(&buf, null, 0, 20261202, 0)).?;
    try std.testing.expectEqualStrings("[{\"key\":\"MUSTERBAECK\",\"title\":\"Musterbaeck Filiale 3\",\"count\":1,\"total\":-4.50,\"id\":\"a1aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}]", buf[0..p]);
    // One tap on the group sorts both.
    _ = try database.setCategory("a1aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 32, 2);
    const m = (try database.uncategorizedGroupsJson(&buf, null, 0, 0, 0)).?;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..m], "MUSTERBAECK") == null);
}

test "seed: made-up data with the tour merchant first in Unkategorisiert" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    defer wimg_close();
    try std.testing.expectEqual(@as(i32, 0), wimg_seed_demo(20261209));
    const p = wimg_get_uncategorized("", 0, 20261201, 20261209) orelse return error.NoResult;
    defer wimg_free(p, 0);
    const len = std.mem.readInt(u32, p[0..4], .little);
    const json = p[4 .. 4 + len];
    // Largest first: the kiosk with its four bookings leads.
    const first = std.mem.indexOf(u8, json, "\"title\"") orelse return error.Empty;
    try std.testing.expect(std.mem.indexOf(u8, json[first..@min(json.len, first + 80)], "KIOSK AM BAHNHOF") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"count\":4") != null);
}

test "seed: the same day gives the same data" {
    var a: [128 * 1024]u8 = undefined;
    var b: [128 * 1024]u8 = undefined;
    var wa = std.Io.Writer.fixed(&a);
    var wb = std.Io.Writer.fixed(&b);
    try seedCsv(&wa, 20261209);
    try seedCsv(&wb, 20261209);
    try std.testing.expectEqualStrings(wa.buffered(), wb.buffered());
    // Nothing after today: every row's date (DD.MM.YYYY) is on or before it.
    var lines = std.mem.splitScalar(u8, wa.buffered(), '\n');
    _ = lines.next(); // header
    var rows: usize = 0;
    while (lines.next()) |line| {
        if (line.len < 11) continue;
        const d = try std.fmt.parseInt(u32, line[1..3], 10);
        const m = try std.fmt.parseInt(u32, line[4..6], 10);
        const y = try std.fmt.parseInt(u32, line[7..11], 10);
        try std.testing.expect(y * 10000 + m * 100 + d <= 20261209);
        rows += 1;
    }
    try std.testing.expect(rows > 60);
}

test "practice: real database, sync and bank all refused" {
    var tb: [64]u8 = undefined;
    const t = "/tmp/wimg-practice-root-XXXXXX";
    @memcpy(tb[0..t.len], t);
    tb[t.len] = 0;
    const dir = std.mem.sliceTo(practice_test_mkdtemp(@ptrCast(&tb)) orelse return error.Tmp, 0);
    try std.testing.expectEqual(@as(i32, 0), wimg_practice_begin(dir.ptr, @intCast(dir.len)));
    defer wimg_practice_end();
    try std.testing.expectEqual(@as(i32, 1), wimg_practice_active());
    // The real database (outside the folder) doesn't open.
    try std.testing.expectEqual(@as(i32, -1), wimg_init("/tmp/wimg-real-should-not-open.db"));
    // The practice database does.
    var pb: [96]u8 = undefined;
    const pdb = try std.fmt.bufPrint(pb[0..95], "{s}/wimg.db", .{dir});
    pb[pdb.len] = 0;
    try std.testing.expectEqual(@as(i32, 0), wimg_init(@ptrCast(&pb)));
    // Nothing leaves: sync and bank refuse.
    try std.testing.expect(wimg_get_changes(0) == null);
    try std.testing.expectEqual(@as(i32, -1), wimg_apply_changes("[]", 2));
    try std.testing.expect(wimg_derive_key("k", 1) == null);
    const conn = "{\"blz\":\"20041177\",\"user\":\"u\",\"pin\":\"p\"}";
    try std.testing.expect(wimg_fints_connect(conn, conn.len) == null);
    try std.testing.expect(wimg_fints_fetch("{}", 2) == null);
    try std.testing.expect(wimg_fints_send_tan("{}", 2) == null);
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
fn practice_test_mkdtemp(t: [*:0]u8) ?[*:0]u8 {
    return mkdtemp(t);
}

test "extractTouchdownToken keeps a structured token with colons whole" {
    var resp = fints_mod.ParsedResponse.init();
    resp.code_count = 1;
    @memcpy(resp.codes[0].code[0..4], "3040");
    const tok_in = "2026-11-16-12.30?:45.123";
    @memcpy(resp.codes[0].parameter[0..tok_in.len], tok_in);
    resp.codes[0].parameter_len = tok_in.len;
    resp.codes[0].text_len = 0;

    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings(tok_in, extractTouchdownToken(&resp, &out));
}

const TanAnswerBank = struct {
    var asked_statement: bool = false;
    var calls: u32 = 0;
    const mt940 = ":20:STARTUMS\r\n:25:20041177/1234567\r\n:28C:0\r\n:60F:C261201EUR100,00\r\n" ++
        ":61:2612050512D12,50NMSC\r\n:86:?00KARTENZAHLUNG?20SVWZ+BAECKER MUSTERMANN\r\n:62F:C261205EUR87,50\r\n-";
    const with_statement = "HNHBK:1:3+000000000000+300+DLG1+2'HIRMG:2:2+0010::Nachricht entgegengenommen.'" ++
        "HIRMS:3:2:4+0020::Auftrag ausgefuehrt.'HIKAZ:4:5:4+@" ++ std.fmt.comptimePrint("{d}", .{mt940.len}) ++ "@" ++ mt940 ++ "'HNHBS:5:1+2'";
    const ok = "HNHBK:1:3+000000000000+300+DLG1+3'HIRMG:2:2+0100::Dialog beendet.'HNHBS:3:1+3'";

    fn post(_: [*]const u8, _: u32, body: [*]const u8, body_len: u32, out: [*]u8, out_len: u32) callconv(.c) i32 {
        calls += 1;
        var req: [16384]u8 = undefined;
        const n = std.base64.standard.Decoder.calcSizeForSlice(body[0..body_len]) catch return -1;
        std.base64.standard.Decoder.decode(req[0..n], body[0..body_len]) catch return -1;
        if (std.mem.indexOf(u8, req[0..n], "HKKAZ:") != null or std.mem.indexOf(u8, req[0..n], "HKCAZ:") != null) asked_statement = true;
        // The first call is the TAN: it brings the statement along.
        const answer: []const u8 = if (calls == 1) with_statement else ok;
        const enc = std.base64.standard.Encoder;
        if (enc.calcSize(answer.len) > out_len) return -1;
        return @intCast(enc.encode(out[0..out_len], answer).len);
    }
};

test "a statement that came with the TAN answer is imported without asking again" {
    try std.testing.expectEqual(@as(i32, 0), wimg_init(":memory:"));
    defer wimg_close();
    fints_http_mod.setCallback(TanAnswerBank.post);
    TanAnswerBank.calls = 0;
    TanAnswerBank.asked_statement = false;

    // A dialog waiting for the TAN of a statement request.
    fints_session = fints_mod.FintsSession.init("20041177", "https://bank.example/fints", "kunde", "12345");
    @memcpy(fints_session.challenge_ref[0..4], "REF1");
    fints_session.challenge_ref_len = 4;
    fints_session.has_pending_tan = true;

    const tan_json = "{\"tan\":\"123456\"}";
    const r1 = wimg_fints_send_tan(tan_json.ptr, tan_json.len) orelse return error.SendTanFailed;
    const n1 = std.mem.readInt(u32, r1[0..4], .little);
    try std.testing.expect(std.mem.indexOf(u8, r1[4 .. 4 + n1], "\"ok\"") != null);
    wimg_free(r1, n1 + 4);

    const fetch_json = "{\"from\":\"2026-12-01\",\"to\":\"2026-12-10\",\"format\":\"mt940\"}";
    const r2 = wimg_fints_fetch(fetch_json.ptr, fetch_json.len) orelse return error.FetchFailed;
    const n2 = std.mem.readInt(u32, r2[0..4], .little);
    const out = r2[4 .. 4 + n2];
    try std.testing.expect(std.mem.indexOf(u8, out, "\"imported\":1") != null);
    wimg_free(r2, n2 + 4);
    // The bank was never asked for the statement a second time.
    try std.testing.expect(!TanAnswerBank.asked_statement);
}
