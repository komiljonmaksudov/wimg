const std = @import("std");
const types = @import("types.zig");
const parser = @import("parser.zig");
const booking = @import("booking.zig");

const Transaction = types.Transaction;
const Date = types.Date;

pub const CamtResult = struct {
    count: u32,
    errors: u32,
    closing_balance: i64 = 0, // cents
    closing_balance_date: u32 = 0, // YYYYMMDD of the closing balance (0 = unknown)
};

/// Parse CAMT XML (camt.052/053) into Transaction structs.
/// This intentionally supports the most common statement entry tags only.
pub fn parseCamt(data: []const u8, account: []const u8, out: []Transaction) CamtResult {
    return parseCamtMode(data, account, out, false, false);
}

/// Booked entries dated by value date (ValDt) like MT940's :61:, for a bank
/// fetched as CAMT next to MT940 history: same dates, so twins can be matched.
pub fn parseCamtValueDated(data: []const u8, account: []const u8, out: []Transaction) CamtResult {
    return parseCamtMode(data, account, out, false, true);
}

/// Not-yet-booked entries (HICAZ DE 4): every entry counts, and one without a
/// booking date falls back to its value date.
pub fn parseCamtPending(data: []const u8, account: []const u8, out: []Transaction) CamtResult {
    return parseCamtMode(data, account, out, true, false);
}

/// `<Sts>PDNG</Sts>` (camt.052/053 v2) or `<Sts><Cd>PDNG</Cd></Sts>` (v8+).
fn isPendingEntry(entry: []const u8) bool {
    const sts = extractTagText(entry, "Sts") orelse return false;
    return std.mem.indexOf(u8, sts, "PDNG") != null;
}

fn parseCamtMode(data: []const u8, account: []const u8, out: []Transaction, pending: bool, value_date: bool) CamtResult {
    var result = CamtResult{ .count = 0, .errors = 0 };
    if (data.len == 0 or out.len == 0) return result;

    // <CreDtTm>2026-11-14T12:13:00</CreDtTm> of the message or report.
    const report_date: ?[]const u8 = if (extractTagText(data, "CreDtTm")) |t| (if (t.len >= 10) t[0..10] else null) else null;

    var pos: usize = 0;
    while (result.count < out.len) {
        const start = findEntryStart(data, pos) orelse break;
        const end_rel = std.mem.indexOfPos(u8, data, start, "</Ntry>") orelse break;
        const end = end_rel + "</Ntry>".len;
        const entry = data[start..end];
        pos = end;

        // A pending entry is never a booked transaction, wherever the bank put it.
        if (!pending and isPendingEntry(entry)) continue;

        var txn: Transaction = undefined;
        if (!parseEntry(entry, account, &txn, pending, report_date, value_date)) {
            result.errors += 1;
            continue;
        }
        out[result.count] = txn;
        result.count += 1;
    }

    extractClosingBalance(data, &result);

    return result;
}

/// Scan all `<Bal>` blocks for the closing booked balance (Cd=CLBD) and keep
/// the one with the latest date. CAMT places these at statement level, outside
/// the `<Ntry>` entries.
fn extractClosingBalance(data: []const u8, result: *CamtResult) void {
    var search_from: usize = 0;
    while (true) {
        const open = findBalStart(data, search_from) orelse break;
        const end_rel = std.mem.indexOfPos(u8, data, open, "</Bal>") orelse break;
        const end = end_rel + "</Bal>".len;
        const block = data[open..end];
        search_from = end;

        // Only the closing booked balance (CLBD). Match "<Cd>" exactly — a
        // prefix search would also hit "<CdOrPrtry>" and "<CdtDbtInd>".
        const code_start = std.mem.indexOf(u8, block, "<Cd>") orelse continue;
        const code_content = code_start + "<Cd>".len;
        const code_end = std.mem.indexOfPos(u8, block, code_content, "</Cd>") orelse continue;
        const code = std.mem.trim(u8, block[code_content..code_end], " \t\r\n");
        if (!std.mem.eql(u8, code, "CLBD")) continue;

        const amt = extractAmountField(block) orelse continue;
        const abs = parseIsoAmount(amt.text) orelse continue;
        const cdt_dbt = extractTagText(block, "CdtDbtInd") orelse "";
        const is_debit = std.mem.eql(u8, std.mem.trim(u8, cdt_dbt, " \t\r\n"), "DBIT");
        const signed: i64 = if (is_debit) -abs else abs;

        // Date sits in <Dt><Dt>YYYY-MM-DD</Dt></Dt> (or <DtTm>). The generic
        // tag extractor can't cope with the same-name nesting, so just scan from
        // the first <Dt to the first digit and let parseIsoDate read the date.
        var bal_date: u32 = 0;
        if (std.mem.indexOf(u8, block, "<Dt")) |dt_pos| {
            var i = dt_pos;
            while (i < block.len and (block[i] < '0' or block[i] > '9')) : (i += 1) {}
            if (parseIsoDate(block[i..])) |d| {
                bal_date = @as(u32, d.year) * 10000 + @as(u32, d.month) * 100 + @as(u32, d.day);
            }
        }

        if (bal_date >= result.closing_balance_date) {
            result.closing_balance = signed;
            result.closing_balance_date = bal_date;
        }
    }
}

fn findBalStart(data: []const u8, from: usize) ?usize {
    const direct = std.mem.indexOfPos(u8, data, from, "<Bal>");
    const with_attrs = std.mem.indexOfPos(u8, data, from, "<Bal ");
    return switch (direct != null and with_attrs != null) {
        true => @min(direct.?, with_attrs.?),
        false => direct orelse with_attrs,
    };
}

fn parseEntry(entry: []const u8, account: []const u8, out_txn: *Transaction, pending: bool, report_date: ?[]const u8, value_date: bool) bool {
    const amount = extractAmountField(entry) orelse return false;
    const amount_abs = parseIsoAmount(amount.text) orelse return false;

    const cdt_dbt = extractTagText(entry, "CdtDbtInd") orelse "";
    const is_debit = std.mem.eql(u8, cdt_dbt, "DBIT");
    out_txn.amount_cents = if (is_debit) -amount_abs else amount_abs;

    // Pending entries may carry no date at all (Comdirect camt.052.001.08):
    // then they count as of the report's creation date, i.e. the fetch day.
    const date_block = (if (value_date) extractTagText(entry, "ValDt") else null) orelse
        extractTagText(entry, "BookgDt") orelse
        (if (pending) extractTagText(entry, "ValDt") else null);
    const dt = if (date_block) |blk|
        (extractTagText(blk, "Dt") orelse extractTagText(blk, "DtTm") orelse return false)
    else if (pending) (report_date orelse return false) else return false;
    out_txn.date = parseIsoDate(dt) orelse return false;

    var ustrd_buf: [512]u8 = undefined;
    const ustrd = extractAllUstrd(entry, &ustrd_buf);
    const desc = if (ustrd.len > 0)
        ustrd
    else
        (extractTagText(entry, "AddtlNtryInf") orelse "CAMT Buchung");
    // A pending card payment without any date (Comdirect) got the report's date,
    // i.e. the day of the fetch. Its text carries the moment of payment
    // ("…Wuppertal DE 2026-11-14T15:24:15"): use that day when it is plausible
    // (not after the report, at most 30 days before it).
    if (pending and date_block == null) {
        if (paymentDateInText(desc)) |paid| {
            if (dateOrdinal(paid) <= dateOrdinal(out_txn.date) and dateOrdinal(out_txn.date) - dateOrdinal(paid) <= 30) out_txn.date = paid;
        }
    }
    // Stored as the bank sent it (cut words, "&amp;"): recurring and salary
    // keys come from this text. Matching bridges the cuts (categories.zig),
    // the JSON for the apps decodes the entities (booking.unescapeXml).
    var clean_buf: [256]u8 = undefined;
    const clean = cleanText(desc, &clean_buf);
    var named: [256]u8 = undefined;
    const text = withPartyName(entry, is_debit, clean, &named);
    out_txn.description_len = @intCast(parser.toUtf8(&out_txn.description, text));

    setCurrency(out_txn, amount.ccy);
    out_txn.category = .uncategorized;
    parser.setAccount(out_txn, account);
    // Hash the raw bytes, not the UTF-8 text (same rule as MT940).
    out_txn.id = parser.computeHash(out_txn.date, clean, out_txn.amount_cents, account);
    return true;
}

/// Trimmed, without NUL and other C0 control bytes (see mt940.zig
/// finalizeTxnDescription: the same JSONDecoder pitfall), never empty.
fn cleanText(desc: []const u8, out: *[256]u8) []const u8 {
    const trimmed = std.mem.trim(u8, desc, " \t\r\n");
    const effective = if (trimmed.len > 0) trimmed else "CAMT Buchung";
    const cap = @min(effective.len, out.len);
    var written: usize = 0;
    for (effective[0..cap]) |b| {
        if (b == 0) continue;
        if (b < 0x20 and b != '\t' and b != '\n' and b != '\r') continue;
        out[written] = b;
        written += 1;
    }
    return out[0..written];
}

/// The payee (debit) or payer (credit) by name goes in front of the text,
/// "NAME · text" (`booking.name_sep`), when the text alone doesn't say who it
/// is: Comdirect sends the Arbeitsagentur's payment as "022L582871/39101/7002
/// 26.11.26-…" with "BUNDESAGENTUR FÜR ARBEIT-SERVICE-HAUS" in RltdPties.
/// Left out for card payments (the text names the shop, in nicer case), when the
/// text already starts with the name, and for payment services in between
/// (Klarna: "Purchase at Hetzner" says more than "KLARNA BANK AB"). The id is
/// still hashed from the text alone, so earlier fetches keep their ids.
fn withPartyName(entry: []const u8, is_debit: bool, text: []const u8, out: *[256]u8) []const u8 {
    const rp = extractTagText(entry, "RltdPties") orelse return text;
    const open = if (is_debit) "<Cdtr>" else "<Dbtr>";
    const close = if (is_debit) "</Cdtr>" else "</Dbtr>";
    const s = std.mem.indexOf(u8, rp, open) orelse return text;
    const e = std.mem.indexOfPos(u8, rp, s, close) orelse return text;
    const raw = extractTagText(rp[s..e], "Nm") orelse return text;
    var nb: [160]u8 = undefined;
    const name = cleanName(raw, &nb);
    if (name.len == 0) return text;
    if (std.mem.eql(u8, booking.kind(text), "Karte")) return text;
    if (std.ascii.findIgnoreCase(name, "KLARNA") != null) return text;
    // PayPal too: "Ihr Einkauf bei Apple Services" names the shop.
    if (std.ascii.findIgnoreCase(name, "PAYPAL") != null) return text;
    const first = name[0 .. std.mem.indexOfScalar(u8, name, ' ') orelse name.len];
    if (text.len >= first.len and std.ascii.eqlIgnoreCase(text[0..first.len], first)) return text;
    const sep = booking.name_sep;
    if (name.len + sep.len >= out.len) return text;
    @memcpy(out[0..name.len], name);
    @memcpy(out[name.len .. name.len + sep.len], sep);
    const rest = @min(text.len, out.len - name.len - sep.len);
    @memcpy(out[name.len + sep.len .. name.len + sep.len + rest], text[0..rest]);
    return out[0 .. name.len + sep.len + rest];
}

/// XML entities decoded, whitespace runs made one space. Comdirect also cuts
/// names into 27-character pieces joined by a space ("ARBEIT-SE RVICE-HAUS",
/// "ET C IE"); its names are all upper case, so only an upper-case name loses a
/// space found at character 27, 55, … (another bank's mixed-case name keeps it).
fn cleanName(raw: []const u8, out: *[160]u8) []const u8 {
    var dec: [160]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    const entities = [_][2][]const u8{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&apos;", "'" } };
    outer: while (i < raw.len and n < dec.len) {
        if (raw[i] == '&') for (entities) |ent| if (std.mem.startsWith(u8, raw[i..], ent[0])) {
            dec[n] = ent[1][0];
            n += 1;
            i += ent[0].len;
            continue :outer;
        };
        dec[n] = if (raw[i] < 0x20) ' ' else raw[i];
        n += 1;
        i += 1;
    }
    var upper = true;
    for (dec[0..n]) |ch| if (std.ascii.isLower(ch)) {
        upper = false;
        break;
    };
    var w: usize = 0;
    var chars: usize = 0; // characters (UTF-8 lead bytes) of the bank's text so far
    for (dec[0..n]) |ch| {
        const is_char = (ch & 0xC0) != 0x80;
        defer if (is_char) {
            chars += 1;
        };
        if (ch == ' ') {
            if (upper and chars > 0 and chars % 28 == 27) continue; // the piece break
            if (w == 0 or out[w - 1] == ' ') continue;
        }
        out[w] = ch;
        w += 1;
    }
    while (w > 0 and out[w - 1] == ' ') w -= 1;
    return out[0..w];
}

const AmountField = struct {
    text: []const u8,
    ccy: ?[]const u8,
};

fn extractAmountField(entry: []const u8) ?AmountField {
    const open_prefix = "<Amt";
    const start = std.mem.indexOf(u8, entry, open_prefix) orelse return null;
    var open_end = start + open_prefix.len;
    while (open_end < entry.len and entry[open_end] != '>') : (open_end += 1) {}
    if (open_end >= entry.len) return null;

    const close = "</Amt>";
    const content_start = open_end + 1;
    const content_end = std.mem.indexOfPos(u8, entry, content_start, close) orelse return null;
    const content = entry[content_start..content_end];
    const open_tag = entry[start .. open_end + 1];

    return .{
        .text = content,
        .ccy = extractAttributeValue(open_tag, "Ccy"),
    };
}

fn extractAttributeValue(tag_text: []const u8, attr_name: []const u8) ?[]const u8 {
    var pattern_buf: [32]u8 = undefined;
    if (attr_name.len + 2 > pattern_buf.len) return null;
    @memcpy(pattern_buf[0..attr_name.len], attr_name);
    pattern_buf[attr_name.len] = '=';
    pattern_buf[attr_name.len + 1] = '"';
    const pattern = pattern_buf[0 .. attr_name.len + 2];

    const start = std.mem.indexOf(u8, tag_text, pattern) orelse return null;
    const value_start = start + pattern.len;
    const value_end_rel = std.mem.indexOfPos(u8, tag_text, value_start, "\"") orelse return null;
    if (value_end_rel <= value_start) return null;
    return tag_text[value_start..value_end_rel];
}

fn setCurrency(txn: *Transaction, ccy: ?[]const u8) void {
    const selected = ccy orelse "EUR";
    if (selected.len == 3) {
        @memcpy(txn.currency[0..3], selected[0..3]);
    } else {
        txn.currency = "EUR".*;
    }
}

fn extractAllUstrd(entry: []const u8, out_buf: *[512]u8) []const u8 {
    const open_prefix = "<Ustrd";
    const close = "</Ustrd>";
    var search_from: usize = 0;
    var out_len: usize = 0;

    while (true) {
        const start = std.mem.indexOfPos(u8, entry, search_from, open_prefix) orelse break;
        var open_end = start + open_prefix.len;
        while (open_end < entry.len and entry[open_end] != '>') : (open_end += 1) {}
        if (open_end >= entry.len) break;

        const content_start = open_end + 1;
        const content_end = std.mem.indexOfPos(u8, entry, content_start, close) orelse break;
        const content_trimmed = std.mem.trim(u8, entry[content_start..content_end], " \t\r\n");

        if (content_trimmed.len > 0) {
            if (out_len > 0 and out_len < out_buf.len) {
                out_buf[out_len] = ' ';
                out_len += 1;
            }
            const copy_len = @min(content_trimmed.len, out_buf.len - out_len);
            @memcpy(out_buf[out_len .. out_len + copy_len], content_trimmed[0..copy_len]);
            out_len += copy_len;
            if (copy_len < content_trimmed.len) break;
        }

        search_from = content_end + close.len;
    }

    return out_buf[0..out_len];
}

fn findEntryStart(data: []const u8, from: usize) ?usize {
    const direct = std.mem.indexOfPos(u8, data, from, "<Ntry>");
    const with_attrs = std.mem.indexOfPos(u8, data, from, "<Ntry ");
    return switch (direct != null and with_attrs != null) {
        true => @min(direct.?, with_attrs.?),
        false => direct orelse with_attrs,
    };
}

fn extractTagText(haystack: []const u8, tag_name: []const u8) ?[]const u8 {
    var open_prefix_buf: [32]u8 = undefined;
    var close_buf: [40]u8 = undefined;
    if (tag_name.len + 1 > open_prefix_buf.len) return null;
    if (tag_name.len + 3 > close_buf.len) return null;

    open_prefix_buf[0] = '<';
    @memcpy(open_prefix_buf[1 .. 1 + tag_name.len], tag_name);
    const open_prefix = open_prefix_buf[0 .. tag_name.len + 1];

    close_buf[0] = '<';
    close_buf[1] = '/';
    @memcpy(close_buf[2 .. 2 + tag_name.len], tag_name);
    close_buf[2 + tag_name.len] = '>';
    const close = close_buf[0 .. tag_name.len + 3];

    const start = std.mem.indexOf(u8, haystack, open_prefix) orelse return null;
    var open_end = start + open_prefix.len;
    while (open_end < haystack.len and haystack[open_end] != '>') : (open_end += 1) {}
    if (open_end >= haystack.len) return null;
    const content_start = open_end + 1;

    const end_rel = std.mem.indexOfPos(u8, haystack, content_start, close) orelse return null;
    return haystack[content_start..end_rel];
}

/// The payment day in a booking text: "YYYY-MM-DDTHH:MM" (Comdirect) or the
/// German "DD.MM.YYYY" (many Sparkassen and Volksbanken: "14.11.2026, 15.24 Uhr").
/// The caller only uses it for a pending entry without a date, within 30 days.
fn paymentDateInText(text: []const u8) ?Date {
    if (isoTimestampInText(text)) |d| return d;
    if (text.len < 10) return null;
    var j: usize = 0;
    while (j + 10 <= text.len) : (j += 1) {
        const t = text[j .. j + 10];
        if (j > 0 and std.ascii.isDigit(text[j - 1])) continue;
        if (t[2] != '.' or t[5] != '.') continue;
        if (!(std.ascii.isDigit(t[0]) and std.ascii.isDigit(t[1]) and std.ascii.isDigit(t[3]) and std.ascii.isDigit(t[4]) and
            std.ascii.isDigit(t[6]) and std.ascii.isDigit(t[7]) and std.ascii.isDigit(t[8]) and std.ascii.isDigit(t[9]))) continue;
        if (j + 10 < text.len and std.ascii.isDigit(text[j + 10])) continue;
        const day = std.fmt.parseInt(u8, t[0..2], 10) catch continue;
        const month = std.fmt.parseInt(u8, t[3..5], 10) catch continue;
        const year = std.fmt.parseInt(u16, t[6..10], 10) catch continue;
        if (month >= 1 and month <= 12 and day >= 1 and day <= 31) return .{ .year = year, .month = month, .day = day };
    }
    return null;
}

fn isoTimestampInText(text: []const u8) ?Date {
    if (text.len < 16) return null;
    var i: usize = 0;
    while (i + 16 <= text.len) : (i += 1) {
        const t = text[i .. i + 16];
        if (t[4] == '-' and t[7] == '-' and t[10] == 'T' and t[13] == ':' and
            std.ascii.isDigit(t[0]) and std.ascii.isDigit(t[3]) and std.ascii.isDigit(t[5]) and
            std.ascii.isDigit(t[8]) and std.ascii.isDigit(t[9]) and std.ascii.isDigit(t[11]) and std.ascii.isDigit(t[14]))
        {
            const d = parseIsoDate(t[0..10]) orelse continue;
            if (d.month >= 1 and d.month <= 12 and d.day >= 1 and d.day <= 31) return d;
        }
    }
    return null;
}

/// Days since a fixed epoch, for comparing and subtracting dates.
fn dateOrdinal(d: Date) i64 {
    // Days from civil (Howard Hinnant), proleptic Gregorian.
    const y: i64 = @as(i64, d.year) - @as(i64, if (d.month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = d.month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + @as(i64, d.day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe;
}

fn parseIsoDate(raw: []const u8) ?Date {
    if (raw.len >= 10 and raw[4] == '-' and raw[7] == '-') {
        const year = std.fmt.parseInt(u16, raw[0..4], 10) catch return null;
        const month = std.fmt.parseInt(u8, raw[5..7], 10) catch return null;
        const day = std.fmt.parseInt(u8, raw[8..10], 10) catch return null;
        return .{ .year = year, .month = month, .day = day };
    }
    if (raw.len >= 8) {
        const year = std.fmt.parseInt(u16, raw[0..4], 10) catch return null;
        const month = std.fmt.parseInt(u8, raw[4..6], 10) catch return null;
        const day = std.fmt.parseInt(u8, raw[6..8], 10) catch return null;
        return .{ .year = year, .month = month, .day = day };
    }
    return null;
}

fn parseIsoAmount(raw: []const u8) ?i64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    var whole: i64 = 0;
    var frac: i64 = 0;
    var frac_digits: u8 = 0;
    var seen_sep = false;
    var negative = false;

    var i: usize = 0;
    if (s[0] == '-') {
        negative = true;
        i = 1;
    }

    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (ch == '.' or ch == ',') {
            if (seen_sep) return null;
            seen_sep = true;
            continue;
        }
        if (ch < '0' or ch > '9') return null;
        const digit: i64 = @intCast(ch - '0');
        if (!seen_sep) {
            whole = whole * 10 + digit;
        } else if (frac_digits < 2) {
            frac = frac * 10 + digit;
            frac_digits += 1;
        }
    }

    if (frac_digits == 1) frac *= 10;
    var cents = whole * 100 + frac;
    if (negative) cents = -cents;
    return cents;
}

test "parseCamt basic entry" {
    const xml =
        "<Document><BkToCstmrStmt><Stmt>" ++
        "<Ntry><Amt Ccy=\"EUR\">12.34</Amt><CdtDbtInd>DBIT</CdtDbtInd><BookgDt><Dt>2026-03-18</Dt></BookgDt><AddtlNtryInf>Kartenzahlung</AddtlNtryInf></Ntry>" ++
        "</Stmt></BkToCstmrStmt></Document>";
    var txns: [4]Transaction = undefined;
    const res = parseCamt(xml, "Comdirect", &txns);
    try std.testing.expectEqual(@as(u32, 1), res.count);
    try std.testing.expectEqual(@as(u32, 0), res.errors);
    try std.testing.expectEqual(@as(i64, -1234), txns[0].amount_cents);
    try std.testing.expectEqual(@as(u16, 2026), txns[0].date.year);
    try std.testing.expectEqualStrings("EUR", txns[0].currency[0..]);
}

test "parseCamt prefers Ustrd description" {
    const xml =
        "<Document><BkToCstmrStmt><Stmt>" ++
        "<Ntry><Amt Ccy=\"EUR\">500.00</Amt><CdtDbtInd>CRDT</CdtDbtInd><BookgDt><Dt>2026-03-17</Dt></BookgDt><RmtInf><Ustrd>Gehalt Maerz</Ustrd></RmtInf></Ntry>" ++
        "</Stmt></BkToCstmrStmt></Document>";
    var txns: [2]Transaction = undefined;
    const res = parseCamt(xml, "Comdirect", &txns);
    try std.testing.expectEqual(@as(u32, 1), res.count);
    try std.testing.expectEqualStrings("Gehalt Maerz", txns[0].descriptionSlice());
}

test "parseCamt concatenates multiple Ustrd tags" {
    const xml =
        "<Document><BkToCstmrStmt><Stmt>" ++
        "<Ntry><Amt Ccy=\"EUR\">15.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><BookgDt><Dt>2026-03-19</Dt></BookgDt><RmtInf><Ustrd>Teil eins</Ustrd><Ustrd>Teil zwei</Ustrd></RmtInf></Ntry>" ++
        "</Stmt></BkToCstmrStmt></Document>";
    var txns: [2]Transaction = undefined;
    const res = parseCamt(xml, "Comdirect", &txns);
    try std.testing.expectEqual(@as(u32, 1), res.count);
    try std.testing.expectEqualStrings("Teil eins Teil zwei", txns[0].descriptionSlice());
}

test "parseCamt extracts CLBD closing balance" {
    const xml =
        "<Document><BkToCstmrStmt><Stmt>" ++
        "<Bal><Tp><CdOrPrtry><Cd>OPBD</Cd></CdOrPrtry></Tp><Amt Ccy=\"EUR\">100.00</Amt><CdtDbtInd>CRDT</CdtDbtInd><Dt><Dt>2026-06-01</Dt></Dt></Bal>" ++
        "<Bal><Tp><CdOrPrtry><Cd>CLBD</Cd></CdOrPrtry></Tp><Amt Ccy=\"EUR\">265.71</Amt><CdtDbtInd>CRDT</CdtDbtInd><Dt><Dt>2026-06-23</Dt></Dt></Bal>" ++
        "<Ntry><Amt Ccy=\"EUR\">12.34</Amt><CdtDbtInd>DBIT</CdtDbtInd><BookgDt><Dt>2026-06-18</Dt></BookgDt><AddtlNtryInf>Test</AddtlNtryInf></Ntry>" ++
        "</Stmt></BkToCstmrStmt></Document>";
    var txns: [4]Transaction = undefined;
    const res = parseCamt(xml, "Comdirect", &txns);
    try std.testing.expectEqual(@as(u32, 1), res.count);
    try std.testing.expectEqual(@as(i64, 26571), res.closing_balance);
    try std.testing.expectEqual(@as(u32, 20260623), res.closing_balance_date);
}

test "parseCamt handles debit closing balance" {
    const xml =
        "<Document><BkToCstmrStmt><Stmt>" ++
        "<Bal><Tp><CdOrPrtry><Cd>CLBD</Cd></CdOrPrtry></Tp><Amt Ccy=\"EUR\">50.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><Dt><Dt>2026-06-23</Dt></Dt></Bal>" ++
        "</Stmt></BkToCstmrStmt></Document>";
    var txns: [1]Transaction = undefined;
    const res = parseCamt(xml, "Comdirect", &txns);
    try std.testing.expectEqual(@as(i64, -5000), res.closing_balance);
}

test "parseCamt reads Amt Ccy attribute" {
    const xml =
        "<Document><BkToCstmrStmt><Stmt>" ++
        "<Ntry><Amt Ccy=\"USD\">1.00</Amt><CdtDbtInd>CRDT</CdtDbtInd><BookgDt><Dt>2026-03-20</Dt></BookgDt><AddtlNtryInf>Test</AddtlNtryInf></Ntry>" ++
        "</Stmt></BkToCstmrStmt></Document>";
    var txns: [1]Transaction = undefined;
    const res = parseCamt(xml, "Comdirect", &txns);
    try std.testing.expectEqual(@as(u32, 1), res.count);
    try std.testing.expectEqualStrings("USD", txns[0].currency[0..]);
}

test "booked parse skips entries the bank marks as pending" {
    const xml =
        "<Document><Ntry><Amt Ccy=\"EUR\">10.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>BOOK</Cd></Sts><BookgDt><Dt>2026-11-10</Dt></BookgDt><AddtlNtryInf>Gebucht</AddtlNtryInf></Ntry>" ++
        "<Ntry><Amt Ccy=\"EUR\">5.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts><ValDt><Dt>2026-11-12</Dt></ValDt><AddtlNtryInf>Vorgemerkt</AddtlNtryInf></Ntry></Document>";
    var out: [4]Transaction = undefined;
    const r = parseCamt(xml, "acc", &out);
    try std.testing.expectEqual(@as(u32, 1), r.count);
    try std.testing.expectEqual(@as(u32, 0), r.errors);
    try std.testing.expectEqualStrings("Gebucht", out[0].descriptionSlice());
}

test "pending parse reads entries without booking date via value date" {
    const xml =
        "<Document><Ntry><Amt Ccy=\"EUR\">5.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts>PDNG</Sts><ValDt><Dt>2026-11-12</Dt></ValDt><AddtlNtryInf>Vorgemerkt</AddtlNtryInf></Ntry></Document>";
    var out: [4]Transaction = undefined;
    const r = parseCamtPending(xml, "acc", &out);
    try std.testing.expectEqual(@as(u32, 1), r.count);
    try std.testing.expectEqual(@as(i64, -500), out[0].amount_cents);
    try std.testing.expectEqual(@as(u16, 12), @as(u16, out[0].date.day));
}

test "pending entries without any date take the report's creation date (Comdirect)" {
    const xml =
        "<Document><BkToCstmrAcctRpt><GrpHdr><MsgId>1</MsgId><CreDtTm>2026-11-14T12:13:00.0+01:00</CreDtTm></GrpHdr><Rpt>" ++
        "<Ntry><Amt Ccy=\"EUR\">89.90</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts>" ++
        "<NtryDtls><TxDtls><RmtInf><Ustrd>KARTENZAHLUNG MUSTERLADEN</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry>" ++
        "</Rpt></BkToCstmrAcctRpt></Document>";
    var out: [4]Transaction = undefined;
    const r = parseCamtPending(xml, "acc", &out);
    try std.testing.expectEqual(@as(usize, 1), r.count);
    try std.testing.expectEqual(@as(i64, -8990), out[0].amount_cents);
    try std.testing.expectEqual(@as(u16, 2026), out[0].date.year);
    try std.testing.expectEqual(@as(u8, 14), out[0].date.day);
    // A booked entry still needs its own date.
    const booked = parseCamt(xml, "acc", &out);
    try std.testing.expectEqual(@as(usize, 0), booked.count);
}

test "value-dated CAMT takes ValDt like MT940, BookgDt when there is none" {
    const xml = "<Document><Ntry><Amt Ccy=\"EUR\">4.20</Amt><CdtDbtInd>DBIT</CdtDbtInd><BookgDt><Dt>2026-11-16</Dt></BookgDt><ValDt><Dt>2026-11-13</Dt></ValDt><AddtlNtryInf>Karte</AddtlNtryInf></Ntry>" ++
        "<Ntry><Amt Ccy=\"EUR\">9.99</Amt><CdtDbtInd>DBIT</CdtDbtInd><BookgDt><Dt>2026-11-15</Dt></BookgDt><AddtlNtryInf>Abo</AddtlNtryInf></Ntry></Document>";
    var out: [4]Transaction = undefined;
    const r = parseCamtValueDated(xml, "Bank", &out);
    try std.testing.expectEqual(@as(usize, 2), r.count);
    try std.testing.expectEqual(@as(u8, 13), out[0].date.day);
    try std.testing.expectEqual(@as(u8, 15), out[1].date.day);
    const booked = parseCamt(xml, "Bank", &out);
    try std.testing.expectEqual(@as(usize, 2), booked.count);
    try std.testing.expectEqual(@as(u8, 16), out[0].date.day);
}

test "pending without a date takes the payment day from its text, not the fetch day" {
    const xml = "<Document><CreDtTm>2026-11-15T09:12:00</CreDtTm>" ++
        "<Ntry><Amt Ccy=\"EUR\">4.02</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts><NtryDtls><TxDtls><RmtInf><Ustrd>Netto Marken-Discount Wuppertal DE</Ustrd><Ustrd>2026-11-14T15:24:15</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry>" ++
        "<Ntry><Amt Ccy=\"EUR\">9.99</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts><NtryDtls><TxDtls><RmtInf><Ustrd>Lastschrift ohne Zeit</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry>" ++
        "<Ntry><Amt Ccy=\"EUR\">1.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts><NtryDtls><TxDtls><RmtInf><Ustrd>Vertrag 2025-01-01T00:00 Referenz</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry></Document>";
    var out: [4]Transaction = undefined;
    const r = parseCamtPending(xml, "Bank", &out);
    try std.testing.expectEqual(@as(usize, 3), r.count);
    try std.testing.expectEqual(@as(u8, 14), out[0].date.day); // paid on the 14th
    try std.testing.expectEqual(@as(u8, 15), out[1].date.day); // no time in the text: fetch day
    try std.testing.expectEqual(@as(u8, 15), out[2].date.day); // a date far back is not a payment time
    try std.testing.expectEqual(@as(u16, 2026), out[2].date.year);
}

test "pending payment day in the German form (Sparkasse/Volksbank card text)" {
    const xml = "<Document><CreDtTm>2026-11-16T08:00:00</CreDtTm>" ++
        "<Ntry><Amt Ccy=\"EUR\">12.50</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts><NtryDtls><TxDtls><RmtInf><Ustrd>REWE SAGT DANKE Datum 14.11.2026, 15.24 Uhr</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry></Document>";
    var out: [2]Transaction = undefined;
    const r = parseCamtPending(xml, "Bank", &out);
    try std.testing.expectEqual(@as(usize, 1), r.count);
    try std.testing.expectEqual(@as(u8, 14), out[0].date.day);
    try std.testing.expectEqual(@as(u8, 11), out[0].date.month);
}

fn camtEntry(comptime sign: []const u8, comptime amt: []const u8, comptime party: []const u8, comptime ustrd: []const u8) []const u8 {
    // A comptime const lives in static memory; returning the bare `++` array
    // would slice a stack temporary (garbage in ReleaseFast).
    const side = comptime if (std.mem.eql(u8, sign, "DBIT")) "Cdtr" else "Dbtr";
    const xml = comptime "<Document><BkToCstmrStmt><Stmt><Ntry><Amt Ccy=\"EUR\">" ++ amt ++ "</Amt><CdtDbtInd>" ++ sign ++ "</CdtDbtInd><BookgDt><Dt>2026-11-30</Dt></BookgDt>" ++
        "<NtryDtls><TxDtls><RltdPties><" ++ side ++ "><Pty><Nm>" ++ party ++ "</Nm></Pty></" ++ side ++ "><" ++ side ++ "Acct><Id><IBAN>DE00</IBAN></Id></" ++ side ++ "Acct></RltdPties>" ++
        "<RmtInf><Ustrd>" ++ ustrd ++ "</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry></Stmt></BkToCstmrStmt></Document>";
    return xml;
}

fn parseOne(xml: []const u8) !Transaction {
    var txns: [1]Transaction = undefined;
    const res = parseCamt(xml, "Comdirect", &txns);
    try std.testing.expectEqual(@as(u32, 1), res.count);
    return txns[0];
}

test "a reference-only text gets the payer's name in front, the id stays the text's" {
    // Comdirect cuts names into 27-character pieces: "ARBEIT-SE RVICE-HAUS".
    const t = try parseOne(camtEntry("CRDT", "265.35", "MUSTERAMT FÜR BEISPIEL-SERV ICE-HAUS", "012X345678/12345/6789 26.11.26-30.11.26"));
    try std.testing.expectEqualStrings("MUSTERAMT FÜR BEISPIEL-SERVICE-HAUS · 012X345678/12345/6789 26.11.26-30.11.26", t.descriptionSlice());
    try std.testing.expectEqualStrings("MUSTERAMT FÜR BEISPIEL-SERVICE-HAUS", booking.displayTitle(t.descriptionSlice()));
    const plain = try parseOne("<Document><BkToCstmrStmt><Stmt><Ntry><Amt Ccy=\"EUR\">265.35</Amt><CdtDbtInd>CRDT</CdtDbtInd><BookgDt><Dt>2026-11-30</Dt></BookgDt><RmtInf><Ustrd>012X345678/12345/6789 26.11.26-30.11.26</Ustrd></RmtInf></Ntry></Stmt></BkToCstmrStmt></Document>");
    try std.testing.expectEqualStrings(&plain.id, &t.id);
}

test "debits take the payee; piece breaks and entities are repaired" {
    const t = try parseOne(camtEntry("DBIT", "21.99", "BEISPIEL KRANKENVERSICHERUNG  AG &amp; CO", "Kd.0000000000 Wir sagen Danke."));
    try std.testing.expectEqualStrings("BEISPIEL KRANKENVERSICHERUNG AG & CO · Kd.0000000000 Wir sagen Danke.", t.descriptionSlice());
}

test "no name in front of card payments, matching texts or Klarna" {
    const card = try parseOne(camtEntry("DBIT", "10.50", "MUSTERCAFE", "Mustercafe, Musterstadt  DE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung"));
    try std.testing.expectEqualStrings("Mustercafe, Musterstadt  DE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung", card.descriptionSlice());
    const same = try parseOne(camtEntry("DBIT", "29.33", "BEISPIEL VERSICHERUNG AG", "BEISPIEL Vers. AG Beitrag 12/2026"));
    try std.testing.expectEqualStrings("BEISPIEL Vers. AG Beitrag 12/2026", same.descriptionSlice());
    const klarna = try parseOne(camtEntry("DBIT", "10.11", "KLARNA BANK AB", "Purchase at Beispiel Hosting End-to-End-Ref.: 123"));
    try std.testing.expectEqualStrings("Purchase at Beispiel Hosting", booking.displayTitle(klarna.descriptionSlice()));
}

test "a mixed-case name keeps its space at character 27" {
    const t = try parseOne(camtEntry("CRDT", "50.00", "Stadtwerke Musterstadt Ost Energie GmbH", "123456/789"));
    try std.testing.expectEqualStrings("Stadtwerke Musterstadt Ost Energie GmbH · 123456/789", t.descriptionSlice());
}

fn ustrdEntry(comptime party: []const u8, comptime lines: []const u8) []const u8 {
    const xml = comptime "<Document><BkToCstmrStmt><Stmt><Ntry><Amt Ccy=\"EUR\">29.33</Amt><CdtDbtInd>DBIT</CdtDbtInd><BookgDt><Dt>2026-12-01</Dt></BookgDt>" ++
        "<NtryDtls><TxDtls><RltdPties><Cdtr><Pty><Nm>" ++ party ++ "</Nm></Pty></Cdtr></RltdPties>" ++
        "<RmtInf>" ++ lines ++ "</RmtInf></TxDtls></NtryDtls></Ntry></Stmt></BkToCstmrStmt></Document>";
    return xml;
}

test "the text is stored as the bank sent it (keys and ids stay what they were)" {
    const lines = "<Ustrd>BEISPIEL Krankenver. AG Versicherun</Ustrd><Ustrd>gsnr. 123456789 &amp; Co</Ustrd>";
    const t = try parseOne(ustrdEntry("BEISPIEL Krankenver. AG", lines));
    try std.testing.expectEqualStrings("BEISPIEL Krankenver. AG Versicherun gsnr. 123456789 &amp; Co", t.descriptionSlice());
}

test "PayPal: no name in front, the shop is the title" {
    const lines = "<Ustrd>1000000000001/PP.0000.PP/. Beispiel</Ustrd><Ustrd>Shop, Ihr Einkauf bei Beispiel Shop</Ustrd>";
    const t = try parseOne(ustrdEntry("PAYPAL EUROPE S.A.R.L. ET CIE S.C.A", lines));
    try std.testing.expectEqualStrings("1000000000001/PP.0000.PP/. Beispiel Shop, Ihr Einkauf bei Beispiel Shop", t.descriptionSlice());
    try std.testing.expectEqualStrings("Beispiel Shop", booking.displayTitle(t.descriptionSlice()));
}
