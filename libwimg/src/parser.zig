const std = @import("std");
const types = @import("types.zig");
const booking = @import("booking.zig");

const Transaction = types.Transaction;
const Date = types.Date;
const Category = types.Category;
const ImportResult = types.ImportResult;

pub const ParseError = error{
    InvalidDate,
    InvalidAmount,
    TooFewColumns,
    DescriptionTooLong,
};

pub const CsvFormat = enum(u8) {
    unknown = 0,
    comdirect = 1,
    trade_republic = 2,
    scalable_capital = 3,
    revolut = 4,
    n26 = 5,
    /// Any other bank: columns the user named once, saved per header line.
    custom = 6,

    pub fn name(self: CsvFormat) []const u8 {
        return switch (self) {
            .unknown => "unknown",
            .comdirect => "comdirect",
            .trade_republic => "trade_republic",
            .scalable_capital => "scalable_capital",
            .revolut => "revolut",
            .n26 => "n26",
            .custom => "custom",
        };
    }
};

/// Auto-detect CSV format from the first few lines.
pub fn detectCsvFormat(data: []const u8) CsvFormat {
    // Look at first 1KB for header clues
    const check_len = @min(data.len, 1024);
    const header = data[0..check_len];

    // Comdirect: its amount column is always "Umsatz in EUR". "Buchungstag"
    // alone is in other banks' exports too (Sparkasse).
    if (containsAscii(header, "Umsatz in EUR")) {
        return .comdirect;
    }

    // N26: "Booking Date","Value Date","Partner Name",…,"Amount (EUR)" (older:
    // "Date","Payee",…). German export: "Betrag (EUR)" next to the partner.
    // Legacy DKB also has "Betrag (EUR)" and "Verwendungszweck", so the partner
    // or payee column has to be there too.
    if ((containsAscii(header, "Amount (EUR)") or containsAscii(header, "Betrag (EUR)")) and
        (containsAscii(header, "Partner") or containsAscii(header, "\"Payee\"") or containsAscii(header, ",Payee,")))
    {
        return .n26;
    }

    // Revolut (personal account statement, "Excel" export that is CSV):
    // Type,Product,Started Date,Completed Date,Description,Amount,Fee,Currency,State,Balance
    if (containsAscii(header, "Started Date") or containsAscii(header, "Startdatum")) {
        return .revolut;
    }

    // Trade Republic: "Date","Type","Description" pattern (comma-separated)
    if (containsAscii(header, "\"Date\"") and containsAscii(header, "\"Type\"")) {
        return .trade_republic;
    }
    // Also: Date,Type,Description (unquoted)
    if (startsWithHeader(header, "Date,Type,")) {
        return .trade_republic;
    }

    // Scalable Capital: semicolons, "Datum" or "Buchungsdatum"
    if (containsAscii(header, "Buchungsdatum") and containsAscii(header, "Betrag")) {
        return .scalable_capital;
    }

    // Fallback: no header line, semicolons with dd.MM.yyyy → likely Comdirect.
    // A file with a header goes to the column mapping instead.
    if (containsSemicolon(header) and containsGermanDate(header) and findHeader(data) == null) {
        return .comdirect;
    }

    return .unknown;
}

/// Parse CSV, auto-detecting the format. Returns the detected format.
pub fn parseCsv(
    data: []const u8,
    out_txns: []Transaction,
    out_result: *ImportResult,
) CsvFormat {
    const format = detectCsvFormat(data);

    switch (format) {
        .comdirect => parseComdirectCsv(data, out_txns, out_result),
        .trade_republic => parseTradeRepublicCsv(data, out_txns, out_result),
        .scalable_capital => parseScalableCapitalCsv(data, out_txns, out_result),
        .revolut, .n26 => {
            var cursor = ParseCursor{ .format = format };
            parseCsvBatch(data, &cursor, out_txns, out_result);
        },
        .custom => unreachable, // never detected by content
        .unknown => {
            // A file with a header goes to the column step; only a headerless
            // one is tried as Comdirect, as before.
            if (findHeader(data) != null) {
                out_result.* = .{ .total_rows = 0, .imported = 0, .skipped_duplicates = 0, .errors = 0 };
            } else parseComdirectCsv(data, out_txns, out_result);
        },
    }

    return format;
}

// ============================================================
// Batch CSV Processing
// ============================================================

pub const ParseCursor = struct {
    byte_offset: usize = 0,
    format: CsvFormat = .unknown,
    header_found: bool = false,
    /// Revolut: where its columns are, read from the header line.
    revolut: RevolutCols = .{},
    /// N26 (from its header) and custom (saved by the user): the columns.
    mapping: Mapping = .{},
    /// Custom: the account the bookings go into.
    account: [64]u8 = undefined,
    account_len: u8 = 0,
    /// Lines read so far (custom: the header is at `mapping.header`).
    line_no: u32 = 0,

    pub fn accountSlice(self: *const ParseCursor) []const u8 {
        return self.account[0..self.account_len];
    }
};

/// Parse with a cursor already set up (a saved column mapping), else like
/// `parseCsv`. One batch: fills `out_txns` at most.
pub fn parseCsvWith(data: []const u8, cursor: *ParseCursor, out_txns: []Transaction, out_result: *ImportResult) CsvFormat {
    if (cursor.format == .custom) {
        parseCsvBatch(data, cursor, out_txns, out_result);
        return .custom;
    }
    return parseCsv(data, out_txns, out_result);
}

/// Parse CSV in batches. Caller loops until cursor.byte_offset >= data.len.
/// On each call, fills out_txns up to capacity, then saves position in cursor.
/// First call auto-detects format. Reuses the same buffer across iterations.
pub fn parseCsvBatch(
    data: []const u8,
    cursor: *ParseCursor,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    // Detect format on first call (a saved mapping comes set up already)
    if (cursor.byte_offset == 0 and cursor.format == .unknown) {
        cursor.format = detectCsvFormat(data);
    }

    switch (cursor.format) {
        .comdirect => parseComdirectBatch(data, cursor, out_txns, out_result),
        .trade_republic => parseTRBatch(data, cursor, out_txns, out_result),
        .scalable_capital => parseScalableBatch(data, cursor, out_txns, out_result),
        .revolut => parseRevolutBatch(data, cursor, out_txns, out_result),
        .n26, .custom => parseMappedBatch(data, cursor, out_txns, out_result),
        .unknown => if (findHeader(data) != null) {
            out_result.* = .{ .total_rows = 0, .imported = 0, .skipped_duplicates = 0, .errors = 0 };
            cursor.byte_offset = data.len;
        } else parseComdirectBatch(data, cursor, out_txns, out_result),
    }
}

fn parseComdirectBatch(
    data: []const u8,
    cursor: *ParseCursor,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{
        .total_rows = 0,
        .imported = 0,
        .skipped_duplicates = 0,
        .errors = 0,
    };

    var pos = cursor.byte_offset;
    var txn_idx: u32 = 0;

    while (pos < data.len) {
        const line_start = pos;
        while (pos < data.len and data[pos] != '\n') : (pos += 1) {}
        const line_end = pos;
        if (pos < data.len) pos += 1; // skip \n

        const line = std.mem.trimEnd(u8, data[line_start..line_end], "\r");
        if (line.len == 0) continue;
        if (!looksLikeDateStart(line)) continue;

        if (txn_idx >= out_txns.len) {
            // Buffer full — rewind to this line for next batch
            cursor.byte_offset = line_start;
            return;
        }

        out_result.total_rows += 1;

        if (parseComdirectLine(line)) |txn| {
            out_txns[txn_idx] = txn;
            txn_idx += 1;
            out_result.imported += 1;
        } else {
            out_result.errors += 1;
        }
    }

    cursor.byte_offset = data.len;
}

fn parseTRBatch(
    data: []const u8,
    cursor: *ParseCursor,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{
        .total_rows = 0,
        .imported = 0,
        .skipped_duplicates = 0,
        .errors = 0,
    };

    var pos = cursor.byte_offset;
    var txn_idx: u32 = 0;

    while (pos < data.len) {
        const line_start = pos;
        while (pos < data.len and data[pos] != '\n') : (pos += 1) {}
        const line_end = pos;
        if (pos < data.len) pos += 1;

        const line = std.mem.trimEnd(u8, data[line_start..line_end], "\r");
        if (line.len == 0) continue;

        // Skip header line (once)
        if (!cursor.header_found) {
            if (containsAscii(line, "Date") or containsAscii(line, "date")) {
                cursor.header_found = true;
                continue;
            }
            cursor.header_found = true;
        }

        if (txn_idx >= out_txns.len) {
            cursor.byte_offset = line_start;
            return;
        }

        out_result.total_rows += 1;

        if (parseTradeRepublicLine(line)) |txn| {
            out_txns[txn_idx] = txn;
            txn_idx += 1;
            out_result.imported += 1;
        } else {
            out_result.errors += 1;
        }
    }

    cursor.byte_offset = data.len;
}

fn parseScalableBatch(
    data: []const u8,
    cursor: *ParseCursor,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{
        .total_rows = 0,
        .imported = 0,
        .skipped_duplicates = 0,
        .errors = 0,
    };

    var pos = cursor.byte_offset;
    var txn_idx: u32 = 0;

    while (pos < data.len) {
        const line_start = pos;
        while (pos < data.len and data[pos] != '\n') : (pos += 1) {}
        const line_end = pos;
        if (pos < data.len) pos += 1;

        const line = std.mem.trimEnd(u8, data[line_start..line_end], "\r");
        if (line.len == 0) continue;

        if (!cursor.header_found) {
            if (containsAscii(line, "Buchungsdatum") or containsAscii(line, "Datum") or containsAscii(line, "Date")) {
                cursor.header_found = true;
                continue;
            }
            cursor.header_found = true;
        }

        if (txn_idx >= out_txns.len) {
            cursor.byte_offset = line_start;
            return;
        }

        out_result.total_rows += 1;

        if (parseScalableLine(line)) |txn| {
            out_txns[txn_idx] = txn;
            txn_idx += 1;
            out_result.imported += 1;
        } else {
            out_result.errors += 1;
        }
    }

    cursor.byte_offset = data.len;
}

// ============================================================
// Comdirect Parser
// ============================================================

/// Parse a Comdirect CSV export.
/// Format: semicolon-delimited, ISO-8859-1 encoded, dd.MM.yyyy dates,
/// German number format (1.234,56).
pub fn parseComdirectCsv(
    data: []const u8,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{
        .total_rows = 0,
        .imported = 0,
        .skipped_duplicates = 0,
        .errors = 0,
    };

    var line_iter = splitLines(data);
    var txn_idx: u32 = 0;

    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        // Skip header/metadata lines — a transaction line starts with a date dd.MM.yyyy
        if (!looksLikeDateStart(line)) continue;

        out_result.total_rows += 1;

        if (txn_idx >= out_txns.len) {
            out_result.skipped_full += 1;
            continue;
        }

        if (parseComdirectLine(line)) |txn| {
            out_txns[txn_idx] = txn;
            txn_idx += 1;
            out_result.imported += 1;
        } else {
            out_result.errors += 1;
        }
    }
}

fn parseComdirectLine(line: []const u8) ?Transaction {
    var cols: [10][]const u8 = undefined;
    const col_count = splitCsvFields(line, ';', &cols);

    if (col_count < 5) return null;

    const date = parseGermanDate(trim(cols[0])) orelse return null;
    const description_raw = trim(cols[3]);
    const amount_str = trim(cols[4]);
    const amount = parseGermanAmount(amount_str) orelse return null;

    var txn: Transaction = undefined;
    txn.date = date;
    txn.amount_cents = amount;
    txn.currency = "EUR".*;
    txn.category = .uncategorized;
    setAccount(&txn, "comdirect");

    txn.description_len = @intCast(toUtf8(&txn.description, description_raw));

    txn.id = computeHash(date, description_raw, amount, txn.accountSlice());
    return txn;
}

// ============================================================
// Trade Republic Parser
// ============================================================

/// Parse a Trade Republic CSV export.
/// Format: comma-delimited, UTF-8, YYYY-MM-DD dates, English decimal format.
/// Columns: Date,Type,Description,Amount (may vary)
fn parseTradeRepublicCsv(
    data: []const u8,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{
        .total_rows = 0,
        .imported = 0,
        .skipped_duplicates = 0,
        .errors = 0,
    };

    var line_iter = splitLines(data);
    var txn_idx: u32 = 0;
    var header_skipped = false;

    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        // Skip header line
        if (!header_skipped) {
            if (containsAscii(line, "Date") or containsAscii(line, "date")) {
                header_skipped = true;
                continue;
            }
            header_skipped = true;
        }

        out_result.total_rows += 1;

        if (txn_idx >= out_txns.len) {
            out_result.skipped_full += 1;
            continue;
        }

        if (parseTradeRepublicLine(line)) |txn| {
            out_txns[txn_idx] = txn;
            txn_idx += 1;
            out_result.imported += 1;
        } else {
            out_result.errors += 1;
        }
    }
}

fn parseTradeRepublicLine(line: []const u8) ?Transaction {
    // CSV with possible quoted fields — simple comma split (no embedded commas in fields expected)
    var cols: [10][]const u8 = undefined;
    var col_count: usize = 0;

    var col_iter = std.mem.splitScalar(u8, line, ',');
    while (col_iter.next()) |col| {
        if (col_count >= 10) break;
        cols[col_count] = stripQuotes(trim(col));
        col_count += 1;
    }

    // Need at least: Date, Type, Description, Amount
    if (col_count < 4) return null;

    const date = parseIsoDate(cols[0]) orelse return null;
    // cols[1] = type (e.g., "Purchase", "Dividend", "Deposit")
    const description_raw = cols[2];
    const amount = parseEnglishAmount(cols[3]) orelse return null;

    var txn: Transaction = undefined;
    txn.date = date;
    txn.amount_cents = amount;
    txn.currency = "EUR".*;
    txn.category = .uncategorized;
    setAccount(&txn, "trade_republic");

    txn.description_len = @intCast(toUtf8(&txn.description, description_raw));

    txn.id = computeHash(date, description_raw, amount, txn.accountSlice());
    return txn;
}

// ============================================================
// Revolut Parser
// ============================================================

/// Column positions in a Revolut statement, found by name in the header so the
/// German export (Startdatum, Betrag, …) works like the English one. The
/// defaults are the English order.
pub const RevolutCols = struct {
    sep: u8 = ',',
    product: u8 = 1,
    started: u8 = 2,
    desc: u8 = 4,
    amount: u8 = 5,
    fee: u8 = 6,
    currency: u8 = 7,
    state: u8 = 8,
};

fn revolutHeader(line: []const u8) RevolutCols {
    var cols = RevolutCols{};
    cols.sep = if (std.mem.indexOfScalar(u8, line, ';') != null) ';' else ',';
    var fields: [10][]const u8 = undefined;
    const n = splitCsvFields(line, cols.sep, &fields);
    for (fields[0..n], 0..) |raw, i| {
        const f = trim(raw);
        const idx: u8 = @intCast(i);
        if (eqAny(f, &.{ "Product", "Produkt" })) cols.product = idx;
        if (eqAny(f, &.{ "Started Date", "Startdatum", "Beginndatum" })) cols.started = idx;
        if (eqAny(f, &.{ "Description", "Beschreibung" })) cols.desc = idx;
        if (eqAny(f, &.{ "Amount", "Betrag" })) cols.amount = idx;
        if (eqAny(f, &.{ "Fee", "Gebühr", "Gebuehr" })) cols.fee = idx;
        if (eqAny(f, &.{ "Currency", "Währung", "Waehrung" })) cols.currency = idx;
        if (eqAny(f, &.{ "State", "Status" })) cols.state = idx;
    }
    return cols;
}

fn eqAny(s: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(s, n)) return true;
    return false;
}

const RevolutRow = union(enum) { txn: Transaction, skip, bad };

/// One row. Skipped, not counted as errors: anything not completed (PENDING,
/// REVERTED, DECLINED), Savings pockets (their moves mirror the current
/// account) and other currencies (wimg sums in euros). The date is when it was
/// paid ("Started Date"); the completed date can be days later. Fee included.
fn parseRevolutLine(line: []const u8, cols: RevolutCols) RevolutRow {
    var f: [10][]const u8 = undefined;
    const n = splitCsvFields(line, cols.sep, &f);
    const need = @max(@max(cols.started, cols.amount), @max(cols.desc, cols.currency));
    if (n <= need) return .bad;
    if (cols.state < n) {
        const st = trim(f[cols.state]);
        if (!eqAny(st, &.{ "COMPLETED", "ABGESCHLOSSEN" })) return .skip;
    }
    if (cols.product < n) {
        const pr = trim(f[cols.product]);
        if (pr.len > 0 and !eqAny(pr, &.{ "Current", "Aktuell", "Girokonto" })) return .skip;
    }
    if (!std.mem.eql(u8, trim(f[cols.currency]), "EUR")) return .skip;

    const date = parseIsoDate(trim(f[cols.started])) orelse return .bad;
    const amount = revolutAmount(trim(f[cols.amount])) orelse return .bad;
    const fee = if (cols.fee < n) revolutAmount(trim(f[cols.fee])) orelse 0 else 0;
    const total = amount - fee;
    const desc = trim(f[cols.desc]);

    var txn: Transaction = undefined;
    txn.date = date;
    txn.amount_cents = total;
    txn.currency = "EUR".*;
    txn.category = .uncategorized;
    setAccount(&txn, "revolut");
    txn.description_len = @intCast(toUtf8(&txn.description, desc));
    txn.id = computeHash(date, desc, total, txn.accountSlice());
    return .{ .txn = txn };
}

/// "-12.50" (English export) or "-12,50" (German).
fn revolutAmount(s: []const u8) ?i64 {
    if (std.mem.indexOfScalar(u8, s, ',') != null and std.mem.indexOfScalar(u8, s, '.') == null) return parseGermanAmount(s);
    return parseEnglishAmount(s);
}

fn parseRevolutBatch(
    data: []const u8,
    cursor: *ParseCursor,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{ .total_rows = 0, .imported = 0, .skipped_duplicates = 0, .errors = 0 };
    var pos = cursor.byte_offset;
    var txn_idx: u32 = 0;
    while (pos < data.len) {
        const line_start = pos;
        while (pos < data.len and data[pos] != '\n') : (pos += 1) {}
        const line_end = pos;
        if (pos < data.len) pos += 1;
        const line = std.mem.trimEnd(u8, data[line_start..line_end], "\r");
        if (line.len == 0) continue;
        if (!cursor.header_found) {
            cursor.revolut = revolutHeader(line);
            cursor.header_found = true;
            continue;
        }
        if (txn_idx >= out_txns.len) {
            cursor.byte_offset = line_start;
            return;
        }
        out_result.total_rows += 1;
        switch (parseRevolutLine(line, cursor.revolut)) {
            .txn => |t| {
                out_txns[txn_idx] = t;
                txn_idx += 1;
                out_result.imported += 1;
            },
            .skip => {},
            .bad => out_result.errors += 1,
        }
    }
    cursor.byte_offset = data.len;
}

// ============================================================
// Mapped CSV: N26 and any other bank
// ============================================================

/// Most columns a mapped CSV may have (Sparkasse: 17).
pub const max_cols = 32;

/// Where the columns are: found by name in N26's header, or told once by the
/// user for a bank wimg has no parser for (saved per header line, see
/// `headerKey`). Lines before `header` are the bank's own notes.
pub const Mapping = struct {
    sep: u8 = ',',
    header: u32 = 0,
    date: u8 = 0,
    amount: u8 = 1,
    text: u8 = 2,
    /// Payer or payee, put in front of the text ("NAME · text").
    name: u8 = none,

    pub const none: u8 = 255;
};

/// Split a line into at most `out.len` fields; quoted fields may hold the separator.
pub fn splitFields(line: []const u8, sep: u8, out: [][]const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (pos <= line.len and count < out.len) {
        if (pos < line.len and line[pos] == '"') {
            const start = pos + 1;
            pos += 1;
            while (pos < line.len) {
                if (line[pos] == '"') {
                    if (pos + 1 < line.len and line[pos + 1] == '"') pos += 2 else break;
                } else pos += 1;
            }
            out[count] = line[start..pos];
            count += 1;
            if (pos < line.len) pos += 1; // closing quote
            while (pos < line.len and line[pos] != sep) : (pos += 1) {}
            if (pos >= line.len) break;
            pos += 1;
        } else {
            const start = pos;
            while (pos < line.len and line[pos] != sep) : (pos += 1) {}
            out[count] = line[start..pos];
            count += 1;
            if (pos >= line.len) break;
            pos += 1;
        }
    }
    return count;
}

/// The header line of a CSV: the first line with at least three fields whose
/// next line has as many fields and a date in one of them. Null when there is
/// none (no header, or not a CSV).
pub const Header = struct { sep: u8, line: u32, fields: u8, start: usize, end: usize };

pub fn findHeader(data: []const u8) ?Header {
    var best: ?Header = null;
    for ([_]u8{ ';', ',', '\t' }) |sep| {
        var pos: usize = 0;
        var line_no: u32 = 0;
        var prev: ?Header = null;
        while (pos < data.len and line_no < 60) : (line_no += 1) {
            const start = pos;
            while (pos < data.len and data[pos] != '\n') : (pos += 1) {}
            const end = pos;
            if (pos < data.len) pos += 1;
            const line = lineAt(data, start, end);
            if (line.len == 0) continue;
            var f: [max_cols][]const u8 = undefined;
            var n = splitFields(line, sep, &f);
            // A trailing separator ("…;-54,00;") is no extra column.
            while (n > 0 and trim(f[n - 1]).len == 0) n -= 1;
            if (prev) |h| {
                if (n == h.fields and rowHasDate(f[0..n])) {
                    if (best == null or h.line < best.?.line or (h.line == best.?.line and h.fields > best.?.fields)) best = h;
                    break;
                }
            }
            prev = if (n >= 3 and !rowHasDate(f[0..n])) .{ .sep = sep, .line = line_no, .fields = @intCast(n), .start = start, .end = end } else null;
        }
    }
    return best;
}

fn lineAt(data: []const u8, start: usize, end: usize) []const u8 {
    var line = std.mem.trimEnd(u8, data[start..end], "\r");
    if (start == 0 and std.mem.startsWith(u8, line, "\xef\xbb\xbf")) line = line[3..];
    return line;
}

fn rowHasDate(fields: []const []const u8) bool {
    for (fields) |f| if (parseAnyDate(trim(f)) != null) return true;
    return false;
}

/// The settings key a mapping is saved under: the header line, hashed.
pub fn headerKey(data: []const u8, h: Header, out: *[25]u8) []const u8 {
    const line = lineAt(data, h.start, h.end);
    const v = std.hash.Fnv1a_64.hash(line);
    return std.fmt.bufPrint(out, "csv_map.{x:0>16}", .{v}) catch unreachable;
}

/// "1|semicolon|3|0|4|2|-|Sparkasse": version, separator, header line, date,
/// amount, text, name (or -), account (the rest, may hold anything).
pub fn encodeMapping(m: Mapping, account: []const u8, out: []u8) ?[]const u8 {
    const sep_name = switch (m.sep) {
        ';' => "semicolon",
        '\t' => "tab",
        else => "comma",
    };
    var name_buf: [4]u8 = undefined;
    const name = if (m.name == Mapping.none) "-" else std.fmt.bufPrint(&name_buf, "{d}", .{m.name}) catch return null;
    return std.fmt.bufPrint(out, "1|{s}|{d}|{d}|{d}|{d}|{s}|{s}", .{ sep_name, m.header, m.date, m.amount, m.text, name, account }) catch null;
}

pub fn decodeMapping(s: []const u8, cursor: *ParseCursor) bool {
    var it = std.mem.splitScalar(u8, s, '|');
    if (!std.mem.eql(u8, it.next() orelse return false, "1")) return false;
    const sep_name = it.next() orelse return false;
    var m = Mapping{ .sep = if (std.mem.eql(u8, sep_name, "semicolon")) ';' else if (std.mem.eql(u8, sep_name, "tab")) '\t' else ',' };
    m.header = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    m.date = std.fmt.parseInt(u8, it.next() orelse return false, 10) catch return false;
    m.amount = std.fmt.parseInt(u8, it.next() orelse return false, 10) catch return false;
    m.text = std.fmt.parseInt(u8, it.next() orelse return false, 10) catch return false;
    const name = it.next() orelse return false;
    m.name = if (std.mem.eql(u8, name, "-")) Mapping.none else std.fmt.parseInt(u8, name, 10) catch return false;
    if (m.date >= max_cols or m.amount >= max_cols or m.text >= max_cols or (m.name != Mapping.none and m.name >= max_cols)) return false;
    const account = it.rest();
    if (account.len == 0) return false;
    cursor.* = .{ .format = .custom, .mapping = m };
    const n: u8 = @intCast(@min(account.len, cursor.account.len));
    @memcpy(cursor.account[0..n], account[0..n]);
    cursor.account_len = n;
    return true;
}

/// N26's columns, by name (English and German export, old and new layout).
fn n26Header(line: []const u8) Mapping {
    var m = Mapping{ .sep = if (std.mem.indexOfScalar(u8, line, ';') != null) ';' else ',' };
    var f: [max_cols][]const u8 = undefined;
    const n = splitFields(line, m.sep, &f);
    for (f[0..n], 0..) |raw, i| {
        const h = trim(raw);
        const idx: u8 = @intCast(i);
        if (eqAny(h, &.{ "Booking Date", "Date", "Buchungsdatum", "Datum" })) m.date = idx;
        if (eqAny(h, &.{ "Amount (EUR)", "Betrag (EUR)" })) m.amount = idx;
        if (eqAny(h, &.{ "Payment Reference", "Verwendungszweck" })) m.text = idx;
        if (eqAny(h, &.{ "Partner Name", "Payee", "Empfänger", "Name des Partners", "Partnername" })) m.name = idx;
    }
    return m;
}

/// A first guess for a CSV wimg doesn't know, shown to the user to correct:
/// by the header's names, else by what the first rows look like.
pub fn guessMapping(data: []const u8, h: Header) Mapping {
    var m = Mapping{ .sep = h.sep, .header = h.line, .date = Mapping.none, .amount = Mapping.none, .text = Mapping.none };
    var f: [max_cols][]const u8 = undefined;
    const n = splitFields(lineAt(data, h.start, h.end), h.sep, &f);
    var names: [max_cols][]const u8 = undefined;
    for (f[0..n], 0..) |raw, i| names[i] = trim(raw);

    // Rows after the header, to check the columns' contents.
    var rows: [5][max_cols][]const u8 = undefined;
    var row_n: [5]usize = undefined;
    var nrows: usize = 0;
    var pos = if (h.end < data.len) h.end + 1 else data.len;
    while (pos < data.len and nrows < rows.len) {
        const start = pos;
        while (pos < data.len and data[pos] != '\n') : (pos += 1) {}
        const line = lineAt(data, start, pos);
        if (pos < data.len) pos += 1;
        if (line.len == 0) continue;
        row_n[nrows] = splitFields(line, h.sep, &rows[nrows]);
        if (row_n[nrows] == n) nrows += 1;
    }
    const Probe = struct {
        fn all(r: []const [max_cols][]const u8, cnt: []const usize, col: usize, comptime what: enum { date, amount }) bool {
            if (r.len == 0) return false;
            for (r, cnt) |row, c| {
                if (col >= c) return false;
                const v = trim(row[col]);
                const ok = switch (what) {
                    .date => parseAnyDate(v) != null,
                    .amount => v.len > 0 and parseAnyAmount(v) != null and parseAnyDate(v) == null,
                };
                if (!ok) return false;
            }
            return true;
        }
    };
    const rs = rows[0..nrows];
    const cs = row_n[0..nrows];

    // By name first, checked against the rows.
    for (names[0..n], 0..) |nm, i| {
        const idx: u8 = @intCast(i);
        if (m.date == Mapping.none and nameHas(nm, &.{ "buchungstag", "buchungsdatum", "booking date", "datum", "date" }) and
            !nameHas(nm, &.{ "valuta", "wert", "value" }) and Probe.all(rs, cs, i, .date)) m.date = idx;
        if (m.amount == Mapping.none and nameHas(nm, &.{ "betrag", "amount", "umsatz", "summe" }) and
            !nameHas(nm, &.{ "original", "fremd", "foreign" }) and Probe.all(rs, cs, i, .amount)) m.amount = idx;
        if (m.name == Mapping.none and nameHas(nm, &.{ "empfänger", "empfaenger", "auftraggeber", "begünstigter", "beguenstigter", "payee", "partner", "name", "counterparty" }) and
            !nameHas(nm, &.{ "konto", "account", "iban" })) m.name = idx;
    }
    // Text: the best-named column ("Verwendungszweck" says more than
    // "Buchungstext", which is only LASTSCHRIFT or GUTSCHRIFT).
    for ([_][]const u8{ "verwendungszweck", "description", "beschreibung", "reference", "buchungstext", "text", "details", "memo" }) |word| {
        if (m.text != Mapping.none) break;
        for (names[0..n], 0..) |nm, i| {
            if (i != m.name and std.ascii.findIgnoreCase(nm, word) != null) {
                m.text = @intCast(i);
                break;
            }
        }
    }
    // Else by content: the first column with dates, the first with amounts.
    for (0..n) |i| {
        if (m.date == Mapping.none and Probe.all(rs, cs, i, .date)) m.date = @intCast(i);
    }
    for (0..n) |i| {
        if (m.amount == Mapping.none and i != m.date and Probe.all(rs, cs, i, .amount)) m.amount = @intCast(i);
    }
    // Text: the longest column left.
    if (m.text == Mapping.none) {
        var best_len: usize = 0;
        for (0..n) |i| {
            if (i == m.date or i == m.amount or i == m.name) continue;
            var total: usize = 0;
            for (rs, cs) |row, c| if (i < c) {
                total += trim(row[i]).len;
            };
            if (total > best_len) {
                best_len = total;
                m.text = @intCast(i);
            }
        }
    }
    if (m.name == m.text) m.name = Mapping.none;
    if (m.date == Mapping.none) m.date = 0;
    if (m.amount == Mapping.none) m.amount = 0;
    if (m.text == Mapping.none) m.text = 0;
    return m;
}

fn nameHas(name: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.findIgnoreCase(name, w) != null) return true;
    return false;
}

/// "31.12.2026", "31.12.26", "2026-12-31" (also with a time after it), "31/12/2026".
pub fn parseAnyDate(s: []const u8) ?Date {
    const v = stripQuotes(trim(s));
    if (parseGermanDate(v)) |d| return d;
    if (parseIsoDate(v)) |d| return d;
    if (v.len >= 8 and (v.len == 8 or v[8] == ' ') and v[2] == '.' and v[5] == '.') {
        const day = parseTwoDigit(v[0..2]) orelse return null;
        const month = parseTwoDigit(v[3..5]) orelse return null;
        const yy = parseTwoDigit(v[6..8]) orelse return null;
        if (month < 1 or month > 12 or day < 1 or day > 31) return null;
        return Date{ .year = 2000 + @as(u16, yy), .month = month, .day = day };
    }
    if (v.len >= 10 and v[2] == '/' and v[5] == '/') {
        const day = parseTwoDigit(v[0..2]) orelse return null;
        const month = parseTwoDigit(v[3..5]) orelse return null;
        const year = parseFourDigit(v[6..10]) orelse return null;
        if (month < 1 or month > 12 or day < 1 or day > 31) return null;
        return Date{ .year = year, .month = month, .day = day };
    }
    return null;
}

/// "-1.234,56", "-1,234.56", "12,50 €", "EUR -3.10", "12,50-" (minus behind).
pub fn parseAnyAmount(s: []const u8) ?i64 {
    var buf: [48]u8 = undefined;
    var n: usize = 0;
    var minus_behind = false;
    const v = stripQuotes(trim(s));
    var i: usize = 0;
    while (i < v.len) : (i += 1) {
        const ch = v[i];
        if ((ch >= '0' and ch <= '9') or ch == '.' or ch == ',' or ch == '+') {
            if (n >= buf.len) return null;
            buf[n] = ch;
            n += 1;
        } else if (ch == '-') {
            if (n == 0) {
                buf[0] = '-';
                n = 1;
            } else minus_behind = true;
        } else if (ch == ' ' or ch == '\'') {
            // spaces, thousands apostrophe
        } else if (std.ascii.isAlphabetic(ch)) {
            // Only the currency: "EUR". Other letters make it text ("REWE 2026").
            if (i + 3 > v.len or !std.ascii.eqlIgnoreCase(v[i .. i + 3], "EUR")) return null;
            i += 2;
        } else if (std.mem.startsWith(u8, v[i..], "\xe2\x82\xac")) {
            i += 2; // €
        } else if (std.mem.startsWith(u8, v[i..], "\xc2\xa0")) {
            i += 1; // no-break space
        } else return null;
    }
    const num = buf[0..n];
    var digits: usize = 0;
    for (num) |ch| if (ch >= '0' and ch <= '9') {
        digits += 1;
    };
    // No digits, or more than any amount has (an IBAN, a reference number).
    if (digits == 0 or digits > 13) return null;
    const comma = std.mem.lastIndexOfScalar(u8, num, ',');
    const dot = std.mem.lastIndexOfScalar(u8, num, '.');
    var german = comma != null and (dot == null or comma.? > dot.?);
    // One separator with three digits after it is a thousands separator
    // ("1.234", "1,234"): bank amounts never have three decimals.
    const only: ?usize = if (comma != null and dot == null and std.mem.count(u8, num, ",") == 1) comma else if (dot != null and comma == null and std.mem.count(u8, num, ".") == 1) dot else null;
    if (only) |at| if (num.len - at - 1 == 3) {
        german = num[at] == '.';
    };
    var cents = (if (german) parseGermanAmount(num) else parseEnglishAmount(num)) orelse return null;
    if (minus_behind and cents > 0) cents = -cents;
    return cents;
}

const MappedRow = union(enum) { txn: Transaction, skip, bad };

fn parseMappedLine(line: []const u8, m: Mapping, account: []const u8) MappedRow {
    var f: [max_cols][]const u8 = undefined;
    const n = splitFields(line, m.sep, &f);
    var need = @max(m.date, @max(m.amount, m.text));
    if (m.name != Mapping.none) need = @max(need, m.name);
    // A summary or footer line ("Kontostand", "Summe") is shorter: not a booking.
    if (n <= need) return .skip;
    const date = parseAnyDate(f[m.date]) orelse return .bad;
    const amount = parseAnyAmount(f[m.amount]) orelse return .bad;
    // N26 writes "-" for an empty reference.
    const raw_text = trim(f[m.text]);
    const text = if (std.mem.eql(u8, raw_text, "-")) "" else raw_text;
    const name = if (m.name != Mapping.none) trim(f[m.name]) else "";
    var buf: [256]u8 = undefined;
    const desc = if (text.len == 0) name else booking.withName(name, text, &buf);

    var txn: Transaction = undefined;
    txn.date = date;
    txn.amount_cents = amount;
    txn.currency = "EUR".*;
    txn.category = .uncategorized;
    setAccount(&txn, account);
    txn.description_len = @intCast(toUtf8(&txn.description, desc));
    txn.id = computeHash(date, desc, amount, txn.accountSlice());
    return .{ .txn = txn };
}

fn parseMappedBatch(
    data: []const u8,
    cursor: *ParseCursor,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{ .total_rows = 0, .imported = 0, .skipped_duplicates = 0, .errors = 0 };
    var pos = cursor.byte_offset;
    var txn_idx: u32 = 0;
    while (pos < data.len) {
        const line_start = pos;
        while (pos < data.len and data[pos] != '\n') : (pos += 1) {}
        const line_end = pos;
        if (pos < data.len) pos += 1;
        const line = lineAt(data, line_start, line_end);
        const line_no = cursor.line_no;
        if (txn_idx >= out_txns.len) {
            cursor.byte_offset = line_start;
            return;
        }
        cursor.line_no += 1;
        if (line.len == 0) continue;
        if (cursor.format == .n26 and !cursor.header_found) {
            // The header wherever it is (a bank may put notes above it).
            cursor.header_found = true;
            if (findHeader(data)) |h| {
                cursor.mapping = n26Header(lineAt(data, h.start, h.end));
                cursor.mapping.header = h.line;
            } else {
                cursor.mapping = n26Header(line);
                cursor.mapping.header = line_no;
            }
        }
        if (line_no <= cursor.mapping.header) continue;
        out_result.total_rows += 1;
        const account = if (cursor.format == .custom) cursor.accountSlice() else "n26";
        switch (parseMappedLine(line, cursor.mapping, account)) {
            .txn => |t| {
                out_txns[txn_idx] = t;
                txn_idx += 1;
                out_result.imported += 1;
            },
            .skip => out_result.total_rows -= 1,
            .bad => out_result.errors += 1,
        }
    }
    cursor.byte_offset = data.len;
}

// ============================================================
// Scalable Capital Parser
// ============================================================

/// Parse a Scalable Capital CSV export.
/// Format: semicolon-delimited, UTF-8, dd.MM.yyyy or YYYY-MM-DD dates.
fn parseScalableCapitalCsv(
    data: []const u8,
    out_txns: []Transaction,
    out_result: *ImportResult,
) void {
    out_result.* = .{
        .total_rows = 0,
        .imported = 0,
        .skipped_duplicates = 0,
        .errors = 0,
    };

    var line_iter = splitLines(data);
    var txn_idx: u32 = 0;
    var header_skipped = false;

    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        if (!header_skipped) {
            if (containsAscii(line, "Buchungsdatum") or containsAscii(line, "Datum") or containsAscii(line, "Date")) {
                header_skipped = true;
                continue;
            }
            header_skipped = true;
        }

        out_result.total_rows += 1;

        if (txn_idx >= out_txns.len) {
            out_result.skipped_full += 1;
            continue;
        }

        if (parseScalableLine(line)) |txn| {
            out_txns[txn_idx] = txn;
            txn_idx += 1;
            out_result.imported += 1;
        } else {
            out_result.errors += 1;
        }
    }
}

fn parseScalableLine(line: []const u8) ?Transaction {
    var cols: [10][]const u8 = undefined;
    const col_count = splitCsvFields(line, ';', &cols);

    // stripQuotes on each field (splitCsvFields already strips outer quotes for quoted fields,
    // but unquoted fields may still have quotes in raw Scalable exports)
    for (cols[0..col_count]) |*col| {
        col.* = stripQuotes(trim(col.*));
    }

    // Need at least: Buchungsdatum, Beschreibung/Typ, Betrag
    if (col_count < 3) return null;

    // Try ISO date first, then German date
    const date = parseIsoDate(cols[0]) orelse parseGermanDate(cols[0]) orelse return null;

    // Description is typically in column 1 or 2
    const description_raw = if (col_count >= 4) cols[2] else cols[1];
    // Amount is the last meaningful column
    const amount_str = if (col_count >= 4) cols[3] else cols[2];
    const amount = parseGermanAmount(amount_str) orelse parseEnglishAmount(amount_str) orelse return null;

    var txn: Transaction = undefined;
    txn.date = date;
    txn.amount_cents = amount;
    txn.currency = "EUR".*;
    txn.category = .uncategorized;
    setAccount(&txn, "scalable_capital");

    txn.description_len = @intCast(toUtf8(&txn.description, description_raw));

    txn.id = computeHash(date, description_raw, amount, txn.accountSlice());
    return txn;
}

// ============================================================
// Date Parsers
// ============================================================

/// Parse "dd.MM.yyyy" into a Date struct.
fn parseGermanDate(s: []const u8) ?Date {
    const clean = stripQuotes(s);
    if (clean.len < 10) return null;

    const day = parseTwoDigit(clean[0..2]) orelse return null;
    if (clean[2] != '.') return null;
    const month = parseTwoDigit(clean[3..5]) orelse return null;
    if (clean[5] != '.') return null;
    const year = parseFourDigit(clean[6..10]) orelse return null;

    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    return Date{ .year = year, .month = month, .day = day };
}

/// Parse "YYYY-MM-DD" into a Date struct.
fn parseIsoDate(s: []const u8) ?Date {
    const clean = stripQuotes(s);
    if (clean.len < 10) return null;

    const year = parseFourDigit(clean[0..4]) orelse return null;
    if (clean[4] != '-') return null;
    const month = parseTwoDigit(clean[5..7]) orelse return null;
    if (clean[7] != '-') return null;
    const day = parseTwoDigit(clean[8..10]) orelse return null;

    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    return Date{ .year = year, .month = month, .day = day };
}

// ============================================================
// Amount Parsers
// ============================================================

/// Parse German-format amount: "1.234,56" or "-1.234,56"
fn parseGermanAmount(s: []const u8) ?i64 {
    const clean = stripQuotes(s);
    if (clean.len == 0) return null;

    var negative = false;
    var start: usize = 0;
    if (clean[0] == '-') {
        negative = true;
        start = 1;
    } else if (clean[0] == '+') {
        start = 1;
    }

    var whole: i64 = 0;
    var frac: i64 = 0;
    var in_frac = false;
    var frac_digits: u8 = 0;

    for (clean[start..]) |ch| {
        if (ch == '.') {
            continue; // Thousands separator
        } else if (ch == ',') {
            in_frac = true;
            continue;
        } else if (ch >= '0' and ch <= '9') {
            if (in_frac) {
                if (frac_digits < 2) {
                    frac = frac * 10 + (ch - '0');
                    frac_digits += 1;
                }
            } else {
                whole = whole * 10 + (ch - '0');
            }
        } else if (ch == ' ' or ch == '"') {
            continue;
        } else {
            return null;
        }
    }

    if (frac_digits == 1) frac *= 10;

    var cents = whole * 100 + frac;
    if (negative) cents = -cents;
    return cents;
}

/// Parse English-format amount: "1234.56" or "-1234.56"
fn parseEnglishAmount(s: []const u8) ?i64 {
    const clean = stripQuotes(trim(s));
    if (clean.len == 0) return null;

    var negative = false;
    var start: usize = 0;
    if (clean[0] == '-') {
        negative = true;
        start = 1;
    } else if (clean[0] == '+') {
        start = 1;
    }

    var whole: i64 = 0;
    var frac: i64 = 0;
    var in_frac = false;
    var frac_digits: u8 = 0;

    for (clean[start..]) |ch| {
        if (ch == ',') {
            continue; // Thousands separator in English format
        } else if (ch == '.') {
            in_frac = true;
            continue;
        } else if (ch >= '0' and ch <= '9') {
            if (in_frac) {
                if (frac_digits < 2) {
                    frac = frac * 10 + (ch - '0');
                    frac_digits += 1;
                }
            } else {
                whole = whole * 10 + (ch - '0');
            }
        } else if (ch == ' ' or ch == '"') {
            continue;
        } else {
            return null;
        }
    }

    if (frac_digits == 1) frac *= 10;

    var cents = whole * 100 + frac;
    if (negative) cents = -cents;
    return cents;
}

// ============================================================
// Hash + Helpers
// ============================================================

/// Writes [src] into [dst] as UTF-8 and returns the length. Valid UTF-8 is
/// copied (cut only at a character boundary); anything else is ISO-8859-1,
/// which FinTS and the Comdirect CSV deliver, and each byte becomes its code
/// point. Transaction ids are hashed from the raw bytes, not from this, so the
/// conversion never changes an id.
/// Control bytes (form feed, NUL, ...) shown as a space; tab and newlines stay.
fn visible(c: u8) u8 {
    return if (c < 0x20 and c != '\t' and c != '\n' and c != '\r') ' ' else c;
}

pub fn toUtf8(dst: []u8, src: []const u8) usize {
    if (std.unicode.utf8ValidateSlice(src)) {
        var n = @min(src.len, dst.len);
        // Don't end inside a multi-byte character.
        while (n > 0 and n < src.len and (src[n] & 0xC0) == 0x80) n -= 1;
        @memcpy(dst[0..n], src[0..n]);
        for (dst[0..n]) |*c| c.* = visible(c.*);
        return n;
    }
    var w: usize = 0;
    for (src) |b| {
        if (b < 0x80) {
            if (w + 1 > dst.len) break;
            dst[w] = visible(b);
            w += 1;
        } else {
            if (w + 2 > dst.len) break;
            dst[w] = 0xC0 | (b >> 6);
            dst[w + 1] = 0x80 | (b & 0x3F);
            w += 2;
        }
    }
    return w;
}

test "toUtf8: ISO-8859-1 umlauts become UTF-8" {
    var buf: [16]u8 = undefined;
    const n = toUtf8(&buf, "M\xdcNCHEN");
    try std.testing.expectEqualStrings("MÜNCHEN", buf[0..n]);
}

test "toUtf8: control bytes become spaces, tab and newline stay" {
    var buf: [16]u8 = undefined;
    const n = toUtf8(&buf, "A\x0cB\x00C\tD\nE");
    try std.testing.expectEqualStrings("A B C\tD\nE", buf[0..n]);
    const m = toUtf8(&buf, "\xdc\x05");
    try std.testing.expectEqualStrings("Ü ", buf[0..m]);
}

test "toUtf8: valid UTF-8 is kept and never cut mid-character" {
    var buf: [2]u8 = undefined;
    const n = toUtf8(&buf, "AÜ");
    try std.testing.expectEqualStrings("A", buf[0..n]);
}

pub fn computeHash(date: Date, description: []const u8, amount: i64, account: []const u8) [32]u8 {
    var hasher = std.hash.Fnv1a_128.init();

    var date_buf: [10]u8 = undefined;
    date_buf[0] = @intCast(date.day / 10 + '0');
    date_buf[1] = @intCast(date.day % 10 + '0');
    date_buf[2] = '.';
    date_buf[3] = @intCast(date.month / 10 + '0');
    date_buf[4] = @intCast(date.month % 10 + '0');
    date_buf[5] = '.';
    date_buf[6] = @intCast(date.year / 1000 + '0');
    date_buf[7] = @intCast((date.year / 100) % 10 + '0');
    date_buf[8] = @intCast((date.year / 10) % 10 + '0');
    date_buf[9] = @intCast(date.year % 10 + '0');
    hasher.update(&date_buf);

    hasher.update(description);

    const amt_bytes: [8]u8 = @bitCast(amount);
    hasher.update(&amt_bytes);

    hasher.update(account);

    const hash_val = hasher.final();
    const hash_bytes: [16]u8 = @bitCast(hash_val);

    const hex = "0123456789abcdef";
    var result: [32]u8 = undefined;
    for (hash_bytes, 0..) |byte, i| {
        result[i * 2] = hex[byte >> 4];
        result[i * 2 + 1] = hex[byte & 0x0f];
    }
    return result;
}

pub fn setAccount(txn: *Transaction, name: []const u8) void {
    const len = @min(name.len, 64);
    @memcpy(txn.account[0..len], name[0..len]);
    txn.account_len = @intCast(len);
}

fn splitLines(data: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, data, '\n');
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn stripQuotes(s: []const u8) []const u8 {
    var result = s;
    if (result.len >= 2 and result[0] == '"' and result[result.len - 1] == '"') {
        result = result[1 .. result.len - 1];
    }
    return result;
}

/// Split a CSV line into fields, respecting quoted fields.
/// Quoted fields may contain the separator character without splitting.
fn splitCsvFields(line: []const u8, sep: u8, out: *[10][]const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;

    while (pos < line.len and count < 10) {
        if (line[pos] == '"') {
            // Quoted field — find closing quote
            const start = pos + 1;
            pos += 1;
            while (pos < line.len) {
                if (line[pos] == '"') {
                    if (pos + 1 < line.len and line[pos + 1] == '"') {
                        pos += 2; // escaped quote
                    } else {
                        break; // closing quote
                    }
                } else {
                    pos += 1;
                }
            }
            const end = pos;
            out[count] = line[start..end];
            count += 1;
            // Skip closing quote + separator
            if (pos < line.len) pos += 1; // skip "
            if (pos < line.len and line[pos] == sep) pos += 1; // skip sep
        } else {
            // Unquoted field — find separator
            const start = pos;
            while (pos < line.len and line[pos] != sep) : (pos += 1) {}
            out[count] = line[start..pos];
            count += 1;
            if (pos < line.len) pos += 1; // skip sep
        }
    }

    return count;
}

fn looksLikeDateStart(line: []const u8) bool {
    const s = trim(line);
    if (s.len < 10) return false;
    const c0 = s[0];
    const c1 = s[1];
    if (c0 == '"') {
        if (s.len < 12) return false;
        return s[1] >= '0' and s[1] <= '9' and s[2] >= '0' and s[2] <= '9' and s[3] == '.';
    }
    return c0 >= '0' and c0 <= '9' and c1 >= '0' and c1 <= '9' and s[2] == '.';
}

fn parseTwoDigit(s: []const u8) ?u8 {
    if (s.len < 2) return null;
    const d0 = s[0];
    const d1 = s[1];
    if (d0 < '0' or d0 > '9' or d1 < '0' or d1 > '9') return null;
    return (d0 - '0') * 10 + (d1 - '0');
}

fn parseFourDigit(s: []const u8) ?u16 {
    if (s.len < 4) return null;
    var result: u16 = 0;
    for (s[0..4]) |ch| {
        if (ch < '0' or ch > '9') return null;
        result = result * 10 + (ch - '0');
    }
    return result;
}

// --- Detection helpers ---

fn containsAscii(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |i| {
        if (std.mem.eql(u8, haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn startsWithHeader(data: []const u8, prefix: []const u8) bool {
    if (data.len < prefix.len) return false;
    // Skip BOM if present
    var start: usize = 0;
    if (data.len >= 3 and data[0] == 0xEF and data[1] == 0xBB and data[2] == 0xBF) {
        start = 3;
    }
    const trimmed = trim(data[start..]);
    if (trimmed.len < prefix.len) return false;
    return std.mem.eql(u8, trimmed[0..prefix.len], prefix);
}

fn containsSemicolon(data: []const u8) bool {
    for (data) |ch| {
        if (ch == ';') return true;
    }
    return false;
}

fn containsGermanDate(data: []const u8) bool {
    // Look for dd.MM.yyyy pattern
    if (data.len < 10) return false;
    for (0..data.len - 9) |i| {
        if (data[i] >= '0' and data[i] <= '9' and
            data[i + 1] >= '0' and data[i + 1] <= '9' and
            data[i + 2] == '.' and
            data[i + 3] >= '0' and data[i + 3] <= '9' and
            data[i + 4] >= '0' and data[i + 4] <= '9' and
            data[i + 5] == '.')
        {
            return true;
        }
    }
    return false;
}

// ============================================================
// Tests
// ============================================================

// --- Format detection ---

test "detectCsvFormat: Comdirect header" {
    const header = "Buchungstag;Wertstellung;Vorgang;Buchungstext;Umsatz in EUR\n";
    try std.testing.expectEqual(CsvFormat.comdirect, detectCsvFormat(header));
}

test "detectCsvFormat: Trade Republic quoted header" {
    const header = "\"Date\",\"Type\",\"Description\",\"Amount\"\n";
    try std.testing.expectEqual(CsvFormat.trade_republic, detectCsvFormat(header));
}

test "detectCsvFormat: Trade Republic unquoted header" {
    const header = "Date,Type,Description,Amount\n";
    try std.testing.expectEqual(CsvFormat.trade_republic, detectCsvFormat(header));
}

test "detectCsvFormat: Scalable Capital header" {
    const header = "Buchungsdatum;Typ;Beschreibung;Betrag\n";
    try std.testing.expectEqual(CsvFormat.scalable_capital, detectCsvFormat(header));
}

test "detectCsvFormat: empty data" {
    try std.testing.expectEqual(CsvFormat.unknown, detectCsvFormat(""));
}

test "detectCsvFormat: garbage data" {
    try std.testing.expectEqual(CsvFormat.unknown, detectCsvFormat("hello world foo bar"));
}

test "CsvFormat.name returns string" {
    try std.testing.expectEqualStrings("comdirect", CsvFormat.comdirect.name());
    try std.testing.expectEqualStrings("trade_republic", CsvFormat.trade_republic.name());
    try std.testing.expectEqualStrings("scalable_capital", CsvFormat.scalable_capital.name());
    try std.testing.expectEqualStrings("unknown", CsvFormat.unknown.name());
}

// --- Date parsing ---

test "parseGermanDate valid" {
    const d = parseGermanDate("01.02.2026").?;
    try std.testing.expectEqual(@as(u16, 2026), d.year);
    try std.testing.expectEqual(@as(u8, 2), d.month);
    try std.testing.expectEqual(@as(u8, 1), d.day);
}

test "parseGermanDate another valid" {
    const d = parseGermanDate("31.12.2025").?;
    try std.testing.expectEqual(@as(u16, 2025), d.year);
    try std.testing.expectEqual(@as(u8, 12), d.month);
    try std.testing.expectEqual(@as(u8, 31), d.day);
}

test "parseGermanDate invalid string" {
    try std.testing.expect(parseGermanDate("invalid") == null);
}

test "parseGermanDate too short" {
    try std.testing.expect(parseGermanDate("01.02.20") == null);
}

test "parseGermanDate month 0 invalid" {
    try std.testing.expect(parseGermanDate("01.00.2026") == null);
}

test "parseGermanDate month 13 invalid" {
    try std.testing.expect(parseGermanDate("01.13.2026") == null);
}

test "parseGermanDate day 0 invalid" {
    try std.testing.expect(parseGermanDate("00.01.2026") == null);
}

test "parseGermanDate day 32 invalid" {
    try std.testing.expect(parseGermanDate("32.01.2026") == null);
}

test "parseGermanDate with surrounding quotes" {
    const d = parseGermanDate("\"15.06.2026\"").?;
    try std.testing.expectEqual(@as(u8, 15), d.day);
    try std.testing.expectEqual(@as(u8, 6), d.month);
}

test "parseIsoDate valid" {
    const d = parseIsoDate("2026-02-01").?;
    try std.testing.expectEqual(@as(u16, 2026), d.year);
    try std.testing.expectEqual(@as(u8, 2), d.month);
    try std.testing.expectEqual(@as(u8, 1), d.day);
}

test "parseIsoDate another valid" {
    const d = parseIsoDate("2025-12-31").?;
    try std.testing.expectEqual(@as(u16, 2025), d.year);
    try std.testing.expectEqual(@as(u8, 12), d.month);
    try std.testing.expectEqual(@as(u8, 31), d.day);
}

test "parseIsoDate invalid" {
    try std.testing.expect(parseIsoDate("invalid") == null);
}

test "parseIsoDate too short" {
    try std.testing.expect(parseIsoDate("2026-02") == null);
}

test "parseIsoDate month 0" {
    try std.testing.expect(parseIsoDate("2026-00-01") == null);
}

test "parseIsoDate month 13" {
    try std.testing.expect(parseIsoDate("2026-13-01") == null);
}

// --- Amount parsing ---

test "parseGermanAmount standard" {
    try std.testing.expectEqual(@as(i64, 123456), parseGermanAmount("1.234,56").?);
}

test "parseGermanAmount negative" {
    try std.testing.expectEqual(@as(i64, -4250), parseGermanAmount("-42,50").?);
}

test "parseGermanAmount positive sign" {
    try std.testing.expectEqual(@as(i64, 1000), parseGermanAmount("+10,00").?);
}

test "parseGermanAmount empty" {
    try std.testing.expect(parseGermanAmount("") == null);
}

test "parseGermanAmount no decimals" {
    try std.testing.expectEqual(@as(i64, 100), parseGermanAmount("1").?);
}

test "parseGermanAmount single decimal" {
    try std.testing.expectEqual(@as(i64, 1050), parseGermanAmount("10,5").?);
}

test "parseGermanAmount with quotes" {
    try std.testing.expectEqual(@as(i64, 2500), parseGermanAmount("\"25,00\"").?);
}

test "parseEnglishAmount standard" {
    try std.testing.expectEqual(@as(i64, 123456), parseEnglishAmount("1234.56").?);
}

test "parseEnglishAmount negative" {
    try std.testing.expectEqual(@as(i64, -4250), parseEnglishAmount("-42.50").?);
}

test "parseEnglishAmount single decimal digit" {
    try std.testing.expectEqual(@as(i64, 1050), parseEnglishAmount("10.5").?);
}

test "parseEnglishAmount empty" {
    try std.testing.expect(parseEnglishAmount("") == null);
}

test "parseEnglishAmount with thousands separator" {
    try std.testing.expectEqual(@as(i64, 123456), parseEnglishAmount("1,234.56").?);
}

test "parseEnglishAmount positive sign" {
    try std.testing.expectEqual(@as(i64, 500), parseEnglishAmount("+5.00").?);
}

// --- Hash ---

test "computeHash is deterministic" {
    const d = Date{ .year = 2026, .month = 3, .day = 5 };
    const h1 = computeHash(d, "REWE", 1234, "comdirect");
    const h2 = computeHash(d, "REWE", 1234, "comdirect");
    try std.testing.expectEqualSlices(u8, &h1, &h2);
}

test "computeHash different description yields different hash" {
    const d = Date{ .year = 2026, .month = 3, .day = 5 };
    const h1 = computeHash(d, "REWE", 1234, "comdirect");
    const h2 = computeHash(d, "ALDI", 1234, "comdirect");
    try std.testing.expect(!std.mem.eql(u8, &h1, &h2));
}

test "computeHash different account yields different hash" {
    const d = Date{ .year = 2026, .month = 3, .day = 5 };
    const h1 = computeHash(d, "REWE", 1234, "comdirect");
    const h2 = computeHash(d, "REWE", 1234, "trade_republic");
    try std.testing.expect(!std.mem.eql(u8, &h1, &h2));
}

test "computeHash result is 32 hex characters" {
    const d = Date{ .year = 2026, .month = 3, .day = 5 };
    const h = computeHash(d, "Test", 100, "acc");
    for (h) |ch| {
        try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
    }
    try std.testing.expectEqual(@as(usize, 32), h.len);
}

// --- Full CSV parsing ---

test "parseComdirectCsv: single transaction" {
    const csv = "Buchungstag;Wertstellung;Vorgang;Buchungstext;Umsatz in EUR\n" ++
        "05.03.2026;05.03.2026;Lastschrift;REWE Supermarkt;-42,50\n";
    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);
    try std.testing.expectEqual(@as(u32, 1), result.total_rows);
    try std.testing.expectEqual(@as(u32, 1), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(i64, -4250), txns[0].amount_cents);
    try std.testing.expectEqual(@as(u8, 5), txns[0].date.day);
    try std.testing.expectEqual(@as(u8, 3), txns[0].date.month);
    try std.testing.expectEqualStrings("comdirect", txns[0].accountSlice());
}

test "parseTradeRepublicCsv: single transaction via parseCsv" {
    const csv = "Date,Type,Description,Amount\n" ++
        "2026-03-05,Purchase,MSCI World ETF,-100.50\n";
    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    const fmt = parseCsv(csv, &txns, &result);
    try std.testing.expectEqual(CsvFormat.trade_republic, fmt);
    try std.testing.expectEqual(@as(u32, 1), result.imported);
    try std.testing.expectEqual(@as(i64, -10050), txns[0].amount_cents);
    try std.testing.expectEqualStrings("trade_republic", txns[0].accountSlice());
}

test "parseScalableCapitalCsv: single transaction via parseCsv" {
    const csv = "Buchungsdatum;Typ;Beschreibung;Betrag\n" ++
        "05.03.2026;Kauf;ETF Sparplan;-50,00\n";
    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    const fmt = parseCsv(csv, &txns, &result);
    try std.testing.expectEqual(CsvFormat.scalable_capital, fmt);
    try std.testing.expectEqual(@as(u32, 1), result.imported);
    try std.testing.expectEqual(@as(i64, -5000), txns[0].amount_cents);
    try std.testing.expectEqualStrings("scalable_capital", txns[0].accountSlice());
}

test "parseCsv: empty data" {
    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    _ = parseCsv("", &txns, &result);
    try std.testing.expectEqual(@as(u32, 0), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.total_rows);
}

test "parseComdirectCsv: buffer overflow counts skipped_full" {
    const csv = "05.03.2026;05.03.2026;Lastschrift;REWE;-10,00\n" ++
        "06.03.2026;06.03.2026;Lastschrift;ALDI;-20,00\n" ++
        "07.03.2026;07.03.2026;Lastschrift;LIDL;-30,00\n";
    var txns: [2]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);
    try std.testing.expectEqual(@as(u32, 3), result.total_rows);
    try std.testing.expectEqual(@as(u32, 2), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(u32, 1), result.skipped_full);
}

test "parseComdirectCsv: CRLF line endings" {
    const csv = "05.03.2026;05.03.2026;Lastschrift;REWE;-42,50\r\n";
    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);
    try std.testing.expectEqual(@as(u32, 1), result.imported);
}

// --- Helper functions ---

test "stripQuotes removes surrounding quotes" {
    try std.testing.expectEqualStrings("hello", stripQuotes("\"hello\""));
}

test "stripQuotes leaves unquoted strings" {
    try std.testing.expectEqualStrings("hello", stripQuotes("hello"));
}

test "stripQuotes leaves single char" {
    try std.testing.expectEqualStrings("a", stripQuotes("a"));
}

test "containsAscii: found" {
    try std.testing.expect(containsAscii("hello world", "world"));
}

test "containsAscii: not found" {
    try std.testing.expect(!containsAscii("hello world", "xyz"));
}

test "containsAscii: empty needle" {
    try std.testing.expect(containsAscii("hello", ""));
}

test "containsAscii: needle longer than haystack" {
    try std.testing.expect(!containsAscii("hi", "hello"));
}

test "looksLikeDateStart: valid German date line" {
    try std.testing.expect(looksLikeDateStart("05.03.2026;foo;bar"));
}

test "looksLikeDateStart: quoted date" {
    try std.testing.expect(looksLikeDateStart("\"05.03.2026\";foo"));
}

test "looksLikeDateStart: non-date" {
    try std.testing.expect(!looksLikeDateStart("Buchungstag;foo"));
}

// --- Stress / performance tests ---

/// `s` repeated `n` times, built at comptime (Zig 0.17 dropped the `**` operator).
fn repeatStr(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    @setEvalBranchQuota(n * 10 + 1000);
    var out: [s.len * n]u8 = undefined;
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    const final = out;
    return &final;
}

test "parseComdirectCsv: 1000 rows" {
    // Build a 1000-line CSV at comptime
    const header = "Buchungstag;Wertstellung;Vorgang;Buchungstext;Umsatz in EUR\n";
    const row = "15.01.2026;15.01.2026;Lastschrift;REWE Supermarkt Berlin;-23,99\n";
    const csv = header ++ comptime repeatStr(row, 1000);

    var txns: [1000]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);

    try std.testing.expectEqual(@as(u32, 1000), result.total_rows);
    try std.testing.expectEqual(@as(u32, 1000), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);

    // Verify first and last transactions
    try std.testing.expectEqual(@as(i64, -2399), txns[0].amount_cents);
    try std.testing.expectEqual(@as(i64, -2399), txns[999].amount_cents);
    try std.testing.expectEqualStrings("comdirect", txns[500].accountSlice());
}

test "parseTradeRepublicCsv: 1000 rows" {
    const header = "Date,Type,Description,Amount\n";
    const row = "2026-01-15,Purchase,iShares MSCI World,-250.00\n";
    const csv = header ++ comptime repeatStr(row, 1000);

    var txns: [1000]Transaction = undefined;
    var result: ImportResult = undefined;
    const fmt = parseCsv(csv, &txns, &result);

    try std.testing.expectEqual(CsvFormat.trade_republic, fmt);
    try std.testing.expectEqual(@as(u32, 1000), result.imported);
    try std.testing.expectEqual(@as(i64, -25000), txns[0].amount_cents);
}

test "parseScalableCapitalCsv: 1000 rows" {
    const header = "Buchungsdatum;Typ;Beschreibung;Betrag\n";
    const row = "15.01.2026;Sparplan;ETF World;-100,00\n";
    const csv = header ++ comptime repeatStr(row, 1000);

    var txns: [1000]Transaction = undefined;
    var result: ImportResult = undefined;
    const fmt = parseCsv(csv, &txns, &result);

    try std.testing.expectEqual(CsvFormat.scalable_capital, fmt);
    try std.testing.expectEqual(@as(u32, 1000), result.imported);
    try std.testing.expectEqual(@as(i64, -10000), txns[0].amount_cents);
}

test "parseComdirectCsv: 500 rows into buffer of 100 — overflow handled" {
    const row = "01.02.2026;01.02.2026;Lastschrift;ALDI Nord;-15,50\n";
    const csv = comptime repeatStr(row, 500);

    var txns: [100]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);

    try std.testing.expectEqual(@as(u32, 500), result.total_rows);
    try std.testing.expectEqual(@as(u32, 100), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(u32, 400), result.skipped_full);

    // Buffer contents are still valid
    try std.testing.expectEqual(@as(i64, -1550), txns[0].amount_cents);
    try std.testing.expectEqual(@as(i64, -1550), txns[99].amount_cents);
}

test "parseComdirectCsv: description truncated at 256 chars" {
    // Description with 300 chars
    const long_desc = &@as([300]u8, @splat('A'));
    const csv = "10.03.2026;10.03.2026;Lastschrift;" ++ long_desc ++ ";-5,00\n";

    var txns: [1]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);

    try std.testing.expectEqual(@as(u32, 1), result.imported);
    try std.testing.expectEqual(@as(u16, 256), txns[0].description_len);
    try std.testing.expectEqualStrings(&@as([256]u8, @splat('A')), txns[0].descriptionSlice());
}

test "parseComdirectCsv: mixed valid and invalid rows" {
    const csv =
        "05.03.2026;05.03.2026;Lastschrift;REWE;-10,00\n" ++
        "not a valid row at all\n" ++
        "06.03.2026;06.03.2026;Lastschrift;ALDI;-20,00\n" ++
        "header;row;that;looks;like;meta\n" ++
        "07.03.2026;07.03.2026;Lastschrift;LIDL;-30,00\n";

    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);

    try std.testing.expectEqual(@as(u32, 3), result.total_rows);
    try std.testing.expectEqual(@as(u32, 3), result.imported);
}

test "parseComdirectCsv: various real-world amounts" {
    const csv =
        "01.01.2026;01.01.2026;Gehalt;Arbeitgeber GmbH;3.500,00\n" ++
        "02.01.2026;02.01.2026;Lastschrift;Miete;-1.200,00\n" ++
        "03.01.2026;03.01.2026;Lastschrift;Strom;-89,50\n" ++
        "04.01.2026;04.01.2026;Lastschrift;Netflix;-12,99\n" ++
        "05.01.2026;05.01.2026;Kartenzahlung;Cafe;-4,80\n";

    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);

    try std.testing.expectEqual(@as(u32, 5), result.imported);
    try std.testing.expectEqual(@as(i64, 350000), txns[0].amount_cents); // salary
    try std.testing.expectEqual(@as(i64, -120000), txns[1].amount_cents); // rent
    try std.testing.expectEqual(@as(i64, -8950), txns[2].amount_cents); // electricity
    try std.testing.expectEqual(@as(i64, -1299), txns[3].amount_cents); // netflix
    try std.testing.expectEqual(@as(i64, -480), txns[4].amount_cents); // cafe
}

test "parseComdirectCsv: all hashes unique for different transactions" {
    const csv =
        "01.01.2026;01.01.2026;Gehalt;Firma A;1.000,00\n" ++
        "01.01.2026;01.01.2026;Gehalt;Firma B;1.000,00\n" ++
        "02.01.2026;02.01.2026;Gehalt;Firma A;1.000,00\n" ++
        "01.01.2026;01.01.2026;Gehalt;Firma A;2.000,00\n";

    var txns: [4]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);

    try std.testing.expectEqual(@as(u32, 4), result.imported);

    // All 4 transactions have different IDs
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        var j = i + 1;
        while (j < 4) : (j += 1) {
            try std.testing.expect(!std.mem.eql(u8, &txns[i].id, &txns[j].id));
        }
    }
}

test "parseComdirectCsv: too few columns returns error" {
    const csv = "05.03.2026;05.03.2026;only three columns\n";
    var txns: [1]Transaction = undefined;
    var result: ImportResult = undefined;
    parseComdirectCsv(csv, &txns, &result);
    try std.testing.expectEqual(@as(u32, 1), result.total_rows);
    try std.testing.expectEqual(@as(u32, 0), result.imported);
    try std.testing.expectEqual(@as(u32, 1), result.errors);
}

test "parseGermanAmount: large salary amount" {
    try std.testing.expectEqual(@as(i64, 1234567), parseGermanAmount("12.345,67").?);
}

test "parseGermanAmount: very large amount" {
    try std.testing.expectEqual(@as(i64, 10000000), parseGermanAmount("100.000,00").?);
}

test "parseEnglishAmount: large amount" {
    try std.testing.expectEqual(@as(i64, 10000000), parseEnglishAmount("100000.00").?);
}

test "parseCsv: Comdirect fallback for semicolon+German date" {
    const csv = "01.03.2026;foo;bar;Beschreibung;-10,00\n";
    var txns: [1]Transaction = undefined;
    var result: ImportResult = undefined;
    const fmt = parseCsv(csv, &txns, &result);
    // Falls back to comdirect due to semicolons + German dates
    try std.testing.expectEqual(CsvFormat.comdirect, fmt);
    try std.testing.expectEqual(@as(u32, 1), result.imported);
}

// --- 1M-row stress tests (runtime-generated CSV) ---

fn generateCsvRows(allocator: std.mem.Allocator, row: []const u8, count: usize) ![]u8 {
    const total_len = row.len * count;
    const buf = try allocator.alloc(u8, total_len);
    var offset: usize = 0;
    for (0..count) |_| {
        @memcpy(buf[offset .. offset + row.len], row);
        offset += row.len;
    }
    return buf;
}

test "parseComdirectCsv: 1M rows — overflow into 10K buffer" {
    const allocator = std.testing.allocator;
    const row = "15.01.2026;15.01.2026;Lastschrift;REWE Supermarkt Berlin;-23,99\n";
    const csv = try generateCsvRows(allocator, row, 1_000_000);
    defer allocator.free(csv);

    const txns = try allocator.alloc(Transaction, 10_000);
    defer allocator.free(txns);

    var result: ImportResult = undefined;
    parseComdirectCsv(csv, txns, &result);

    try std.testing.expectEqual(@as(u32, 1_000_000), result.total_rows);
    try std.testing.expectEqual(@as(u32, 10_000), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(u32, 990_000), result.skipped_full);

    // First and last imported transactions are valid
    try std.testing.expectEqual(@as(i64, -2399), txns[0].amount_cents);
    try std.testing.expectEqual(@as(i64, -2399), txns[9_999].amount_cents);
    try std.testing.expectEqualStrings("comdirect", txns[0].accountSlice());
    try std.testing.expectEqualStrings("REWE Supermarkt Berlin", txns[5_000].descriptionSlice());
}

test "parseTradeRepublicCsv: 1M rows — overflow into 10K buffer" {
    const allocator = std.testing.allocator;
    // Header needed for format detection, but only first line
    const header = "Date,Type,Description,Amount\n";
    const row = "2026-01-15,Purchase,iShares MSCI World,-250.00\n";

    const header_len = header.len;
    const body_len = row.len * 1_000_000;
    const csv = try allocator.alloc(u8, header_len + body_len);
    defer allocator.free(csv);

    @memcpy(csv[0..header_len], header);
    var offset: usize = header_len;
    for (0..1_000_000) |_| {
        @memcpy(csv[offset .. offset + row.len], row);
        offset += row.len;
    }

    const txns = try allocator.alloc(Transaction, 10_000);
    defer allocator.free(txns);

    var result: ImportResult = undefined;
    const fmt = parseCsv(csv, txns, &result);

    try std.testing.expectEqual(CsvFormat.trade_republic, fmt);
    try std.testing.expectEqual(@as(u32, 1_000_000), result.total_rows);
    try std.testing.expectEqual(@as(u32, 10_000), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(u32, 990_000), result.skipped_full);
    try std.testing.expectEqual(@as(i64, -25000), txns[0].amount_cents);
    try std.testing.expectEqualStrings("trade_republic", txns[0].accountSlice());
}

test "parseScalableCapitalCsv: 1M rows — overflow into 10K buffer" {
    const allocator = std.testing.allocator;
    const header = "Buchungsdatum;Typ;Beschreibung;Betrag\n";
    const row = "15.01.2026;Sparplan;ETF World;-100,00\n";

    const header_len = header.len;
    const body_len = row.len * 1_000_000;
    const csv = try allocator.alloc(u8, header_len + body_len);
    defer allocator.free(csv);

    @memcpy(csv[0..header_len], header);
    var offset: usize = header_len;
    for (0..1_000_000) |_| {
        @memcpy(csv[offset .. offset + row.len], row);
        offset += row.len;
    }

    const txns = try allocator.alloc(Transaction, 10_000);
    defer allocator.free(txns);

    var result: ImportResult = undefined;
    const fmt = parseCsv(csv, txns, &result);

    try std.testing.expectEqual(CsvFormat.scalable_capital, fmt);
    try std.testing.expectEqual(@as(u32, 1_000_000), result.total_rows);
    try std.testing.expectEqual(@as(u32, 10_000), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(u32, 990_000), result.skipped_full);
    try std.testing.expectEqual(@as(i64, -10000), txns[0].amount_cents);
}

test "parseComdirectCsv: 100K rows fully parsed" {
    const allocator = std.testing.allocator;
    const row = "15.01.2026;15.01.2026;Lastschrift;REWE Supermarkt;-23,99\n";
    const csv = try generateCsvRows(allocator, row, 100_000);
    defer allocator.free(csv);

    const txns = try allocator.alloc(Transaction, 100_000);
    defer allocator.free(txns);

    var result: ImportResult = undefined;
    parseComdirectCsv(csv, txns, &result);

    try std.testing.expectEqual(@as(u32, 100_000), result.total_rows);
    try std.testing.expectEqual(@as(u32, 100_000), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);

    // Spot-check across the range
    try std.testing.expectEqual(@as(i64, -2399), txns[0].amount_cents);
    try std.testing.expectEqual(@as(i64, -2399), txns[49_999].amount_cents);
    try std.testing.expectEqual(@as(i64, -2399), txns[99_999].amount_cents);
    try std.testing.expectEqualStrings("comdirect", txns[99_999].accountSlice());
    try std.testing.expectEqual(@as(u8, 15), txns[50_000].date.day);
}

// ============================================================
// Batch processing tests
// ============================================================

test "parseCsvBatch: Comdirect 1M rows — batch loop processes all" {
    const allocator = std.testing.allocator;
    const row = "15.01.2026;15.01.2026;Lastschrift;REWE Supermarkt Berlin;-23,99\n";
    const csv = try generateCsvRows(allocator, row, 1_000_000);
    defer allocator.free(csv);

    const batch_size = 10_000;
    const txns = try allocator.alloc(Transaction, batch_size);
    defer allocator.free(txns);

    var cursor = ParseCursor{};
    var total_rows: u32 = 0;
    var total_imported: u32 = 0;
    var total_errors: u32 = 0;

    while (cursor.byte_offset < csv.len) {
        var batch_result: ImportResult = undefined;
        parseCsvBatch(csv, &cursor, txns, &batch_result);

        total_rows += batch_result.total_rows;
        total_imported += batch_result.imported;
        total_errors += batch_result.errors;

        if (batch_result.imported == 0 and batch_result.total_rows == 0) break;
    }

    try std.testing.expectEqual(CsvFormat.comdirect, cursor.format);
    try std.testing.expectEqual(@as(u32, 1_000_000), total_rows);
    try std.testing.expectEqual(@as(u32, 1_000_000), total_imported);
    try std.testing.expectEqual(@as(u32, 0), total_errors);
}

test "parseCsvBatch: TR 1M rows — batch loop processes all" {
    const allocator = std.testing.allocator;
    const header = "Date,Type,Description,Amount\n";
    const row = "2026-01-15,Purchase,iShares MSCI World,-250.00\n";

    const csv = try allocator.alloc(u8, header.len + row.len * 1_000_000);
    defer allocator.free(csv);
    @memcpy(csv[0..header.len], header);
    var off: usize = header.len;
    for (0..1_000_000) |_| {
        @memcpy(csv[off .. off + row.len], row);
        off += row.len;
    }

    const batch_size = 10_000;
    const txns = try allocator.alloc(Transaction, batch_size);
    defer allocator.free(txns);

    var cursor = ParseCursor{};
    var total_imported: u32 = 0;

    while (cursor.byte_offset < csv.len) {
        var batch_result: ImportResult = undefined;
        parseCsvBatch(csv, &cursor, txns, &batch_result);
        total_imported += batch_result.imported;
        if (batch_result.imported == 0 and batch_result.total_rows == 0) break;
    }

    try std.testing.expectEqual(CsvFormat.trade_republic, cursor.format);
    try std.testing.expectEqual(@as(u32, 1_000_000), total_imported);
}

test "parseCsvBatch: Scalable 1M rows — batch loop processes all" {
    const allocator = std.testing.allocator;
    const header = "Buchungsdatum;Typ;Beschreibung;Betrag\n";
    const row = "15.01.2026;Sparplan;ETF World;-100,00\n";

    const csv = try allocator.alloc(u8, header.len + row.len * 1_000_000);
    defer allocator.free(csv);
    @memcpy(csv[0..header.len], header);
    var off: usize = header.len;
    for (0..1_000_000) |_| {
        @memcpy(csv[off .. off + row.len], row);
        off += row.len;
    }

    const batch_size = 10_000;
    const txns = try allocator.alloc(Transaction, batch_size);
    defer allocator.free(txns);

    var cursor = ParseCursor{};
    var total_imported: u32 = 0;

    while (cursor.byte_offset < csv.len) {
        var batch_result: ImportResult = undefined;
        parseCsvBatch(csv, &cursor, txns, &batch_result);
        total_imported += batch_result.imported;
        if (batch_result.imported == 0 and batch_result.total_rows == 0) break;
    }

    try std.testing.expectEqual(CsvFormat.scalable_capital, cursor.format);
    try std.testing.expectEqual(@as(u32, 1_000_000), total_imported);
}

test "parseCsvBatch: small batch processes correct count" {
    const csv = "05.03.2026;05.03.2026;Lastschrift;REWE;-10,00\n" ++
        "06.03.2026;06.03.2026;Lastschrift;ALDI;-20,00\n" ++
        "07.03.2026;07.03.2026;Lastschrift;LIDL;-30,00\n";

    var txns: [2]Transaction = undefined;
    var cursor = ParseCursor{};
    var total_imported: u32 = 0;
    var batches: u32 = 0;

    while (cursor.byte_offset < csv.len) {
        var batch_result: ImportResult = undefined;
        parseCsvBatch(csv, &cursor, &txns, &batch_result);
        total_imported += batch_result.imported;
        batches += 1;
        if (batch_result.imported == 0 and batch_result.total_rows == 0) break;
    }

    try std.testing.expectEqual(@as(u32, 3), total_imported);
    try std.testing.expectEqual(@as(u32, 2), batches); // 2 + 1
}

test "parseCsvBatch: empty data" {
    var txns: [10]Transaction = undefined;
    var cursor = ParseCursor{};
    var batch_result: ImportResult = undefined;
    parseCsvBatch("", &cursor, &txns, &batch_result);
    try std.testing.expectEqual(@as(u32, 0), batch_result.imported);
    try std.testing.expectEqual(cursor.byte_offset, 0);
}

test "revolut: English statement, only completed EUR current-account rows, fee included, paid date" {
    const csv =
        "Type,Product,Started Date,Completed Date,Description,Amount,Fee,Currency,State,Balance\n" ++
        "CARD_PAYMENT,Current,2026-11-13 18:04:11,2026-11-15 09:00:02,Musterladen,-12.50,0.00,EUR,COMPLETED,487.50\n" ++
        "TOPUP,Current,2026-11-01 08:00:00,2026-11-01 08:00:01,Payment from Max Muster,500.00,0.00,EUR,COMPLETED,500.00\n" ++
        "ATM,Current,2026-11-14 10:00:00,2026-11-14 10:00:01,Geldautomat,-50.00,1.00,EUR,COMPLETED,436.50\n" ++
        "CARD_PAYMENT,Current,2026-11-16 12:00:00,,Musterkiosk,-3.20,0.00,EUR,PENDING,\n" ++
        "TRANSFER,Savings,2026-11-02 08:00:00,2026-11-02 08:00:00,To Pocket,100.00,0.00,EUR,COMPLETED,100.00\n" ++
        "CARD_PAYMENT,Current,2026-11-03 08:00:00,2026-11-03 08:00:00,Coffee London,-4.10,0.00,GBP,COMPLETED,10.00\n";
    try std.testing.expectEqual(CsvFormat.revolut, detectCsvFormat(csv));
    var txns: [10]Transaction = undefined;
    var result: ImportResult = undefined;
    try std.testing.expectEqual(CsvFormat.revolut, parseCsv(csv, &txns, &result));
    try std.testing.expectEqual(@as(u32, 3), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(i64, -1250), txns[0].amount_cents);
    try std.testing.expectEqual(@as(u8, 13), txns[0].date.day); // started, not completed
    try std.testing.expectEqualStrings("revolut", txns[0].accountSlice());
    try std.testing.expectEqual(@as(i64, -5100), txns[2].amount_cents); // 50 + 1 fee
}

test "revolut: German header and comma amounts" {
    const csv =
        "Typ;Produkt;Startdatum;Abschlussdatum;Beschreibung;Betrag;Gebühr;Währung;Status;Saldo\n" ++
        "Kartenzahlung;Aktuell;2026-11-13 18:04:11;2026-11-15 09:00:02;Musterladen;-12,50;0,00;EUR;ABGESCHLOSSEN;487,50\n";
    var txns: [4]Transaction = undefined;
    var result: ImportResult = undefined;
    try std.testing.expectEqual(CsvFormat.revolut, parseCsv(csv, &txns, &result));
    try std.testing.expectEqual(@as(u32, 1), result.imported);
    try std.testing.expectEqual(@as(i64, -1250), txns[0].amount_cents);
}

// --- N26 and mapped CSV ---

test "N26: current English export" {
    const csv =
        \\"Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"
        \\"2026-11-03","2026-11-03","REWE Markt GmbH","","Presentment","-","Main Account","-23.45","","",""
        \\"2026-11-01","2026-11-01","Muster GmbH","DE00123","Credit Transfer","Gehalt November","Main Account","2500.00","","",""
        \\
    ;
    var txns: [4]Transaction = undefined;
    var result: ImportResult = undefined;
    try std.testing.expectEqual(CsvFormat.n26, parseCsv(csv, &txns, &result));
    try std.testing.expectEqual(@as(u32, 2), result.imported);
    try std.testing.expectEqual(@as(i64, -2345), txns[0].amount_cents);
    try std.testing.expectEqualStrings("REWE Markt GmbH", txns[0].descriptionSlice());
    try std.testing.expectEqualStrings("Muster GmbH · Gehalt November", txns[1].descriptionSlice());
    try std.testing.expectEqualStrings("n26", txns[1].accountSlice());
    try std.testing.expectEqual(@as(u8, 11), txns[1].date.month);
}

test "N26: older export (Date, Payee)" {
    const csv =
        \\"Date","Payee","Account number","Transaction type","Payment reference","Amount (EUR)","Amount (Foreign Currency)","Type Foreign Currency","Exchange Rate"
        \\"2024-05-02","Spotify","","MasterCard Payment","","-9.99","-9.99","EUR","1.0"
        \\
    ;
    var txns: [2]Transaction = undefined;
    var result: ImportResult = undefined;
    try std.testing.expectEqual(CsvFormat.n26, parseCsv(csv, &txns, &result));
    try std.testing.expectEqual(@as(u32, 1), result.imported);
    try std.testing.expectEqual(@as(i64, -999), txns[0].amount_cents);
    try std.testing.expectEqualStrings("Spotify", txns[0].descriptionSlice());
}

const sparkasse_csv =
    "\"Auftragskonto\";\"Buchungstag\";\"Valutadatum\";\"Buchungstext\";\"Verwendungszweck\";\"Beguenstigter/Zahlungspflichtiger\";\"Kontonummer/IBAN\";\"BIC (SWIFT-Code)\";\"Betrag\";\"Waehrung\";\"Info\"\n" ++
    "\"DE00100500000000000000\";\"03.12.26\";\"03.12.26\";\"LASTSCHRIFT\";\"Strom Dezember\";\"Gruenstrom AG\";\"DE001\";\"XXX\";\"-54,00\";\"EUR\";\"Umsatz gebucht\"\n" ++
    "\"DE00100500000000000000\";\"01.12.26\";\"01.12.26\";\"GUTSCHRIFT\";\"Lohn 11/26\";\"Muster GmbH\";\"DE002\";\"XXX\";\"2.100,00\";\"EUR\";\"Umsatz gebucht\"\n";

test "a Sparkasse CSV is not taken for Comdirect" {
    try std.testing.expectEqual(CsvFormat.unknown, detectCsvFormat(sparkasse_csv));
}

test "findHeader: after the bank's own lines, any separator" {
    const csv = "Kontoauszug;Girokonto\n\nZeitraum;01.11.2026 - 30.11.2026\n" ++ sparkasse_csv;
    const h = findHeader(csv).?;
    try std.testing.expectEqual(@as(u8, ';'), h.sep);
    try std.testing.expectEqual(@as(u32, 3), h.line);
    try std.testing.expectEqual(@as(u8, 11), h.fields);
    try std.testing.expect(findHeader("no csv here") == null);
    try std.testing.expect(findHeader("01.12.2026;a;-1,00\n02.12.2026;b;-2,00\n") == null);
}

test "guessMapping: Sparkasse by header names" {
    const h = findHeader(sparkasse_csv).?;
    const m = guessMapping(sparkasse_csv, h);
    try std.testing.expectEqual(@as(u8, 1), m.date);
    try std.testing.expectEqual(@as(u8, 8), m.amount);
    try std.testing.expectEqual(@as(u8, 4), m.text); // Verwendungszweck, not Buchungstext
    try std.testing.expectEqual(@as(u8, 5), m.name);
}

test "guessMapping: no useful names, by content" {
    const csv = "a,b,c,d\n2026-12-01,x,Coffee shop Berlin,-3.50\n2026-12-02,y,Bakery,-2.10\n";
    const m = guessMapping(csv, findHeader(csv).?);
    try std.testing.expectEqual(@as(u8, 0), m.date);
    try std.testing.expectEqual(@as(u8, 3), m.amount);
    try std.testing.expectEqual(@as(u8, 2), m.text);
}

test "custom mapping: saved, read back, parsed" {
    const h = findHeader(sparkasse_csv).?;
    const m = guessMapping(sparkasse_csv, h);
    var buf: [128]u8 = undefined;
    const saved = encodeMapping(m, "Sparkasse|Köln", &buf).?;
    var cursor = ParseCursor{};
    try std.testing.expect(decodeMapping(saved, &cursor));
    try std.testing.expectEqualStrings("Sparkasse|Köln", cursor.accountSlice());

    var c2 = ParseCursor{};
    _ = decodeMapping(saved, &c2);
    var txns: [4]Transaction = undefined;
    var result: ImportResult = undefined;
    try std.testing.expectEqual(CsvFormat.custom, parseCsvWith(sparkasse_csv, &c2, &txns, &result));
    try std.testing.expectEqual(@as(u32, 2), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(i64, -5400), txns[0].amount_cents);
    try std.testing.expectEqual(@as(i64, 210000), txns[1].amount_cents);
    try std.testing.expectEqual(@as(u16, 2026), txns[0].date.year);
    try std.testing.expectEqualStrings("Gruenstrom AG · Strom Dezember", txns[0].descriptionSlice());
    try std.testing.expectEqualStrings("Sparkasse|Köln", txns[0].accountSlice());
}

test "custom mapping: a broken value is refused" {
    var cursor = ParseCursor{};
    try std.testing.expect(!decodeMapping("", &cursor));
    try std.testing.expect(!decodeMapping("2|comma|0|0|1|2|-|x", &cursor));
    try std.testing.expect(!decodeMapping("1|comma|0|99|1|2|-|x", &cursor));
    try std.testing.expect(!decodeMapping("1|comma|0|0|1|2|-|", &cursor));
}

test "headerKey: same header, same key" {
    const a = "x\n" ++ sparkasse_csv;
    var k1: [25]u8 = undefined;
    var k2: [25]u8 = undefined;
    const s1 = headerKey(sparkasse_csv, findHeader(sparkasse_csv).?, &k1);
    const s2 = headerKey(a, findHeader(a).?, &k2);
    try std.testing.expectEqualStrings(s1, s2);
    try std.testing.expect(std.mem.startsWith(u8, s1, "csv_map."));
}

test "parseAnyAmount: the ways banks write amounts" {
    try std.testing.expectEqual(@as(i64, -123456), parseAnyAmount("-1.234,56").?);
    try std.testing.expectEqual(@as(i64, -123456), parseAnyAmount("-1,234.56").?);
    try std.testing.expectEqual(@as(i64, 1250), parseAnyAmount("12,50 €").?);
    try std.testing.expectEqual(@as(i64, -310), parseAnyAmount("EUR -3.10").?);
    try std.testing.expectEqual(@as(i64, -1250), parseAnyAmount("12,50-").?);
    try std.testing.expectEqual(@as(i64, 500), parseAnyAmount("\"5\"").?);
    try std.testing.expect(parseAnyAmount("") == null);
    try std.testing.expect(parseAnyAmount("EUR") == null);
    try std.testing.expect(parseAnyAmount("1/2") == null);
}

test "parseAnyDate: the ways banks write dates" {
    try std.testing.expectEqual(@as(u8, 31), parseAnyDate("31.12.2026").?.day);
    try std.testing.expectEqual(@as(u16, 2026), parseAnyDate("31.12.26").?.year);
    try std.testing.expectEqual(@as(u8, 12), parseAnyDate("2026-12-31 10:00:00").?.month);
    try std.testing.expectEqual(@as(u8, 12), parseAnyDate("31/12/2026").?.month);
    try std.testing.expect(parseAnyDate("Buchungstag") == null);
    try std.testing.expect(parseAnyDate("31.13.26") == null);
}

test "splitFields: more than ten columns, quoted separators" {
    var f: [max_cols][]const u8 = undefined;
    const n = splitFields("a;\"b;c\";d;e;f;g;h;i;j;k;l;m", ';', &f);
    try std.testing.expectEqual(@as(usize, 12), n);
    try std.testing.expectEqualStrings("b;c", f[1]);
    try std.testing.expectEqualStrings("m", f[11]);
    try std.testing.expectEqual(@as(usize, 3), splitFields("a,,", ',', &f));
}

test "parseAnyAmount: long numbers, words and thousands separators" {
    try std.testing.expect(parseAnyAmount("DE89370400440532013000") == null);
    try std.testing.expect(parseAnyAmount("REWE 2026") == null);
    try std.testing.expectEqual(@as(i64, 123400), parseAnyAmount("1.234").?);
    try std.testing.expectEqual(@as(i64, 123400), parseAnyAmount("1,234").?);
    try std.testing.expectEqual(@as(i64, -1050), parseAnyAmount("-10,50 \xe2\x82\xac").?);
    try std.testing.expectEqual(@as(i64, 1050), parseAnyAmount("10.50\xc2\xa0EUR").?);
}

test "guessMapping: an IBAN column before an unnamed amount doesn't crash" {
    const csv = "Konto;Datum;Text;Wert\nDE89370400440532013000;01.12.2026;Miete;-800,00\nDE89370400440532013000;02.12.2026;Strom;-50,00\n";
    const m = guessMapping(csv, findHeader(csv).?);
    try std.testing.expectEqual(@as(u8, 1), m.date);
    try std.testing.expectEqual(@as(u8, 3), m.amount);
}

test "findHeader: rows ending in a separator" {
    const h = findHeader("Datum;Text;Betrag;\n01.12.2026;Miete;-800,00;\n").?;
    try std.testing.expectEqual(@as(u32, 0), h.line);
    try std.testing.expectEqual(@as(u8, 3), h.fields);
}

test "legacy DKB is not N26, and an unknown file with a header gives no rows" {
    const dkb = "\"Kontonummer:\";\"DE00 1203 0000\";\n\n\"Buchungstag\";\"Wertstellung\";\"Buchungstext\";\"Auftraggeber / Beguenstigter\";\"Verwendungszweck\";\"Kontonummer\";\"BLZ\";\"Betrag (EUR)\";\n" ++
        "\"01.12.2026\";\"01.12.2026\";\"Lastschrift\";\"Gruenstrom\";\"Strom\";\"DE001\";\"XXX\";\"-54,00\";\n";
    try std.testing.expectEqual(CsvFormat.unknown, detectCsvFormat(dkb));
    var txns: [4]Transaction = undefined;
    var result: ImportResult = undefined;
    _ = parseCsv(dkb, &txns, &result);
    try std.testing.expectEqual(@as(u32, 0), result.imported);
    try std.testing.expect(findHeader(dkb) != null);
}

test "N26 with a line above the header" {
    const csv = "N26 export\n\"Booking Date\",\"Partner Name\",\"Payment Reference\",\"Amount (EUR)\"\n\"2026-11-03\",\"REWE\",\"-\",\"-23.45\"\n";
    var txns: [2]Transaction = undefined;
    var result: ImportResult = undefined;
    try std.testing.expectEqual(CsvFormat.n26, parseCsv(csv, &txns, &result));
    try std.testing.expectEqual(@as(u32, 1), result.imported);
    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(i64, -2345), txns[0].amount_cents);
}
