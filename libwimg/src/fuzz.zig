//! Fuzz tests for the parsers that read bytes from banks and files
//! (MT940, CAMT, CSV). Bank data is untrusted input: whatever arrives, the
//! parser must not crash and must only produce transactions the apps can show.
//!
//!   zig build test                  runs each seed once (CI)
//!   zig build fuzz --fuzz           fuzzes until stopped (locally, Debug)
//!
//! What must hold for every parsed transaction:
//! - count never exceeds the output buffer;
//! - description and account lengths fit their arrays;
//! - the description is valid UTF-8 with no control bytes except tab and
//!   newlines (a NUL once made Swift's JSONDecoder drop every row);
//! - the date is a calendar date (month 1–12, day 1–31).

const std = @import("std");
const types = @import("types.zig");
const mt940 = @import("mt940.zig");
const camt = @import("camt.zig");
const parser = @import("parser.zig");
const Transaction = types.Transaction;

/// A seed for the Smith: its byte reader wants a little-endian u32 length first.
fn seed(comptime s: []const u8) []const u8 {
    return comptime &std.mem.toBytes(std.mem.nativeToLittle(u32, s.len)) ++ s;
}

fn checkTxns(txns: []const Transaction, count: u32) !void {
    try std.testing.expect(count <= txns.len);
    for (txns[0..count]) |*t| {
        try std.testing.expect(t.description_len <= t.description.len);
        try std.testing.expect(t.account_len <= t.account.len);
        const d = t.descriptionSlice();
        if (!std.unicode.utf8ValidateSlice(d)) {
            std.debug.print("invalid UTF-8 description: {any}\n", .{d});
            return error.InvalidUtf8;
        }
        for (d) |c| {
            if (c < 0x20 and c != '\t' and c != '\n' and c != '\r') {
                std.debug.print("control byte 0x{x:0>2} in description: {any}\n", .{ c, d });
                return error.ControlByte;
            }
        }
        if (t.date.month < 1 or t.date.month > 12 or t.date.day < 1 or t.date.day > 31) {
            std.debug.print("bad date {d}-{d}-{d}\n", .{ t.date.year, t.date.month, t.date.day });
            return error.BadDate;
        }
    }
}

const mt940_seeds = [_][]const u8{
    seed(
        \\:20:STARTUMS
        \\:25:20041133/1234567890
        \\:28C:0/1
        \\:60F:C260301EUR5000,00
        \\:61:2603010301D12,50NMSC
        \\:86:?00KARTENZAHLUNG?20SVWZ+REWE SAGT DANKE 12345?30COBADEFF?31DE89370400440532013000?32REWE Markt GmbH
        \\:61:2603050305C3500,00NMSC
        \\:86:?00GEHALT/LOHN?20SVWZ+GEHALT MAERZ 2026?32ARBEITGEBER GMBH?33LOHNBUERO
        \\:62F:C260305EUR8487,50
        \\-
    ),
    seed(":20:X\r\n:25:1/2\r\n:60F:C260301EUR0,00\r\n:61:260229D1,00NMSC\r\n:86:?20\x00B\xe4ckerei M\xfcller\r\n:62F:C260301EUR0,00\r\n-"),
};

fn fuzzMt940(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    var txns: [16]Transaction = undefined;
    const res = mt940.parseMt940(buf[0..len], "Fuzzbank", &txns);
    try checkTxns(&txns, res.count);
}

test "fuzz MT940" {
    try std.testing.fuzz({}, fuzzMt940, .{ .corpus = &mt940_seeds });
}

const camt_seeds = [_][]const u8{
    seed("<Document><BkToCstmrStmt><Stmt>" ++
        "<Ntry><Amt Ccy=\"EUR\">12.34</Amt><CdtDbtInd>DBIT</CdtDbtInd><BookgDt><Dt>2026-03-18</Dt></BookgDt><ValDt><Dt>2026-03-18</Dt></ValDt>" ++
        "<NtryDtls><TxDtls><RltdPties><Cdtr><Pty><Nm>REWE MARKT GMBH</Nm></Pty></Cdtr></RltdPties>" ++
        "<RmtInf><Ustrd>REWE SAGT DANKE</Ustrd><Ustrd>12345</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry>" ++
        "<Ntry><Amt Ccy=\"EUR\">9.99</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts><AddtlNtryInf>Vorgemerkt</AddtlNtryInf></Ntry>" ++
        "</Stmt></BkToCstmrStmt></Document>"),
    seed("<Ntry><Amt Ccy=\"EUR\">1,5</Amt><CdtDbtInd>CRDT</CdtDbtInd><BookgDt><Dt>2026-13-40</Dt></BookgDt><AddtlNtryInf>&amp;&lt;\x00\xff</AddtlNtryInf></Ntry>"),
};

fn fuzzCamt(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    const data = buf[0..len];
    var txns: [16]Transaction = undefined;
    try checkTxns(&txns, camt.parseCamt(data, "Fuzzbank", &txns).count);
    try checkTxns(&txns, camt.parseCamtValueDated(data, "Fuzzbank", &txns).count);
    try checkTxns(&txns, camt.parseCamtPending(data, "Fuzzbank", &txns).count);
}

test "fuzz CAMT" {
    try std.testing.fuzz({}, fuzzCamt, .{ .corpus = &camt_seeds });
}

const csv_seeds = [_][]const u8{
    seed("\"Buchungstag\";\"Wertstellung (Valuta)\";\"Vorgang\";\"Buchungstext\";\"Umsatz in EUR\";\n" ++
        "\"01.03.2026\";\"01.03.2026\";\"Lastschrift / Belastung\";\"Auftraggeber: REWE Buchungstext: REWE SAGT DANKE\";\"-12,50\";\n"),
    seed("Datum;Beschreibung;Betrag\n31.02.2026;B\xe4cker\x00;-1,00\n"),
    // Found by the fuzzer: control bytes in a Comdirect description.
    seed("\"Buchungstag\";\"Wertstellung (Valuta)\";\"Vorgang\";\"Buchungstext\";\"Umsatz in EUR\";\n" ++
        "\"01.03.2026\";\"01.03.2026\";\"Lastschrift\";\"Auftraggeber: \xc3\x8a.\x0c=\x05IREWE Buchungstext: REWE SAGT DANKE\";\"-12,50\";\n"),
};

fn fuzzCsv(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    var txns: [16]Transaction = undefined;
    var res: types.ImportResult = .{ .total_rows = 0, .imported = 0, .skipped_duplicates = 0, .errors = 0 };
    _ = parser.parseCsv(buf[0..len], &txns, &res);
    try checkTxns(&txns, @min(res.imported, txns.len));
    try std.testing.expect(res.imported <= txns.len);
}

test "fuzz CSV" {
    try std.testing.fuzz({}, fuzzCsv, .{ .corpus = &csv_seeds });
}
