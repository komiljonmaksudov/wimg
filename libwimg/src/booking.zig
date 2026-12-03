//! Booking types that FinTS banks put in front of the description
//! ("LASTSCHRIFT / BELASTUNG REWE …"). Shared by recurring detection (to find
//! the merchant) and the transaction JSON (`title` + `kind` for list rows), so
//! every platform shows the same row title.

const std = @import("std");

const Prefix = struct {
    /// Matched by its ASCII part so UTF-8 and Latin-1 umlauts both work
    /// ("ÜBERWEISUNG" arrives as either).
    text: []const u8,
    /// Short German label for the booking type; translated by the platforms.
    kind: []const u8,
};

const prefixes = [_]Prefix{
    .{ .text = "LASTSCHRIFT / BELASTUNG ", .kind = "Lastschrift" },
    .{ .text = "BERWEISUNG - ECHTZEIT ", .kind = "Echtzeitüberweisung" },
    .{ .text = "BERWEISUNG ", .kind = "Überweisung" },
    .{ .text = "KARTENVERF", .kind = "Karte" },
    .{ .text = "DAUERAUFTRAG ", .kind = "Dauerauftrag" },
    .{ .text = "GUTSCHRIFT ", .kind = "Gutschrift" },
    .{ .text = "AUSZAHLUNG ", .kind = "Auszahlung" },
};

const Match = struct { rest: []const u8, kind: []const u8 };

fn match(text: []const u8) ?Match {
    for (prefixes) |p| {
        const idx = std.mem.indexOf(u8, text, p.text) orelse continue;
        if (idx > 14) continue; // only at the very start ("ÜBERTRAG / " precedes "BERWEISUNG")
        var rest = text[idx + p.text.len ..];
        // Prefixes given without a trailing space end mid-word: skip to the next word.
        if (p.text[p.text.len - 1] != ' ') {
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
            rest = rest[sp + 1 ..];
        }
        rest = std.mem.trim(u8, rest, " ");
        if (rest.len == 0) return null;
        return .{ .rest = rest, .kind = p.kind };
    }
    return null;
}

/// Card payments (Comdirect and others): "MERCHANT, City  CC Karte Nr. 4871 78XX
/// … Kartenzahlung … Visa-Debitkarte 2026-11-13 00:00:00 Ref. …", in any case and,
/// once booked, cut into 27-character pieces ("WUPP ERTAL"). The merchant is what
/// comes before the first comma; without a comma, everything before "Karte Nr.".
fn cardMerchant(text: []const u8) ?[]const u8 {
    const k = std.ascii.findIgnoreCase(text, "karte nr.") orelse return null;
    const head = text[0..k];
    const end = std.mem.indexOfScalar(u8, head, ',') orelse head.len;
    const name = std.mem.trim(u8, head[0..end], " ");
    return if (name.len == 0) null else name;
}

/// A PayPal booking: its reference ("PP.6831.PP") or name is in the text.
pub fn isPaypal(text: []const u8) bool {
    if (std.ascii.findIgnoreCase(text, "PAYPAL") != null) return true;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "PP.")) |p| : (i = p + 3) {
        var k = p + 3;
        while (k < text.len and std.ascii.isDigit(text[k])) k += 1;
        if (k > p + 3 and std.mem.startsWith(u8, text[k..], ".PP")) return true;
    }
    return false;
}

/// PayPal: "1000000000001/PP.0000.PP/. Apple Services, Ihr Einkauf bei Apple
/// Services". The shop is what follows "Ihr Einkauf bei" ("Your purchase at").
fn paypalShop(text: []const u8) ?[]const u8 {
    const markers = [_][]const u8{ "Ihr Einkauf bei ", "Your purchase at " };
    for (markers) |m| {
        const i = std.ascii.findIgnoreCase(text, m) orelse continue;
        const shop = std.mem.trim(u8, text[i + m.len ..], " ,.");
        // "… bei PAYPAL (EUROPE) S.A R.L." names PayPal itself, not a shop.
        if (shop.len > 0 and !std.ascii.startsWithIgnoreCase(shop, "PAYPAL")) return shop;
    }
    return null;
}

/// Pending card payments (CAMT, Comdirect) end with the payment time:
/// "EDK*EDEKA Musterladen Musterstadt DEU    20 26-11-16T19:08:03" (the bank
/// may break the year with a space). Returns the text without it.
fn stripTrailingTime(text: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, text, " ");
    // "HH:MM:SS" at the very end, after a 'T'.
    if (t.len < 9) return text;
    const time = t[t.len - 8 ..];
    for (time, 0..) |ch, i| {
        const want_colon = i == 2 or i == 5;
        if (want_colon != (ch == ':') or (!want_colon and !std.ascii.isDigit(ch))) return text;
    }
    if (t[t.len - 9] != 'T') return text;
    // Then the date: up to 8 digits, '-' and spaces, nothing else (the
    // merchant's own letters stay, even a "T" ending a word).
    var i = t.len - 9;
    var digits: usize = 0;
    while (i > 0) {
        const ch = t[i - 1];
        if (std.ascii.isDigit(ch)) {
            if (digits == 8) break;
            digits += 1;
        } else if (ch != '-' and ch != ' ') break;
        i -= 1;
    }
    if (digits < 6) return text;
    const rest = std.mem.trimEnd(u8, t[0..i], " ");
    return if (rest.len == 0) text else rest;
}

/// Between the payer's or payee's name and the bank's text, when the CAMT
/// parser put the name in front ("BUNDESAGENTUR FÜR ARBEIT · 022L582871/…").
pub const name_sep = " · ";

/// "NAME · text" when the text alone doesn't say who it is (CAMT RltdPties,
/// MT940 ?32/?33). Left out for card payments (the text names the shop), when
/// the text already starts with the name, and for payment services in between
/// (Klarna, PayPal: "Purchase at Hetzner", "Ihr Einkauf bei …" say more).
pub fn withName(name: []const u8, text: []const u8, out: []u8) []const u8 {
    if (name.len == 0) return text;
    if (std.mem.eql(u8, kind(text), "Karte")) return text;
    if (std.ascii.findIgnoreCase(name, "KLARNA") != null) return text;
    if (std.ascii.findIgnoreCase(name, "PAYPAL") != null) return text;
    const first = name[0 .. std.mem.indexOfScalar(u8, name, ' ') orelse name.len];
    if (text.len >= first.len and std.ascii.eqlIgnoreCase(text[0..first.len], first)) return text;
    if (name.len + name_sep.len >= out.len) return text;
    @memcpy(out[0..name.len], name);
    @memcpy(out[name.len .. name.len + name_sep.len], name_sep);
    const rest = @min(text.len, out.len - name.len - name_sep.len);
    @memcpy(out[name.len + name_sep.len .. name.len + name_sep.len + rest], text[0..rest]);
    return out[0 .. name.len + name_sep.len + rest];
}

/// The bank's text without a name the parser put in front. Recurring and
/// salary keys come from this, so they stay what they were before names.
pub fn withoutName(text: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, text, name_sep) orelse return text;
    return if (i == 0) text else text[i + name_sep.len ..];
}

/// The description without its booking type, or the description itself.
pub fn stripPrefix(text: []const u8) []const u8 {
    return if (match(text)) |m| m.rest else text;
}

/// Row title: the text after the booking type, trimmed. Never empty.
pub fn displayTitle(text: []const u8) []const u8 {
    var body = text;
    if (std.mem.indexOf(u8, text, name_sep)) |i| if (i > 0) {
        // PayPal's name says nothing; the text names the shop (bookings
        // stored before the parser left PayPal's name out).
        if (std.ascii.findIgnoreCase(text[0..i], "PAYPAL") == null) return text[0..i];
        body = text[i + name_sep.len ..];
    };
    var base = if (match(body)) |m| m.rest else std.mem.trim(u8, body, " ");
    // The SEPA reference tail ("Purchase at Hetzner End-to-End-Ref.: …").
    if (std.ascii.findIgnoreCase(base, " End-to-End-Ref")) |i| if (i > 0) {
        base = std.mem.trimEnd(u8, base[0..i], " ");
    };
    if (cardMerchant(base)) |name| return name;
    if (paypalShop(base)) |shop| return shop;
    // PayPal card payments: "PAYPAL *NETFLIX".
    if (std.ascii.findIgnoreCase(base, "PAYPAL *")) |i| {
        const shop = std.mem.trim(u8, base[i + 8 ..], " ");
        if (shop.len > 0) return shop;
    }
    // PayPal without a shop (older MT940: "1054143457086 PP.6831.PP . PAYPAL …").
    if (isPaypal(base)) return "PayPal";
    // Klarna: "Purchase at Hetzner" names the shop.
    if (std.ascii.startsWithIgnoreCase(base, "Purchase at ") and base.len > 12) return std.mem.trim(u8, base[12..], " ");
    if (base.len == 0) return text;
    return stripTrailingTime(base);
}

/// The five XML entities back to their characters ("akzenta GmbH &amp; Co.KG"
/// as the bank's CAMT carries it). For text shown in the apps only: the stored
/// text keeps them, so ids and recurring keys don't change.
pub fn unescapeXml(text: []const u8, out: []u8) []const u8 {
    const entities = [_]struct { e: []const u8, ch: u8 }{
        .{ .e = "&amp;", .ch = '&' },  .{ .e = "&lt;", .ch = '<' },    .{ .e = "&gt;", .ch = '>' },
        .{ .e = "&quot;", .ch = '"' }, .{ .e = "&apos;", .ch = '\'' },
    };
    var n: usize = 0;
    var i: usize = 0;
    outer: while (i < text.len and n < out.len) {
        if (text[i] == '&') for (entities) |en| {
            if (std.mem.startsWith(u8, text[i..], en.e)) {
                out[n] = en.ch;
                n += 1;
                i += en.e.len;
                continue :outer;
            }
        };
        out[n] = text[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

test "unescapeXml" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("akzenta GmbH & Co.KG <x>", unescapeXml("akzenta GmbH &amp; Co.KG &lt;x&gt;", &b));
    try std.testing.expectEqualStrings("Tom & Jerry &x", unescapeXml("Tom & Jerry &x", &b));
}

/// Booking type label ("Lastschrift", "Karte", …), or "" when there is none
/// (CSV imports usually carry no booking type).
pub fn kind(text: []const u8) []const u8 {
    // Booked card payments arrive as "Lastschrift": call them what they are.
    if (cardMerchant(text) != null) return "Karte";
    return if (match(text)) |m| m.kind else "";
}

test "displayTitle strips the booking type" {
    try std.testing.expectEqualStrings("REWE MARKT", displayTitle("LASTSCHRIFT / BELASTUNG REWE MARKT"));
    try std.testing.expectEqualStrings("BAECKEREI KAMPS, SOLINGEN DE", displayTitle("KARTENVERFÜGUNG BAECKEREI KAMPS, SOLINGEN DE"));
    try std.testing.expectEqualStrings("MUSTER GMBH GEHALT", displayTitle("ÜBERTRAG / ÜBERWEISUNG MUSTER GMBH GEHALT"));
    // Latin-1 umlaut (0xDC) still matches on the ASCII part
    try std.testing.expectEqualStrings("MUSTER GMBH", displayTitle("\xDCBERTRAG / \xDCBERWEISUNG MUSTER GMBH"));
}

test "displayTitle keeps text without booking type" {
    try std.testing.expectEqualStrings("REWE Markt Köln", displayTitle("REWE Markt Köln"));
    try std.testing.expectEqualStrings("Spotify", displayTitle("  Spotify "));
    // Only the type and nothing after it: show the type rather than nothing
    try std.testing.expectEqualStrings("LASTSCHRIFT / BELASTUNG", displayTitle("LASTSCHRIFT / BELASTUNG "));
    // A booking-type word deep inside the text is not a prefix
    try std.testing.expectEqualStrings("MIETE FUER NOVEMBER GUTSCHRIFT FOLGT", displayTitle("MIETE FUER NOVEMBER GUTSCHRIFT FOLGT"));
}

test "kind names the booking type" {
    try std.testing.expectEqualStrings("Lastschrift", kind("LASTSCHRIFT / BELASTUNG REWE"));
    try std.testing.expectEqualStrings("Karte", kind("KARTENVERFÜGUNG DM DROGERIE"));
    try std.testing.expectEqualStrings("Echtzeitüberweisung", kind("ÜBERTRAG / ÜBERWEISUNG - ECHTZEIT MAX"));
    try std.testing.expectEqualStrings("Überweisung", kind("ÜBERTRAG / ÜBERWEISUNG MAX"));
    try std.testing.expectEqualStrings("", kind("REWE Markt Köln"));
}

test "card payments show the merchant" {
    // Invented merchants and card numbers, shaped like Comdirect's texts.
    try std.testing.expectEqualStrings("Musterladen Discount", displayTitle("Musterladen Discount, Musterstadt  D E Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung comdirect Visa-Debitkarte 2026-11-14 00:00:00"));
    try std.testing.expectEqualStrings("BEISPIEL PAY", displayTitle("BEISPIEL PAY, Dublin  IE Karte Nr. 1234 56XX XXXX 7890 Kartenzahlung comdirect Visa-Debitkarte 2026-11-13 00:00:00"));
    // Booked: upper case, cut into pieces, a reference at the end, behind a booking type.
    try std.testing.expectEqualStrings("MUSTERLADEN DISCOUNT", displayTitle("LASTSCHRIFT / BELASTUNG MUSTERLADEN DISCOUNT, MUST ERSTADT  D E KARTE NR. 1234 56XX XXXX 78 90 KARTENZAHLUNG COMDIRECT VISA-DEBITKARTE 2026-11-11 00:00:00 Ref. 3T2C29KP0Y1ALB6J/47986"));
    try std.testing.expectEqualStrings("BEISPIEL* ABO", displayTitle("BEISPIEL* ABO, DUBL IN 4  IE KARTE NR. 1234 56XX XXXX 78 90 KARTENZAHLUNG"));
    // No comma: everything before "Karte Nr."
    try std.testing.expectEqualStrings("CAFE AM ECK", displayTitle("CAFE AM ECK Karte Nr. 1234 56XX XXXX 7890"));
    try std.testing.expectEqualStrings("Karte", kind("LASTSCHRIFT / BELASTUNG MUSTERLADEN, MUSTERSTADT DE KARTE NR. 1234"));
    // Text that only mentions a card later keeps its title.
    try std.testing.expectEqualStrings("Karte Nr. 1234 gesperrt", displayTitle("Karte Nr. 1234 gesperrt"));
}

test "pending card payments lose the payment time" {
    try std.testing.expectEqualStrings("EDK*EDEKA Musterladen Musterstadt DEU", displayTitle("EDK*EDEKA Musterladen Musterstadt DEU    20 26-11-16T19:08:03"));
    try std.testing.expectEqualStrings("Musterladen Discount Musterstadt DE", displayTitle("Musterladen Discount Musterstadt DE 2026-11-14T15:24:15"));
    // A name ending in T keeps it.
    try std.testing.expectEqualStrings("SUPERMARKT", displayTitle("SUPERMARKT 2026-11-14T15:24:15"));
    // A time without a date, or numbers that only look alike, stay.
    try std.testing.expectEqualStrings("Kurs um T10:00:00", displayTitle("Kurs um T10:00:00"));
    try std.testing.expectEqualStrings("Rechnung 2026-11-14", displayTitle("Rechnung 2026-11-14"));
}

test "a name in front is the title; the rest stays for keys" {
    const d = "BUNDESAGENTUR FÜR ARBEIT-SERVICE-HAUS · 022L000000/00000/0000 26.11.26-30.11.26";
    try std.testing.expectEqualStrings("BUNDESAGENTUR FÜR ARBEIT-SERVICE-HAUS", displayTitle(d));
    try std.testing.expectEqualStrings("022L000000/00000/0000 26.11.26-30.11.26", withoutName(d));
    try std.testing.expectEqualStrings("REWE", withoutName("REWE"));
    try std.testing.expectEqualStrings("Beispiel", displayTitle("Purchase at Beispiel End-to-End-Ref.: 123456"));
}

test "PayPal shows the shop" {
    try std.testing.expectEqualStrings("Apple Services", displayTitle("1000000000001/PP.0000.PP/. Apple Services, Ihr Einkauf bei Apple Services End-to-End-Ref.: 1000000000001"));
    // Stored with PayPal's name in front (before the parser left it out).
    try std.testing.expectEqualStrings("Beispiel Shop GmbH", displayTitle("PAYPAL EUROPE S.A.R.L. ET CIE S.C.A · 1000000000002/. Beispiel Shop GmbH, Ihr Einkauf bei Beispiel Shop GmbH"));
    // Other names in front stay the title.
    try std.testing.expectEqualStrings("MUSTER GMBH", displayTitle("MUSTER GMBH · Rechnung 4711"));
}

test "Klarna and PayPal: the shop when there is one, else PayPal" {
    try std.testing.expectEqualStrings("Beispiel Hosting, Inc.", displayTitle("Purchase at Beispiel Hosting, Inc. End-to-End-Ref.: 01a2"));
    try std.testing.expectEqualStrings("PayPal", displayTitle("LASTSCHRIFT / BELASTUNG 1000000000003 PP.0000.PP . PAYPAL ( EUROPE) S.A R.L. ET CIE, SC A, IHR E INKAUF BEI PAYPAL (EUROPE) S.A R.L. ET CIE, SCA END-TO-END-REF.: 1"));
    try std.testing.expectEqualStrings("PayPal", displayTitle("LASTSCHRIFT / BELASTUNG 1000000000004/PP.0000.PP/. , IHR EI NKAUF BEI END-TO-END-REF.: 1000000000004 CORE"));
    try std.testing.expect(!isPaypal("Rechnung PP.12 Muster"));
}
