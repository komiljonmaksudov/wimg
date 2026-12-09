//! The bank error report: an email the user sends themselves (mailto), so the
//! developer learns how a bank they can't test answers. Built here, once for
//! both apps, and scrubbed here: never the PIN, the login name, an IBAN or an
//! account number, whatever the bank's text contains. Nothing is sent by wimg.

const std = @import("std");
const fints = @import("fints.zig");
const banks = @import("banks.zig");

pub const address = "wimg@mail.komiljonmaksudov.com";

/// Copies `text` to `w`, hiding what could identify the user:
/// - from the session: login name, PIN, account holder's name, the account's
///   IBAN and number, the TAN device name (case-insensitive) → "***";
/// - an IBAN (two letters, two digits, 10+ letters/digits, spaces allowed) → "DE**…";
/// - a number of 6+ digits, also written in groups ("0532 0130 00",
///   "1234-5678", "0532/0130") → "***" and its last 2 digits; the bank's own
///   BLZ and dates (20YYMMDD) stay readable.
pub fn scrub(w: *std.Io.Writer, text: []const u8, session: *const fints.FintsSession) !void {
    const ktv = session.account_ktv[0..session.account_ktv_len];
    const secrets = [_][]const u8{
        session.user_id[0..session.user_id_len],
        session.pin[0..session.pin_len],
        session.owner_name[0..session.owner_name_len],
        session.account_iban[0..session.account_iban_len],
        ktv[0 .. std.mem.indexOfScalar(u8, ktv, ':') orelse ktv.len],
        session.tan_medium_name[0..session.tan_medium_name_len],
    };
    const blz = session.blz[0..];
    var i: usize = 0;
    outer: while (i < text.len) {
        for (secrets) |sec| {
            const t = std.mem.trim(u8, sec, " ");
            if (t.len >= 3 and i + t.len <= text.len and std.ascii.eqlIgnoreCase(text[i .. i + t.len], t)) {
                try w.writeAll("***");
                i += t.len;
                continue :outer;
            }
        }
        // IBAN: AA99 then letters/digits, single spaces allowed between groups.
        if (i + 4 <= text.len and std.ascii.isAlphabetic(text[i]) and std.ascii.isAlphabetic(text[i + 1]) and
            std.ascii.isDigit(text[i + 2]) and std.ascii.isDigit(text[i + 3]))
        {
            var j = i + 4;
            var n: usize = 4;
            while (j < text.len) {
                if (std.ascii.isAlphanumeric(text[j])) {
                    n += 1;
                    j += 1;
                } else if (text[j] == ' ' and j + 1 < text.len and std.ascii.isAlphanumeric(text[j + 1])) {
                    j += 1;
                } else break;
            }
            if (n >= 14) {
                try w.writeAll(text[i .. i + 2]);
                try w.writeAll("**…");
                i = j;
                continue;
            }
        }
        if (std.ascii.isDigit(text[i])) {
            // A number, possibly in groups joined by one separator.
            var j = i;
            var digits: [64]u8 = undefined;
            var n: usize = 0;
            while (j < text.len) {
                if (std.ascii.isDigit(text[j])) {
                    if (n < digits.len) digits[n] = text[j];
                    n += 1;
                    j += 1;
                } else if ((text[j] == ' ' or text[j] == '-' or text[j] == '.' or text[j] == '/') and
                    j + 1 < text.len and std.ascii.isDigit(text[j + 1]) and j > i and std.ascii.isDigit(text[j - 1]) and
                    groupable(text, i, j))
                {
                    j += 1;
                } else break;
            }
            const run = text[i..j];
            const plain = digits[0..@min(n, digits.len)];
            if (n >= 6 and !std.mem.eql(u8, run, blz) and !isDate(run)) {
                try w.writeAll("***");
                try w.writeAll(plain[plain.len - 2 ..]);
            } else try w.writeAll(run);
            i = j;
            continue;
        }
        try w.writeByte(text[i]);
        i += 1;
    }
}

/// Groups are joined only when the part before the separator isn't a lone
/// 4-digit FinTS code followed by text ("9050 Die Nachricht…" stays readable):
/// a 4-digit group joins only if more digits follow right after the separator.
fn groupable(text: []const u8, start: usize, sep: usize) bool {
    _ = start;
    var k = sep + 1;
    var n: usize = 0;
    while (k < text.len and std.ascii.isDigit(text[k])) : (k += 1) n += 1;
    return n >= 2;
}

fn isDate(run: []const u8) bool {
    if (run.len != 8 or !std.mem.startsWith(u8, run, "20")) return false;
    for (run) |c| if (!std.ascii.isDigit(c)) return false;
    const m = (run[4] - '0') * 10 + (run[5] - '0');
    const d = (run[6] - '0') * 10 + (run[7] - '0');
    return m >= 1 and m <= 12 and d >= 1 and d <= 31;
}

/// The email body. `app` = "wimg 1.0.6, Android 15", `step` = what failed
/// ("Anmeldung", "TAN", "Abruf"), `blz` = the bank that failed (empty: the
/// session's), `err` = the error text and codes the app got. When the session
/// already belongs to another bank (the user moved on before tapping), the
/// report names the failed bank and leaves out what the other one offers.
pub fn body(w: *std.Io.Writer, session: *const fints.FintsSession, app: []const u8, step: []const u8, blz_in: []const u8, err: []const u8) !void {
    const same = blz_in.len == 0 or std.mem.eql(u8, blz_in, session.blz[0..]);
    const blz = if (same) session.blz[0..] else blz_in;
    const name = if (banks.findByBlz(blz)) |b| b.nameSlice() else "unbekannt";
    try w.writeAll("Hallo,\n\nmeine Bank hat anders geantwortet, als wimg erwartet.\n\n");
    try w.print("Bank: {s} (BLZ {s})\n", .{ name, blz });
    try w.writeAll("Schritt: ");
    try scrub(w, step, session);
    try w.writeAll("\nwimg: ");
    try scrub(w, app, session);
    try w.writeAll("\n\nAntwort der Bank:\n");
    try scrub(w, err, session);
    if (!same) {
        try w.writeAll("\n\n(Die Verbindung gehört inzwischen zu einer anderen Bank; was die Bank anbietet, fehlt deshalb.)\n");
        try w.writeAll("\n(Ohne PIN, Kennung, Kontonummer und Umsätze. Du kannst alles vor dem Senden lesen und löschen.)\n");
        return;
    }
    try w.writeAll("\n\nWas die Bank anbietet:\n");
    try w.writeAll("TAN-Verfahren:");
    for (session.tan_methods[0..session.tan_method_count]) |*m| {
        try w.print(" {s}{s}", .{ &m.sec_func, if (m.decoupled) " (App)" else "" });
    }
    if (session.tan_method_count == 0) try w.writeAll(" keine gemeldet");
    try w.print("\nGewählt: {s}, HKTAN v{d}\n", .{ session.tanSecFuncSlice(), session.hitan_version });
    try w.print("Kontoauszug: MT940 {s} (v{d}), CAMT {s}\n", .{
        if (session.supports_mt940) "ja" else "nein", session.hikaz_version,
        if (session.supports_camt) "ja" else "nein",
    });
    try w.print("Bankfamilie: {s}\n", .{@tagName(session.bank_family)});
    try w.writeAll("\n(Ohne PIN, Kennung, Kontonummer und Umsätze. Du kannst alles vor dem Senden lesen und löschen.)\n");
}

// ============================================================
// Tests
// ============================================================

fn testSession() fints.FintsSession {
    return fints.FintsSession.init("20041177", "https://fints.example/x", "MaxKennung77", "geheim123");
}

fn render(err: []const u8) ![]const u8 {
    const S = struct {
        var buf: [4096]u8 = undefined;
        var s: fints.FintsSession = undefined;
    };
    S.s = testSession();
    var w = std.Io.Writer.fixed(&S.buf);
    try body(&w, &S.s, "wimg 1.0.6, Android 15", "Abruf", "", err);
    return w.buffered();
}

test "report: login name and PIN never appear, in any case" {
    const out = try render("9800 Dialog abgebrochen für maxkennung77; PIN geheim123 falsch");
    try std.testing.expect(std.mem.indexOf(u8, out, "axkennung") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "geheim123") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "9800 Dialog abgebrochen") != null);
}

test "report: IBANs and account numbers are masked, the BLZ and codes stay" {
    const out = try render("HKCAZ 9210 Konto DE89370400440532013000 / 1234567890 nicht gefunden (BLZ 20041177)");
    try std.testing.expect(std.mem.indexOf(u8, out, "DE89370400440532013000") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "DE**") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1234567890") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "***90") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "BLZ 20041177") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "HKCAZ 9210") != null);
}

test "report: names the bank and what it offers" {
    const out = try render("x");
    try std.testing.expect(std.mem.indexOf(u8, out, "(BLZ 20041177)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "TAN-Verfahren: keine gemeldet") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "wimg 1.0.6, Android 15") != null);
}

test "report: grouped numbers, spaced IBANs and session names are masked" {
    const S = struct {
        var buf: [4096]u8 = undefined;
        var s: fints.FintsSession = undefined;
    };
    S.s = testSession();
    @memcpy(S.s.owner_name[0..12], "Max Muster X");
    S.s.owner_name_len = 12;
    @memcpy(S.s.tan_medium_name[0..10], "iPhone Max");
    S.s.tan_medium_name_len = 10;
    var w = std.Io.Writer.fixed(&S.buf);
    try body(&w, &S.s, "wimg", "Abruf", "20041177", "Konto DE89 3704 0044 0532 0130 00 von MAX MUSTER X gesperrt; Karte 1234 5678 9012 3456; Kto 0532/0130/00; HKTAN iPhone Max; 9050 Die Nachricht; 3040 weitere 20261116 bis 20261209");
    const out = w.buffered();
    for ([_][]const u8{ "3704", "0532", "MAX MUSTER", "5678", "9012", "iPhone Max" }) |leak| {
        if (std.mem.indexOf(u8, out, leak) != null) {
            std.debug.print("leaked {s} in:\n{s}\n", .{ leak, out });
            return error.Leak;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, out, "9050 Die Nachricht") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "3040 weitere") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "20261116 bis 20261209") != null);
}

test "report: a session at another bank is not described as the failed one" {
    const S = struct {
        var buf: [4096]u8 = undefined;
        var s: fints.FintsSession = undefined;
    };
    S.s = testSession(); // comdirect
    var w = std.Io.Writer.fixed(&S.buf);
    try body(&w, &S.s, "wimg", "Abruf", "12030000", "9050 Fehler");
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "(BLZ 12030000)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "20041177") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "TAN-Verfahren") == null);
}
