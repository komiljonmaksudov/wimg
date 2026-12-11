const std = @import("std");
const dbg = @import("dbg.zig");
const banks_mod = @import("banks.zig");

/// FinTS 3.0 session state. Tracks dialog lifecycle and TAN flow.
pub const FintsSession = struct {
    blz: [8]u8,
    url: [128]u8,
    url_len: u8,
    user_id: [64]u8,
    user_id_len: u8,
    account_ktv: [96]u8, // Kontoverbindung (Ktonr:Unterkonto:280:BLZ) from HIUPD
    account_ktv_len: u8,
    /// How well the chosen HIUPD account suits statements (see hiupdScore); a later
    /// account replaces it only when it scores higher, so the list order doesn't matter.
    account_score: u8 = 0,
    account_iban: [34]u8, // IBAN of that account (HIUPD), needed for KTI1 (HKKAZ v7, HKCAZ)
    account_iban_len: u8,
    /// Account holder's name from that HIUPD ("Name des Kontoinhabers 1").
    /// wimg never learns a categorisation rule from it (a standing order
    /// whose text is the holder's own name).
    owner_name: [64]u8 = undefined,
    owner_name_len: u8 = 0,
    pin: [64]u8,
    pin_len: u8,

    system_id: [32]u8,
    system_id_len: u8,
    dialog_id: [32]u8,
    dialog_id_len: u8,

    msg_num: u16,
    product_id: [25]u8,
    product_id_len: u8,
    bpd_version: u16,
    upd_version: u16,

    hitan_version: u8, // HKTAN version to send (HITANS version defining the selected method)
    hitans_max_version: u8, // highest HITANS version advertised (fallback when method unknown)
    tan_methods: [max_tan_methods]TanMethod,
    tan_method_count: u8,
    hikaz_version: u8,
    hktab_version: u8, // 4 or 5, highest advertised in HITABS
    supports_mt940: bool, // bank advertised HIKAZS (HKKAZ) in its BPD
    supports_camt: bool,
    camt_format: [128]u8,
    camt_format_len: u8,
    // Selected TAN security function (e.g. "902" for photoTAN, "901" for mobileTAN)
    tan_sec_func: [4]u8,
    tan_sec_func_len: u8,
    tan_medium_name: [32]u8,
    tan_medium_name_len: u8,
    tan_description_required: u8, // 0=must_not, 1=may, 2=must
    tan_supported_media_number: u8,
    tan_medium_required: bool,
    tan_response_hhd_uc_required: bool,
    decoupled_max_poll_number: u8,
    wait_before_first_poll: u8,
    wait_before_next_poll: u8,
    automated_polling_allowed: bool,
    challenge: [512]u8,
    challenge_len: u16,
    challenge_hhduc: [8192]u8, // photoTAN PNG image (Base64 or binary)
    challenge_hhduc_len: u16,
    challenge_ref: [40]u8, // task reference, unescaped (FinTS: up to 35)
    challenge_ref_len: u8,

    has_pending_tan: bool,
    has_active_dialog: bool, // auth dialog is open (post-TAN)
    decoupled: bool,
    bank_family: banks_mod.BankFamily,

    pub fn init(blz: []const u8, url: []const u8, user_id: []const u8, pin: []const u8) FintsSession {
        var s: FintsSession = undefined;
        @memset(&s.blz, '0');
        @memset(&s.url, 0);
        @memset(&s.user_id, 0);
        @memset(&s.account_ktv, 0);
        @memset(&s.pin, 0);
        @memset(&s.system_id, 0);
        @memset(&s.dialog_id, 0);
        @memset(&s.product_id, 0);
        @memset(&s.tan_medium_name, 0);
        @memset(&s.challenge, 0);
        @memset(&s.challenge_hhduc, 0);
        @memset(&s.challenge_ref, 0);

        const blz_len = @min(blz.len, 8);
        @memcpy(s.blz[0..blz_len], blz[0..blz_len]);

        const url_len = @min(url.len, 128);
        @memcpy(s.url[0..url_len], url[0..url_len]);
        s.url_len = @intCast(url_len);

        const uid_len = @min(user_id.len, 64);
        @memcpy(s.user_id[0..uid_len], user_id[0..uid_len]);
        s.user_id_len = @intCast(uid_len);
        s.account_ktv_len = 0;
        s.account_iban_len = 0;
        s.account_score = 0;
        s.owner_name_len = 0;

        const pin_l = @min(pin.len, 64);
        @memcpy(s.pin[0..pin_l], pin[0..pin_l]);
        s.pin_len = @intCast(pin_l);

        s.system_id_len = 1;
        s.system_id[0] = '0'; // initial system_id = "0"
        s.dialog_id_len = 1;
        s.dialog_id[0] = '0';
        s.msg_num = 1;
        // 0 = unknown; builders fall back to v6 until HITANS is parsed from BPD.
        s.hitan_version = 0;
        s.hitans_max_version = 0;
        s.tan_method_count = 0;
        // HKKAZ defaults to v5 unless bank BPD advertises higher versions.
        s.hikaz_version = 5;
        s.hktab_version = 4;
        s.supports_mt940 = false;
        s.supports_camt = false;
        @memset(&s.camt_format, 0);
        s.camt_format_len = 0;
        // Start in one-step mode (999). Upgrade to two-step after parsing bank capabilities.
        @memcpy(s.tan_sec_func[0..3], "999");
        s.tan_sec_func_len = 3;
        s.tan_medium_name_len = 0;
        s.tan_description_required = 0;
        s.tan_supported_media_number = 0;
        s.tan_medium_required = false;
        s.tan_response_hhd_uc_required = false;
        // Reasonable defaults if bank does not publish decoupled timings.
        s.decoupled_max_poll_number = 10;
        s.wait_before_first_poll = 4;
        s.wait_before_next_poll = 2;
        s.automated_polling_allowed = true;
        s.has_pending_tan = false;
        s.has_active_dialog = false;
        s.decoupled = false;
        s.bank_family = banks_mod.detectBankFamily(url);
        s.challenge_len = 0;
        s.challenge_hhduc_len = 0;
        s.challenge_ref_len = 0;
        s.product_id_len = 0;
        s.bpd_version = 0;
        s.upd_version = 0;

        return s;
    }

    pub fn urlSlice(self: *const FintsSession) []const u8 {
        return self.url[0..self.url_len];
    }

    pub fn userIdSlice(self: *const FintsSession) []const u8 {
        return self.user_id[0..self.user_id_len];
    }

    pub fn pinSlice(self: *const FintsSession) []const u8 {
        return self.pin[0..self.pin_len];
    }

    pub fn accountKtvSlice(self: *const FintsSession) []const u8 {
        return self.account_ktv[0..self.account_ktv_len];
    }

    pub fn systemIdSlice(self: *const FintsSession) []const u8 {
        return self.system_id[0..self.system_id_len];
    }

    pub fn dialogIdSlice(self: *const FintsSession) []const u8 {
        return self.dialog_id[0..self.dialog_id_len];
    }

    pub fn productIdSlice(self: *const FintsSession) []const u8 {
        return self.product_id[0..self.product_id_len];
    }

    pub fn tanSecFuncSlice(self: *const FintsSession) []const u8 {
        return self.tan_sec_func[0..self.tan_sec_func_len];
    }

    pub fn camtFormatSlice(self: *const FintsSession) []const u8 {
        return self.camt_format[0..self.camt_format_len];
    }

    pub fn clearPin(self: *FintsSession) void {
        @memset(&self.pin, 0);
        self.pin_len = 0;
    }

    /// Reset dialog state for a new dialog (keeps credentials + product_id).
    pub fn resetDialog(self: *FintsSession) void {
        self.dialog_id_len = 1;
        self.dialog_id[0] = '0';
        self.msg_num = 1;
        self.has_pending_tan = false;
        self.has_active_dialog = false;
        self.decoupled = false;
        self.challenge_len = 0;
        self.challenge_hhduc_len = 0;
        self.challenge_ref_len = 0;
    }
};

/// One two-step TAN method as advertised in a HITANS BPD segment.
pub const TanMethod = struct {
    sec_func: [3]u8,
    hitans_version: u8,
    tan_process: u8,
    description_required: u8, // 0=must_not, 1=may, 2=must
    supported_media_number: u8,
    response_hhd_uc_required: bool,
    decoupled: bool,
    decoupled_max_poll_number: u8,
    wait_before_first_poll: u8,
    wait_before_next_poll: u8,
    automated_polling_allowed: bool,
};

pub const max_tan_methods = 24;
/// Statement request inputs: YYYYMMDD (10 leaves room for YYYY-MM-DD), and the
/// bank's continuation token (FinTS says an..35; some banks send more).
pub const max_date_len = 10;
pub const max_touchdown_len = 128;

/// FinTS response code.
pub const ResponseCode = struct {
    code: [4]u8,
    reference: [7]u8,
    reference_len: u8,
    text: [128]u8,
    text_len: u8,
    parameter: [64]u8,
    parameter_len: u8,

    pub fn codeSlice(self: *const ResponseCode) []const u8 {
        return &self.code;
    }

    pub fn textSlice(self: *const ResponseCode) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn parameterSlice(self: *const ResponseCode) []const u8 {
        return self.parameter[0..self.parameter_len];
    }

    pub fn isSuccess(self: *const ResponseCode) bool {
        return self.code[0] == '0'; // 0xxx = success
    }

    pub fn isError(self: *const ResponseCode) bool {
        return self.code[0] == '9'; // 9xxx = error
    }
};

/// Booked CAMT XML of a statement answer. A first fetch over months is
/// several hundred KB (Comdirect, 2026-11-20: 474 KB base64 for one account),
/// far too big for the response struct on a thread's stack. One fetch runs at
/// a time, so every response shares this store.
pub const camt_capacity = 3 * 1024 * 1024;
var camt_store: [camt_capacity]u8 = undefined;
/// Booked MT940, same way (it was 32 KB inside the response: a page of ~200
/// bookings was cut and its tail never imported).
pub const mt940_capacity = 3 * 1024 * 1024;
var mt940_store: [mt940_capacity]u8 = undefined;

/// Parsed response from a FinTS message exchange.
pub const ParsedResponse = struct {
    codes: [16]ResponseCode,
    code_count: u8,
    dialog_id: [32]u8,
    dialog_id_len: u8,
    system_id: [32]u8,
    system_id_len: u8,
    mt940_data: *[mt940_capacity]u8, // booked MT940, in `mt940_store`
    mt940_len: u32,
    /// Some part of the answer didn't fit its buffer and was cut.
    truncated: bool,
    camt_data: *[camt_capacity]u8, // booked CAMT XML, in `camt_store`
    camt_len: u32,
    // Not yet booked ("vorgemerkt"): HIKAZ DE 2 (MT942) / HICAZ DE 4 (camt.052).
    // Kept apart so they are never imported as booked transactions.
    pending_mt940_data: [8192]u8,
    pending_mt940_len: u32,
    pending_camt_data: [16384]u8,
    pending_camt_len: u32,
    challenge: [512]u8,
    challenge_len: u16,
    challenge_hhduc: [8192]u8, // photoTAN image data
    challenge_hhduc_len: u16,
    challenge_ref: [40]u8, // task reference, unescaped (FinTS: up to 35)
    challenge_ref_len: u8,
    has_tan_request: bool,
    decoupled: bool,
    tan_media: [8]TanMedium,
    tan_media_count: u8,

    pub fn init() ParsedResponse {
        var r: ParsedResponse = undefined;
        r.code_count = 0;
        r.dialog_id_len = 0;
        r.system_id_len = 0;
        r.mt940_len = 0;
        r.truncated = false;
        r.camt_len = 0;
        r.pending_mt940_len = 0;
        r.pending_camt_len = 0;
        r.challenge_len = 0;
        r.challenge_hhduc_len = 0;
        r.challenge_ref_len = 0;
        r.has_tan_request = false;
        r.decoupled = false;
        r.tan_media_count = 0;
        r.mt940_data = &mt940_store;
        r.camt_data = &camt_store;
        @memset(&r.pending_mt940_data, 0);
        @memset(&r.pending_camt_data, 0);
        @memset(&r.dialog_id, 0);
        @memset(&r.system_id, 0);
        @memset(&r.challenge, 0);
        @memset(&r.challenge_ref, 0);
        return r;
    }

    pub fn hasCode(self: *const ParsedResponse, code: []const u8) bool {
        for (self.codes[0..self.code_count]) |*c| {
            if (std.mem.eql(u8, c.codeSlice(), code)) return true;
        }
        return false;
    }

    pub fn hasError(self: *const ParsedResponse) bool {
        for (self.codes[0..self.code_count]) |*c| {
            if (c.isError()) return true;
        }
        return false;
    }
};

fn clampHktanVersion(v: u8) u8 {
    return switch (v) {
        2, 3, 5, 6, 7 => v,
        else => 6,
    };
}

fn clampHikazVersion(v: u8) u8 {
    return switch (v) {
        5, 6, 7 => v,
        else => 5,
    };
}

fn buildHktanProcess4(session: *const FintsSession, buf: []u8, offset: usize, num: u16, segment_ref: []const u8) ?usize {
    const hktan_ver = clampHktanVersion(session.hitan_version);
    return switch (hktan_ver) {
        // v2/v3 do not carry segment_type
        2 => writeSegment(buf, offset, "HKTAN", num, 2, &.{
            "4",
        }),
        3 => writeSegment(buf, offset, "HKTAN", num, 3, &.{
            "4",
        }),
        // v5+ carry segment_type and optional fields afterwards
        5 => writeSegment(buf, offset, "HKTAN", num, 5, &.{
            "4",
            segment_ref,
        }),
        6, 7 => writeHktanProcess4V6Like(session, buf, offset, num, hktan_ver, segment_ref),
        else => null,
    };
}

fn writeHktanProcess4V6Like(session: *const FintsSession, buf: []u8, offset: usize, num: u16, ver: u8, segment_ref: []const u8) ?usize {
    var pos: usize = offset;
    if (buf.len - pos < 128) return null;

    // Manual writer to preserve DEG delimiters (:) for parameter_challenge_class.
    const prefix = "HKTAN:";
    @memcpy(buf[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    pos += writeUint(buf[pos..], num) orelse return null;
    buf[pos] = ':';
    pos += 1;
    pos += writeUint(buf[pos..], ver) orelse return null;

    // de1 tan_process
    buf[pos] = '+';
    pos += 1;
    buf[pos] = '4';
    pos += 1;
    // de2 segment_type
    buf[pos] = '+';
    pos += 1;
    @memcpy(buf[pos .. pos + segment_ref.len], segment_ref);
    pos += segment_ref.len;

    // de3..de9 empty optional fields
    for (0..7) |_| {
        buf[pos] = '+';
        pos += 1;
    }

    // de10 parameter_challenge_class (DEG).
    // For HKTAN v6/v7 process-4, strict banks expect an explicit empty DEG (":").
    buf[pos] = '+';
    pos += 1;
    buf[pos] = ':';
    pos += 1;

    // de11 tan_medium_name: python-fints sends this for process 4 when required.
    // A known medium goes along whenever the bank says the name is a must
    // (description_required 2), even if its BPD lists one medium or app approval:
    // Comdirect, 2026-11-16, answered HKKAZ without it with 9050/9900.
    if (session.tan_medium_required or (session.tan_medium_name_len > 0 and session.tan_description_required == 2)) {
        buf[pos] = '+';
        pos += 1;
        if (session.tan_medium_name_len > 0) {
            const tm = session.tan_medium_name[0..session.tan_medium_name_len];
            pos += escapeFintsValue(buf[pos..], tm) orelse return null;
        }
    }

    // Segment terminator
    buf[pos] = '\'';
    pos += 1;
    return pos - offset;
}

fn buildHktanProcessSubmit(session: *const FintsSession, tan_process: []const u8, buf: []u8, offset: usize, num: u16, task_ref: []const u8) ?usize {
    const hktan_ver = clampHktanVersion(session.hitan_version);
    return switch (hktan_ver) {
        // v2/v3: set task_reference and further_tan_follows=false ("N") like python-fints
        2 => writeSegment(buf, offset, "HKTAN", num, 2, &.{
            tan_process, // tan_process ("2" submit or "S" decoupled status)
            "", // task_hash_value
            task_ref, // task_reference
            "", // tan_list_number
            "N", // further_tan_follows
        }),
        3 => writeSegment(buf, offset, "HKTAN", num, 3, &.{
            tan_process,
            "", // task_hash_value
            task_ref,
            "", // tan_list_number
            "N", // further_tan_follows
        }),
        // v5 includes tan_list_number between task_reference and further_tan_follows
        5 => writeSegment(buf, offset, "HKTAN", num, 5, &.{
            tan_process, // tan_process ("2" submit or "S" decoupled status)
            "", // segment_type
            "", // account
            "", // task_hash_value
            task_ref, // task_reference
            "", // tan_list_number
            "N", // further_tan_follows
        }),
        // v6/v7: no tan_list_number, but same process semantics
        6, 7 => writeSegment(buf, offset, "HKTAN", num, hktan_ver, &.{
            tan_process, // tan_process ("2" submit or "S" decoupled status)
            "", // segment_type
            "", // account
            "", // task_hash_value
            task_ref, // task_reference
            "N", // further_tan_follows
        }),
        else => null,
    };
}

fn fillCurrentDateTime(date_buf: *[8]u8, time_buf: *[6]u8) void {
    var tv: std.c.timeval = undefined;
    _ = std.c.gettimeofday(&tv, null);
    const now_secs: i64 = tv.sec;
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(now_secs, 0)) };
    const epoch_day = epoch_secs.getEpochDay();
    const day_secs = epoch_secs.getDaySeconds();
    const yd = epoch_day.calculateYearDay();
    const md = yd.calculateMonthDay();

    writeFixedWidthUnsigned(date_buf[0..4], yd.year);
    writeFixedWidthUnsigned(date_buf[4..6], md.month.numeric());
    writeFixedWidthUnsigned(date_buf[6..8], @as(u6, md.day_index) + 1);

    writeFixedWidthUnsigned(time_buf[0..2], day_secs.getHoursIntoDay());
    writeFixedWidthUnsigned(time_buf[2..4], day_secs.getMinutesIntoHour());
    writeFixedWidthUnsigned(time_buf[4..6], day_secs.getSecondsIntoMinute());
}

fn writeFixedWidthUnsigned(buf: []u8, value: anytype) void {
    var n: u64 = @intCast(value);
    var i: usize = buf.len;
    while (i > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
    }
}

fn generateSecurityReference(out: *[7]u8) []const u8 {
    var tv: std.c.timeval = undefined;
    _ = std.c.gettimeofday(&tv, null);
    const seed: u64 = @as(u64, @bitCast(@as(i64, tv.sec))) ^
        (@as(u64, @bitCast(@as(i64, tv.usec))) << 20);
    var prng = std.Random.DefaultPrng.init(seed);
    const n = prng.random().intRangeAtMost(u32, 1_000_000, 9_999_999);
    writeFixedWidthUnsigned(out[0..7], n);
    return out[0..7];
}

// ============================================================
// Message Building
// ============================================================

/// Build anonymous initialization message (no credentials).
/// Used to fetch BPD (bank parameter data).
pub fn buildAnonInit(session: *const FintsSession, buf: []u8) ?usize {
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    // HKIDN — Identification (anonymous: user_id=9999999999 per FinTS spec, system_id=0)
    // Kreditinstitutskennung is a DEG: 280:BLZ (colon must NOT be escaped)
    // Segment numbers start at 2 (1 = HNHBK, no security envelope in anonymous mode)
    inner_pos += writeHkidn(&inner_buf, inner_pos, 2, &session.blz, "9999999999", "0", "0") orelse return null;

    // HKVVB — BPD request
    inner_pos += writeSegment(&inner_buf, inner_pos, "HKVVB", 3, 3, &.{
        "0", // BPD version unknown in anonymous bootstrap
        "0", // UPD version unknown in anonymous bootstrap
        "1", // language DE
        session.productIdSlice(),
        "5.0.0", // python-fints product version
    }) orelse return null;

    return writeEnvelope(session, buf, inner_buf[0..inner_pos]);
}

/// Write HNVSK/HNVSD envelope for anonymous init (no real credentials).
/// Similar to writeAuthEnvelope but uses anonymous identifiers.
fn writeAnonAuthEnvelope(session: *const FintsSession, buf: []u8, inner: []const u8, last_inner_seg: u16) ?usize {
    var sec_buf: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &sec_buf); // the signed segments, PIN included
    var sec_pos: usize = 0;

    // HNVSK:998:3 — dummy encryption header for anonymous mode
    var hnvsk_buf: [256]u8 = undefined;
    var vsk_pos: usize = 0;

    const vsk_h1 = "HNVSK:998:3+PIN:1+998+1+1::0+1:";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_h1.len], vsk_h1);
    vsk_pos += vsk_h1.len;

    var date_buf: [8]u8 = undefined;
    var time_buf: [6]u8 = undefined;
    fillCurrentDateTime(&date_buf, &time_buf);

    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + 8], &date_buf);
    vsk_pos += 8;
    hnvsk_buf[vsk_pos] = ':';
    vsk_pos += 1;
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + 6], &time_buf);
    vsk_pos += 6;
    const vsk_enc = "+2:2:13:@8@";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_enc.len], vsk_enc);
    vsk_pos += vsk_enc.len;

    // 8 null bytes (dummy encryption key)
    @memset(hnvsk_buf[vsk_pos .. vsk_pos + 8], 0);
    vsk_pos += 8;

    // Key name with anonymous user_id
    const vsk_key = ":5:1+280:";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_key.len], vsk_key);
    vsk_pos += vsk_key.len;
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + 8], &session.blz);
    vsk_pos += 8;
    const vsk_anon_suffix = ":9999999999:V:0:0+0'";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_anon_suffix.len], vsk_anon_suffix);
    vsk_pos += vsk_anon_suffix.len;

    @memcpy(sec_buf[sec_pos .. sec_pos + vsk_pos], hnvsk_buf[0..vsk_pos]);
    sec_pos += vsk_pos;

    // HNVSD:999:1+@len@inner_data'
    const hnvsd_prefix = "HNVSD:999:1+@";
    @memcpy(sec_buf[sec_pos .. sec_pos + hnvsd_prefix.len], hnvsd_prefix);
    sec_pos += hnvsd_prefix.len;

    sec_pos += writeUint(sec_buf[sec_pos..], @intCast(inner.len)) orelse return null;

    sec_buf[sec_pos] = '@';
    sec_pos += 1;

    if (sec_pos + inner.len + 1 >= sec_buf.len) return null;
    @memcpy(sec_buf[sec_pos .. sec_pos + inner.len], inner);
    sec_pos += inner.len;

    sec_buf[sec_pos] = '\'';
    sec_pos += 1;

    return writeEnvelopeWithNum(session, buf, sec_buf[0..sec_pos], last_inner_seg + 1);
}

/// Build synchronization dialog init (sec_func=999, HKSYN to get system_id).
/// Used as first step in connect — fetches BPD and system_id.
pub fn buildSyncInit(session: *const FintsSession, buf: []u8) ?usize {
    return buildFirstDialog(session, buf, true);
}

/// The first dialog with the system id from an earlier sync (python-fints keeps
/// it too): BPD, UPD and TAN methods as usual, but no HKSYN, so the bank hands
/// out no new id. Fewer fresh ids, fewer chances for one with '+' in it.
pub fn buildBpdInit(session: *const FintsSession, buf: []u8) ?usize {
    return buildFirstDialog(session, buf, false);
}

fn buildFirstDialog(session: *const FintsSession, buf: []u8, new_id: bool) ?usize {
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    var sec_ref_buf: [7]u8 = undefined;
    const sec_ref = generateSecurityReference(&sec_ref_buf);

    // HNSHK — sec_func=999 (one-step, allowed for sync only)
    inner_pos += writeSignatureHeader(&inner_buf, inner_pos, 2, session, sec_ref, "999") orelse return null;

    // HKIDN — Identification (system_id=0 when asking for a new one)
    inner_pos += writeHkidn(&inner_buf, inner_pos, 3, &session.blz, session.userIdSlice(), if (new_id) "0" else session.systemIdSlice(), "1") orelse return null;

    // HKVVB — BPD request
    inner_pos += writeSegment(&inner_buf, inner_pos, "HKVVB", 4, 3, &.{
        if (session.bpd_version == 0) "0" else blk: {
            var b: [8]u8 = undefined;
            const l = writeUint(&b, session.bpd_version) orelse return null;
            break :blk b[0..l];
        },
        if (session.upd_version == 0) "0" else blk: {
            var b: [8]u8 = undefined;
            const l = writeUint(&b, session.upd_version) orelse return null;
            break :blk b[0..l];
        },
        "1", // dialog language = DE (python-fints Language2.DE)
        session.productIdSlice(),
        "5.0.0", // python-fints product version
    }) orelse return null;

    if (!new_id) {
        // HNSHA — Signature footer (contains PIN)
        inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 5, sec_ref, session.pinSlice(), "") orelse return null;
        return writeAuthEnvelope(session, "999", buf, inner_buf[0..inner_pos], 5);
    }

    // HKSYN — Synchronization (mode 0 = new system ID)
    inner_pos += writeSegment(&inner_buf, inner_pos, "HKSYN", 5, 3, &.{
        "0",
    }) orelse return null;

    // HNSHA — Signature footer (contains PIN)
    inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 6, sec_ref, session.pinSlice(), "") orelse return null;

    return writeAuthEnvelope(session, "999", buf, inner_buf[0..inner_pos], 6);
}

/// Build authenticated initialization message for business dialogs.
/// Uses real TAN security function (e.g. 902 for photoTAN).
pub fn buildAuthInit(session: *const FintsSession, buf: []u8) ?usize {
    return buildAuthInitFor(session, "HKIDN", buf);
}

/// Dialog init for a TAN media lookup. The HKTAN names HKTAB as the order this
/// dialog is opened for, which exempts the init from strong customer
/// authentication (FinTS PIN/TAN spec; HBCI4Java does the same). Only HKTAB may
/// follow in such a dialog.
pub fn buildTanMediaDialogInit(session: *const FintsSession, buf: []u8) ?usize {
    return buildAuthInitFor(session, "HKTAB", buf);
}

fn buildAuthInitFor(session: *const FintsSession, hktan_segment_ref: []const u8, buf: []u8) ?usize {
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    var sec_ref_buf: [7]u8 = undefined;
    const sec_ref = generateSecurityReference(&sec_ref_buf);
    const sec_func = session.tanSecFuncSlice();

    // HNSHK — with real TAN method
    inner_pos += writeSignatureHeader(&inner_buf, inner_pos, 2, session, sec_ref, sec_func) orelse return null;

    // HKIDN — Identification (with real system_id from sync)
    inner_pos += writeHkidn(&inner_buf, inner_pos, 3, &session.blz, session.userIdSlice(), session.systemIdSlice(), "1") orelse return null;

    // HKVVB — BPD request
    inner_pos += writeSegment(&inner_buf, inner_pos, "HKVVB", 4, 3, &.{
        if (session.bpd_version == 0) "0" else blk: {
            var b: [8]u8 = undefined;
            const l = writeUint(&b, session.bpd_version) orelse return null;
            break :blk b[0..l];
        },
        if (session.upd_version == 0) "0" else blk: {
            var b: [8]u8 = undefined;
            const l = writeUint(&b, session.upd_version) orelse return null;
            break :blk b[0..l];
        },
        "1", // dialog language = DE (python-fints Language2.DE)
        session.productIdSlice(),
        "5.0.0", // python-fints product version
    }) orelse return null;

    const is_one_step = std.mem.eql(u8, sec_func, "999");
    if (!is_one_step) {
        // HKTAN process-4 init for two-step auth flows.
        inner_pos += buildHktanProcess4(session, &inner_buf, inner_pos, 5, hktan_segment_ref) orelse return null;

        // HNSHA — Signature footer (contains PIN)
        inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 6, sec_ref, session.pinSlice(), "") orelse return null;
        return writeAuthEnvelope(session, sec_func, buf, inner_buf[0..inner_pos], 6);
    }

    // One-step init (python-fints bootstrap style) without HKTAN.
    inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 5, sec_ref, session.pinSlice(), "") orelse return null;
    return writeAuthEnvelope(session, sec_func, buf, inner_buf[0..inner_pos], 5);
}

/// Build HKKAZ (fetch bank statements) message.
/// Uses HNVSK/HNVSD security envelope with PIN in HNSHA.
pub fn buildFetchStatements(session: *const FintsSession, from: []const u8, to: []const u8, touchdown: []const u8, buf: []u8) ?usize {
    // Dates are YYYYMMDD; the touchdown comes from the bank (untrusted). With
    // these caps the buffers below hold the longest account form.
    if (from.len > max_date_len or to.len > max_date_len or touchdown.len > max_touchdown_len) return null;
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    var sec_ref_buf: [7]u8 = undefined;
    const sec_ref = generateSecurityReference(&sec_ref_buf);

    // HNSHK — Signature header (always seg 2 inside HNVSD)
    inner_pos += writeSignatureHeader(&inner_buf, inner_pos, 2, session, sec_ref, session.tanSecFuncSlice()) orelse return null;

    const hikaz_ver = clampHikazVersion(session.hikaz_version);

    // HKKAZ — Account statements MT940 (seg 3)
    // Kontoverbindung DEG = Ktonr:Unterkonto:Laenderkennung:BLZ
    // Escaped login (≤ 128) + ":0:280:" + BLZ, or the HIUPD account (≤ 96).
    var acct_buf: [160]u8 = undefined;
    var acct_pos: usize = 0;
    if (session.account_ktv_len > 0) {
        const ktv = session.accountKtvSlice();
        @memcpy(acct_buf[acct_pos .. acct_pos + ktv.len], ktv);
        acct_pos += ktv.len;
    } else {
        acct_pos += escapeFintsValue(acct_buf[acct_pos..], session.userIdSlice()) orelse return null;
        const acct_suffix = ":0:280:";
        @memcpy(acct_buf[acct_pos .. acct_pos + acct_suffix.len], acct_suffix);
        acct_pos += acct_suffix.len;
        @memcpy(acct_buf[acct_pos .. acct_pos + 8], &session.blz);
        acct_pos += 8;
    }

    // Write HKKAZ manually (DEG colons must not be escaped).
    // v5(Account2)/v6(Account3): account:subaccount:280:BLZ
    // v7(KTI1): iban+bic+account+subaccount+280:BLZ
    // Header + KTI1 (≤ 260) + dates + touchdown (≤ 128): under 512.
    var kaz_buf: [512]u8 = undefined;
    var kaz_pos: usize = 0;
    const kaz_header = switch (hikaz_ver) {
        6 => "HKKAZ:3:6+",
        7 => "HKKAZ:3:7+",
        else => "HKKAZ:3:5+",
    };
    @memcpy(kaz_buf[kaz_pos .. kaz_pos + kaz_header.len], kaz_header);
    kaz_pos += kaz_header.len;
    if (hikaz_ver == 7) {
        kaz_pos += writeKti1(session, kaz_buf[kaz_pos..], false) orelse return null;
    } else {
        @memcpy(kaz_buf[kaz_pos .. kaz_pos + acct_pos], acct_buf[0..acct_pos]);
        kaz_pos += acct_pos;
    }
    @memcpy(kaz_buf[kaz_pos .. kaz_pos + 3], "+N+");
    kaz_pos += 3;
    @memcpy(kaz_buf[kaz_pos .. kaz_pos + from.len], from);
    kaz_pos += from.len;
    kaz_buf[kaz_pos] = '+';
    kaz_pos += 1;
    @memcpy(kaz_buf[kaz_pos .. kaz_pos + to.len], to);
    kaz_pos += to.len;
    if (touchdown.len > 0) {
        @memcpy(kaz_buf[kaz_pos .. kaz_pos + 2], "++");
        kaz_pos += 2;
        @memcpy(kaz_buf[kaz_pos .. kaz_pos + touchdown.len], touchdown);
        kaz_pos += touchdown.len;
        kaz_buf[kaz_pos] = '\'';
        kaz_pos += 1;
    } else {
        @memcpy(kaz_buf[kaz_pos .. kaz_pos + 3], "++'");
        kaz_pos += 3;
    }

    @memcpy(inner_buf[inner_pos .. inner_pos + kaz_pos], kaz_buf[0..kaz_pos]);
    inner_pos += kaz_pos;

    const is_one_step = std.mem.eql(u8, session.tanSecFuncSlice(), "999");
    if (!is_one_step) {
        // HKTAN process-4 for the concrete business segment (two-step methods only).
        inner_pos += buildHktanProcess4(session, &inner_buf, inner_pos, 4, "HKKAZ") orelse return null;
        // HNSHA (seg 5)
        inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 5, sec_ref, session.pinSlice(), "") orelse return null;
        return writeAuthEnvelope(session, session.tanSecFuncSlice(), buf, inner_buf[0..inner_pos], 5);
    }

    // One-step mode does not use HKTAN around business segments.
    // Segment numbering: HNSHK=2, HKKAZ=3, HNSHA=4.
    inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 4, sec_ref, session.pinSlice(), "") orelse return null;
    return writeAuthEnvelope(session, session.tanSecFuncSlice(), buf, inner_buf[0..inner_pos], 4);
}

/// Build HKCAZ (fetch bank statements CAMT XML) message.
/// Uses HNVSK/HNVSD security envelope with PIN in HNSHA.
pub fn buildFetchStatementsCamt(session: *const FintsSession, from: []const u8, to: []const u8, touchdown: []const u8, buf: []u8) ?usize {
    return buildCamtRequest(session, from, to, touchdown, buf, false);
}

/// HKCAZ for booked statements with the short KTI1 (IBAN:BIC, python-fints form),
/// which Comdirect accepts where the long form gets "3010 Kontonummer ungueltig".
pub fn buildFetchStatementsCamtShort(session: *const FintsSession, from: []const u8, to: []const u8, touchdown: []const u8, buf: []u8) ?usize {
    return buildCamtRequest(session, from, to, touchdown, buf, true);
}

/// HKCAZ only to read the bank's not-yet-booked entries (HICAZ DE 4), for
/// banks whose MT940 answer has no pending part (Comdirect). Short KTI1.
pub fn buildPendingCamt(session: *const FintsSession, from: []const u8, to: []const u8, buf: []u8) ?usize {
    return buildCamtRequest(session, from, to, "", buf, true);
}

fn buildCamtRequest(session: *const FintsSession, from: []const u8, to: []const u8, touchdown: []const u8, buf: []u8, short_kti: bool) ?usize {
    if (from.len > max_date_len or to.len > max_date_len or touchdown.len > max_touchdown_len) return null;
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    var sec_ref_buf: [7]u8 = undefined;
    const sec_ref = generateSecurityReference(&sec_ref_buf);

    // HNSHK — Signature header (always seg 2 inside HNVSD)
    inner_pos += writeSignatureHeader(&inner_buf, inner_pos, 2, session, sec_ref, session.tanSecFuncSlice()) orelse return null;

    // Account as KTI1 (Kontoverbindung international).
    var acct_buf: [160]u8 = undefined;
    const acct_pos = writeKti1(session, &acct_buf, short_kti) orelse return null;

    var camt_buf: [1024]u8 = undefined;
    var camt_pos: usize = 0;
    const header = "HKCAZ:3:1+";
    @memcpy(camt_buf[camt_pos .. camt_pos + header.len], header);
    camt_pos += header.len;
    @memcpy(camt_buf[camt_pos .. camt_pos + acct_pos], acct_buf[0..acct_pos]);
    camt_pos += acct_pos;

    // Supported CAMT message type list (DEG). Keep first supported format from HICAZS.
    camt_buf[camt_pos] = '+';
    camt_pos += 1;
    const default_fmt = "urn?:iso?:std?:iso?:20022?:tech?:xsd?:camt.052.001.02";
    const camt_fmt = if (session.camt_format_len > 0) session.camtFormatSlice() else default_fmt;
    @memcpy(camt_buf[camt_pos .. camt_pos + camt_fmt.len], camt_fmt);
    camt_pos += camt_fmt.len;

    @memcpy(camt_buf[camt_pos .. camt_pos + 3], "+N+");
    camt_pos += 3;
    @memcpy(camt_buf[camt_pos .. camt_pos + from.len], from);
    camt_pos += from.len;
    camt_buf[camt_pos] = '+';
    camt_pos += 1;
    @memcpy(camt_buf[camt_pos .. camt_pos + to.len], to);
    camt_pos += to.len;

    if (touchdown.len > 0) {
        @memcpy(camt_buf[camt_pos .. camt_pos + 2], "++");
        camt_pos += 2;
        @memcpy(camt_buf[camt_pos .. camt_pos + touchdown.len], touchdown);
        camt_pos += touchdown.len;
        camt_buf[camt_pos] = '\'';
        camt_pos += 1;
    } else {
        @memcpy(camt_buf[camt_pos .. camt_pos + 3], "++'");
        camt_pos += 3;
    }

    @memcpy(inner_buf[inner_pos .. inner_pos + camt_pos], camt_buf[0..camt_pos]);
    inner_pos += camt_pos;

    const is_one_step = std.mem.eql(u8, session.tanSecFuncSlice(), "999");
    if (!is_one_step) {
        // HKTAN process-4 for the concrete business segment (two-step methods only).
        inner_pos += buildHktanProcess4(session, &inner_buf, inner_pos, 4, "HKCAZ") orelse return null;
        // HNSHA (seg 5)
        inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 5, sec_ref, session.pinSlice(), "") orelse return null;
        return writeAuthEnvelope(session, session.tanSecFuncSlice(), buf, inner_buf[0..inner_pos], 5);
    }

    // One-step mode does not use HKTAN around business segments.
    // Segment numbering: HNSHK=2, HKCAZ=3, HNSHA=4.
    inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 4, sec_ref, session.pinSlice(), "") orelse return null;
    return writeAuthEnvelope(session, session.tanSecFuncSlice(), buf, inner_buf[0..inner_pos], 4);
}

/// Build HKTAB message to fetch available TAN media for the user.
/// The bank responds with HITAB containing TAN medium names.
/// HKTAB:seg:4+0+A' — request all TAN media, listing mode.
pub fn buildFetchTanMedia(session: *const FintsSession, buf: []u8) ?usize {
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    var sec_ref_buf: [7]u8 = undefined;
    const sec_ref = generateSecurityReference(&sec_ref_buf);

    // HNSHK (seg 2)
    inner_pos += writeSignatureHeader(&inner_buf, inner_pos, 2, session, sec_ref, session.tanSecFuncSlice()) orelse return null;

    // HKTAB:3:4+0+A' — fetch all TAN media (v5 has the same request fields)
    inner_pos += writeSegment(&inner_buf, inner_pos, "HKTAB", 3, session.hktab_version, &.{
        "0", // tan_media_type: 0 = all
        "A", // tan_media_class: A = all
    }) orelse return null;

    // HNSHA (seg 4)
    inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 4, sec_ref, session.pinSlice(), "") orelse return null;

    return writeAuthEnvelope(session, session.tanSecFuncSlice(), buf, inner_buf[0..inner_pos], 4);
}

/// TAN medium entry parsed from HITAB response.
pub const TanMedium = struct {
    name: [64]u8,
    name_len: u8,
    media_class: [16]u8, // "M" = mobileTAN, "P" = photoTAN, etc.
    media_class_len: u8,
    status: u8, // 1 = active, 0 = inactive

    pub fn nameSlice(self: *const TanMedium) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Parse HITAB segment to extract TAN media names.
/// Returns number of media found. Media written to out_media array.
pub fn parseHitab(segment: []const u8, out_media: []TanMedium) u8 {
    // HITAB:seg:ver+field1+field2+...
    // Each TAN medium is a colon-separated DEG within the segment body.
    // HITAB v4 format per field (after first '+'): tan_media_type : tan_media_class : status : ... : media_name : ...
    // The exact field positions vary by HITAB version. We look for name-like tokens.

    var count: u8 = 0;
    if (out_media.len == 0) return 0;

    // Skip segment header (everything before first '+')
    var pos: usize = 0;
    while (pos < segment.len and segment[pos] != '+') : (pos += 1) {}
    if (pos >= segment.len) return 0;
    pos += 1; // skip '+'

    // Parse fields separated by '+'
    while (pos < segment.len and count < out_media.len) {
        // Find end of this field
        var field_end = pos;
        while (field_end < segment.len and !((segment[field_end] == '+' or segment[field_end] == '\'') and !isEscaped(segment, field_end))) : (field_end += 1) {}

        const field = segment[pos..field_end];

        // Each TAN medium group is colon-separated. Look for groups that
        // contain a name (typically field index depends on HITAB version).
        // HITAB v4: the medium entries start at field index 1+.
        // Entry structure: media_class:status:card_number:card_seq:... :name:phone:...
        // We parse colon-separated tokens and pick the name heuristically.
        if (field.len > 3) {
            var media: TanMedium = undefined;
            @memset(&media.name, 0);
            @memset(&media.media_class, 0);
            media.name_len = 0;
            media.media_class_len = 0;
            media.status = 0;

            var tok_idx: u8 = 0;
            var tok_start: usize = 0;
            var best_name: ?[]const u8 = null;
            var cp: usize = 0;
            while (cp <= field.len) : (cp += 1) {
                if (cp == field.len or (field[cp] == ':' and !isEscaped(field, cp))) {
                    const tok = field[tok_start..cp];
                    if (tok_idx == 0) {
                        // media_class (A=all, L=list, M=mobile, P=pushTAN, etc.)
                        const mc_len = @min(tok.len, media.media_class.len);
                        @memcpy(media.media_class[0..mc_len], tok[0..mc_len]);
                        media.media_class_len = @intCast(mc_len);
                    } else if (tok_idx == 1 and tok.len == 1 and tok[0] >= '0' and tok[0] <= '9') {
                        // status: 1=active
                        media.status = tok[0] - '0';
                    }

                    // The medium name is the first text token after class and status:
                    // everything before it (card number/type, account, dates, list
                    // number) is numeric, and what follows (masked phone number,
                    // phone number, debit account IBAN) can be longer than the name.
                    if (best_name == null and tok_idx >= 2 and tok.len >= 3 and
                        !isAllDigits(tok) and std.mem.indexOfScalar(u8, tok, '*') == null)
                    {
                        best_name = tok;
                    }

                    tok_start = cp + 1;
                    tok_idx += 1;
                }
            }

            if (best_name) |name| {
                // Unescaped here; escapeFintsValue escapes it again in HKTAN.
                media.name_len = @intCast(unescapeInto(&media.name, name));
                out_media[count] = media;
                count += 1;
            }
        }

        pos = field_end;
        if (pos < segment.len) pos += 1; // skip '+' or '\''
    }

    return count;
}

fn isAllDigits(s: []const u8) bool {
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// Build TAN submission message.
/// Uses HNVSK/HNVSD security envelope.
pub fn buildTanResponse(session: *const FintsSession, tan: []const u8, buf: []u8) ?usize {
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    var sec_ref_buf: [7]u8 = undefined;
    const sec_ref = generateSecurityReference(&sec_ref_buf);

    // HNSHK (seg 2)
    inner_pos += writeSignatureHeader(&inner_buf, inner_pos, 2, session, sec_ref, session.tanSecFuncSlice()) orelse return null;

    // HKTAN submit:
    // - process "2" for regular TAN submit
    // - process "S" for decoupled status polling
    const tan_process = if (session.decoupled) "S" else "2";
    inner_pos += buildHktanProcessSubmit(session, tan_process, &inner_buf, inner_pos, 3, session.challenge_ref[0..session.challenge_ref_len]) orelse return null;

    // HNSHA (seg 4)
    const tan_payload = if (session.decoupled) "" else tan;
    inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 4, sec_ref, session.pinSlice(), tan_payload) orelse return null;

    return writeAuthEnvelope(session, session.tanSecFuncSlice(), buf, inner_buf[0..inner_pos], 4);
}

/// Build dialog end message with security envelope.
pub fn buildDialogEndWithSecFunc(session: *const FintsSession, sec_func: []const u8, buf: []u8) ?usize {
    var inner_buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &inner_buf); // holds the PIN (signature)
    var inner_pos: usize = 0;

    var sec_ref_buf: [7]u8 = undefined;
    const sec_ref = generateSecurityReference(&sec_ref_buf);

    // HNSHK (seg 2)
    inner_pos += writeSignatureHeader(&inner_buf, inner_pos, 2, session, sec_ref, sec_func) orelse return null;

    // HKEND (seg 3)
    inner_pos += writeSegment(&inner_buf, inner_pos, "HKEND", 3, 1, &.{
        session.dialogIdSlice(),
    }) orelse return null;

    // HNSHA (seg 4)
    inner_pos += writeSignatureFooter(&inner_buf, inner_pos, 4, sec_ref, session.pinSlice(), "") orelse return null;

    return writeAuthEnvelope(session, sec_func, buf, inner_buf[0..inner_pos], 4);
}

/// Parse a FinTS response message, updating session state.
pub fn parseResponse(session: *FintsSession, data: []const u8, out: *ParsedResponse) void {
    parseResponseAt(session, data, out, 0);
}

/// A real answer has one HNVSD envelope. An envelope inside an envelope is read
/// too (`depth` 1), deeper ones are ignored: the bank's bytes are untrusted, and
/// unbounded nesting ran the stack out.
fn parseResponseAt(session: *FintsSession, data: []const u8, out: *ParsedResponse, depth: u8) void {
    // Split by unescaped segment delimiter '
    var seg_iter = SegmentIterator{ .data = data, .pos = 0 };
    while (seg_iter.next()) |segment| {
        if (segment.len < 5) continue;

        // Parse segment header: ID:NUM:VER
        if (std.mem.startsWith(u8, segment, "HNHBK")) {
            // Extract dialog ID from HNHBK:1:3+SIZE+300+DIALOG_ID+MSG_NUM
            // Fields (after segment header): [0]=size, [1]=hbci_ver, [2]=dialog_id, [3]=msg_num
            var fpos: usize = 0;
            // Skip segment header (up to first +)
            while (fpos < segment.len and segment[fpos] != '+') : (fpos += 1) {}
            fpos += 1; // skip the +
            var scratch: [64]u8 = undefined;
            var field_idx: u8 = 0;
            while (field_idx < 2 and fpos <= segment.len) : (field_idx += 1) {
                fpos = readElement(segment, fpos, &scratch).end + 1; // size, hbci version
            }
            if (fpos <= segment.len) {
                const r = readElement(segment, fpos, &out.dialog_id);
                out.dialog_id_len = @intCast(r.len);
            }
        } else if (std.mem.startsWith(u8, segment, "HNVSD")) {
            // Security envelope contains inner segments
            if (extractEnvelopeContent(segment)) |inner| {
                const plen = @min(inner.len, 120);
                dbg.print("[FinTS Zig] HNVSD inner[0..{d}]='{s}'\n", .{ plen, inner[0..plen] });
                dbg.print("[FinTS Zig] HNVSD inner.len={d}, segment.len={d}\n", .{ inner.len, segment.len });
                if (depth < 2) parseResponseAt(session, inner, out, depth + 1);
            } else {
                dbg.print("[FinTS Zig] HNVSD: extractEnvelopeContent returned null!\n", .{});
            }
        } else if (std.mem.startsWith(u8, segment, "HIRMG") or std.mem.startsWith(u8, segment, "HIRMS")) {
            // Response codes
            parseResponseCodes(segment, out);
        } else if (std.mem.startsWith(u8, segment, "HNVSK")) {
            // Security header — skip
        } else if (std.mem.startsWith(u8, segment, "HISYN")) {
            // System ID response
            const plen = @min(segment.len, 80);
            dbg.print("[FinTS Zig] HISYN segment='{s}'\n", .{segment[0..plen]});
            extractSystemId(segment, out);
        } else if (std.mem.startsWith(u8, segment, "HITANS:")) {
            // TAN method params (version advertised by bank). Track highest seen version.
            var c: usize = 0;
            var colon_count: u8 = 0;
            var ver: u8 = 0;
            while (c < segment.len) : (c += 1) {
                if (segment[c] == ':') {
                    colon_count += 1;
                    if (colon_count == 2) {
                        c += 1;
                        while (c < segment.len and segment[c] >= '0' and segment[c] <= '9') : (c += 1) {
                            ver = ver *| 10 +| @as(u8, segment[c] - '0'); // saturate: banks' digits are untrusted
                        }
                        break;
                    }
                }
            }
            if (ver >= 2 and ver <= 7 and ver > session.hitans_max_version) {
                session.hitans_max_version = ver;
            }
            parseHitansMethods(session, segment, ver);
            applySelectedTanMethod(session);
        } else if (std.mem.startsWith(u8, segment, "HITABS:")) {
            // HKTAB versions the bank offers: python-fints uses the highest of 4 and 5.
            if (segmentVersion(segment) == 5) session.hktab_version = 5;
        } else if (std.mem.startsWith(u8, segment, "HITAN:")) {
            // TAN challenge / TAN submit feedback segment
            extractTanChallenge(segment, out);
        } else if (std.mem.startsWith(u8, segment, "HIBPA")) {
            // HIBPA:...+bpd_version+...
            var p: usize = 0;
            while (p < segment.len and segment[p] != '+') : (p += 1) {}
            if (p < segment.len) {
                p += 1;
                const start = p;
                while (p < segment.len and segment[p] >= '0' and segment[p] <= '9') : (p += 1) {}
                if (p > start) {
                    const parsed = std.fmt.parseInt(u16, segment[start..p], 10) catch 0;
                    if (parsed > 0) session.bpd_version = parsed;
                }
            }
        } else if (std.mem.startsWith(u8, segment, "HIUPA")) {
            // HIUPA:...+upd_version+...
            var p: usize = 0;
            while (p < segment.len and segment[p] != '+') : (p += 1) {}
            if (p < segment.len) {
                p += 1;
                const start = p;
                while (p < segment.len and segment[p] >= '0' and segment[p] <= '9') : (p += 1) {}
                if (p > start) {
                    const parsed = std.fmt.parseInt(u16, segment[start..p], 10) catch 0;
                    session.upd_version = parsed;
                }
            }
        } else if (std.mem.startsWith(u8, segment, "HIUPD")) {
            // Account data; extract Kontoverbindung (Ktonr:Unterkonto:280:BLZ) for HKKAZ parity.
            extractAccountKtvFromHiupd(session, segment);
        } else if (std.mem.startsWith(u8, segment, "HIKAZS:")) {
            // Statement parameter segment. Keep highest advertised HIKAZS/HKKAZ version.
            var c: usize = 0;
            var colon_count: u8 = 0;
            var ver: u8 = 0;
            while (c < segment.len) : (c += 1) {
                if (segment[c] == ':') {
                    colon_count += 1;
                    if (colon_count == 2) {
                        c += 1;
                        while (c < segment.len and segment[c] >= '0' and segment[c] <= '9') : (c += 1) {
                            ver = ver *| 10 +| @as(u8, segment[c] - '0'); // saturate: banks' digits are untrusted
                        }
                        break;
                    }
                }
            }
            if (ver >= 5 and ver <= 7) {
                session.supports_mt940 = true;
                if (ver > session.hikaz_version) session.hikaz_version = ver;
            }
        } else if (std.mem.startsWith(u8, segment, "HICAZS:")) {
            // CAMT statement parameter segment. If present, bank supports HKCAZ/HICAZ.
            session.supports_camt = true;
            extractCamtFormatFromHicazs(session, segment);
        } else if (std.mem.startsWith(u8, segment, "HITAB")) {
            // TAN media list response — parse TAN medium names.
            const remaining = out.tan_media.len - out.tan_media_count;
            if (remaining > 0) {
                const found = parseHitab(segment, out.tan_media[out.tan_media_count..]);
                out.tan_media_count += found;
            }
        } else if (std.mem.startsWith(u8, segment, "HIKAZ")) {
            // Account statements (MT940 data)
            extractMt940(segment, out);
        } else if (std.mem.startsWith(u8, segment, "HICAZ")) {
            // Account statements (CAMT XML data)
            extractCamtXml(segment, out);
        }
    }

    // Update session from response
    if (out.dialog_id_len > 0) {
        const len = out.dialog_id_len;
        @memcpy(session.dialog_id[0..len], out.dialog_id[0..len]);
        session.dialog_id_len = len;
    }
    if (out.system_id_len > 0) {
        const len = out.system_id_len;
        @memcpy(session.system_id[0..len], out.system_id[0..len]);
        session.system_id_len = len;
    }
    if (out.has_tan_request) {
        session.has_pending_tan = true;
        session.decoupled = out.decoupled;
        // Reset previous TAN payload first, then copy what is present in this response.
        session.challenge_len = 0;
        session.challenge_hhduc_len = 0;
        // Keep the previous task reference when this response has none: decoupled
        // status polls must keep quoting the reference of the original challenge.
        if (out.challenge_len > 0) {
            @memcpy(session.challenge[0..out.challenge_len], out.challenge[0..out.challenge_len]);
            session.challenge_len = out.challenge_len;
        }
        if (out.challenge_hhduc_len > 0) {
            @memcpy(session.challenge_hhduc[0..out.challenge_hhduc_len], out.challenge_hhduc[0..out.challenge_hhduc_len]);
            session.challenge_hhduc_len = out.challenge_hhduc_len;
        }
        if (out.challenge_ref_len > 0) {
            @memcpy(session.challenge_ref[0..out.challenge_ref_len], out.challenge_ref[0..out.challenge_ref_len]);
            session.challenge_ref_len = out.challenge_ref_len;
        }
    } else {
        // No TAN request in this response; clear stale challenge state.
        session.has_pending_tan = false;
        session.decoupled = false;
        session.challenge_len = 0;
        session.challenge_hhduc_len = 0;
    }
}

// ============================================================
// Internal: Segment Writing
// ============================================================

/// Write HKIDN segment with proper DEG for Kreditinstitutskennung (280:BLZ).
/// The colon in the DEG must NOT be escaped (it's a structural group separator).
fn writeHkidn(buf: []u8, offset: usize, num: u16, blz: []const u8, kunden_id: []const u8, system_id: []const u8, system_status: []const u8) ?usize {
    var pos: usize = offset;
    if (buf.len - pos < 100) return null;

    // HKIDN:num:2+280:BLZ+kunden_id+system_id+system_status'
    const header = "HKIDN:";
    @memcpy(buf[pos .. pos + header.len], header);
    pos += header.len;
    pos += writeUint(buf[pos..], num) orelse return null;
    const ver = ":2+280:";
    @memcpy(buf[pos .. pos + ver.len], ver);
    pos += ver.len;
    // BLZ (8 digits, no escaping needed)
    const blz_len = @min(blz.len, 8);
    @memcpy(buf[pos .. pos + blz_len], blz[0..blz_len]);
    pos += blz_len;
    // +kunden_id
    buf[pos] = '+';
    pos += 1;
    pos += escapeFintsValue(buf[pos..], kunden_id) orelse return null;
    // +system_id
    buf[pos] = '+';
    pos += 1;
    pos += escapeFintsValue(buf[pos..], system_id) orelse return null;
    // +system_status
    buf[pos] = '+';
    pos += 1;
    pos += escapeFintsValue(buf[pos..], system_status) orelse return null;
    // Segment terminator
    buf[pos] = '\'';
    pos += 1;

    return pos - offset;
}

/// Write a FinTS segment: ID:NUM:VER+DE1+DE2+...+'
fn writeSegment(buf: []u8, offset: usize, id: []const u8, num: u16, ver: u8, des: []const []const u8) ?usize {
    var pos: usize = offset;
    const remaining = buf.len - pos;
    if (remaining < id.len + 10) return null;

    // Header: ID:NUM:VER
    @memcpy(buf[pos .. pos + id.len], id);
    pos += id.len;
    buf[pos] = ':';
    pos += 1;
    pos += writeUint(buf[pos..], num) orelse return null;
    buf[pos] = ':';
    pos += 1;
    pos += writeUint(buf[pos..], ver) orelse return null;

    // Data elements
    for (des) |de| {
        if (pos >= buf.len) return null;
        buf[pos] = '+';
        pos += 1;
        pos += escapeFintsValue(buf[pos..], de) orelse return null;
    }

    // Segment terminator
    if (pos >= buf.len) return null;
    buf[pos] = '\'';
    pos += 1;

    return pos - offset;
}

/// Write HNHBK...HNHBS envelope around inner segments.
/// hnhbs_num: explicit HNHBS segment number. If 0, auto-calculated from inner segment count.
fn writeEnvelopeWithNum(session: *const FintsSession, buf: []u8, inner: []const u8, hnhbs_num: u16) ?usize {
    // HNHBK header: HNHBK:1:3+MSGSIZE+300+DIALOG_ID+MSG_NUM'
    // HNHBS trailer: HNHBS:N:1+MSG_NUM'

    // Build trailer first to know its size
    var trailer_buf: [64]u8 = undefined;
    const seg_num = if (hnhbs_num > 0) hnhbs_num else 2 + countSegments(inner);
    var msg_num_buf: [6]u8 = undefined;
    const msg_num_len = writeUint(&msg_num_buf, session.msg_num) orelse return null;
    const trailer_len = writeSegment(&trailer_buf, 0, "HNHBS", seg_num, 1, &.{
        msg_num_buf[0..msg_num_len],
    }) orelse return null;

    // Build header placeholder — we'll patch the size
    var header_buf: [128]u8 = undefined;
    // Total message size = header + inner + trailer
    // Header has fixed 12-digit size field
    const estimated_header_len = 30 + session.dialog_id_len; // rough estimate
    const total_size = estimated_header_len + inner.len + trailer_len;

    var size_str: [12]u8 = undefined;
    formatFixedWidth(&size_str, total_size);

    var header_pos: usize = 0;
    const header_seg = "HNHBK:1:3+" ++ "";
    @memcpy(header_buf[header_pos .. header_pos + header_seg.len], header_seg);
    header_pos += header_seg.len;
    @memcpy(header_buf[header_pos .. header_pos + 12], &size_str);
    header_pos += 12;
    header_buf[header_pos] = '+';
    header_pos += 1;
    // HBCI version
    const ver = "300";
    @memcpy(header_buf[header_pos .. header_pos + ver.len], ver);
    header_pos += ver.len;
    header_buf[header_pos] = '+';
    header_pos += 1;
    // Dialog ID
    header_pos += escapeFintsValue(header_buf[header_pos..], session.dialogIdSlice()) orelse return null;
    header_buf[header_pos] = '+';
    header_pos += 1;
    // Message number (python-fints renders this as plain numeric, not zero-padded)
    header_pos += writeUint(header_buf[header_pos..], session.msg_num) orelse return null;
    header_buf[header_pos] = '\'';
    header_pos += 1;

    // Recalculate with actual header size
    const actual_total = header_pos + inner.len + trailer_len;
    formatFixedWidth(&size_str, actual_total);
    // Patch size in header (starts at position 10 = after "HNHBK:1:3+")
    @memcpy(header_buf[10 .. 10 + 12], &size_str);

    // Assemble
    if (buf.len < actual_total) return null;
    var pos: usize = 0;
    @memcpy(buf[pos .. pos + header_pos], header_buf[0..header_pos]);
    pos += header_pos;
    @memcpy(buf[pos .. pos + inner.len], inner);
    pos += inner.len;
    @memcpy(buf[pos .. pos + trailer_len], trailer_buf[0..trailer_len]);
    pos += trailer_len;

    return pos;
}

/// Write HNHBK...HNHBS envelope (auto segment numbering for bare messages).
fn writeEnvelope(session: *const FintsSession, buf: []u8, inner: []const u8) ?usize {
    return writeEnvelopeWithNum(session, buf, inner, 0);
}

/// Write HNSHK (signature header) segment for PIN/TAN.
/// Fields per python-fints: security_profile, security_function, security_reference,
/// security_application_area, security_role, security_identification_details,
/// security_reference_number, security_datetime, hash_algorithm, signature_algorithm, key_name.
fn writeSignatureHeader(buf: []u8, offset: usize, num: u16, session: *const FintsSession, sec_ref: []const u8, sec_func: []const u8) ?usize {
    var pos: usize = offset;
    const remaining = buf.len - pos;
    if (remaining < 256) return null;

    // HNSHK:num:4+PIN:1+sec_func+sec_ref+1+1+1::sys_id+1+1:DATE:TIME+1:999:1+6:10:16+280:BLZ:user:S:0:0'
    const header = "HNSHK:";
    @memcpy(buf[pos .. pos + header.len], header);
    pos += header.len;
    pos += writeUint(buf[pos..], num) orelse return null;

    // HNSHK always uses PIN:1 (signature header). Only HNVSK uses PIN:2.
    const part1a = ":4+PIN:1+";
    @memcpy(buf[pos .. pos + part1a.len], part1a);
    pos += part1a.len;

    // Security function (999 for sync, 902 for photoTAN, etc.)
    @memcpy(buf[pos .. pos + sec_func.len], sec_func);
    pos += sec_func.len;

    buf[pos] = '+';
    pos += 1;

    // Security reference
    @memcpy(buf[pos .. pos + sec_ref.len], sec_ref);
    pos += sec_ref.len;

    // +SHM+ISS+ident(MS::system_id)+ref_num+datetime+hash+sig+key_name
    // security_identification_details = role 1 (message sender, python-fints
    // IdentifiedRole.MS) + system_id. Was 2 (receiver) until 2026-12; Comdirect took both.
    const part2a = "+1+1+1::";
    @memcpy(buf[pos .. pos + part2a.len], part2a);
    pos += part2a.len;

    // System ID (0 for sync, real ID after sync)
    pos += escapeFintsValue(buf[pos..], session.systemIdSlice()) orelse return null;

    var date_buf: [8]u8 = undefined;
    var time_buf: [6]u8 = undefined;
    fillCurrentDateTime(&date_buf, &time_buf);

    const part2b = "+1+1:";
    @memcpy(buf[pos .. pos + part2b.len], part2b);
    pos += part2b.len;
    @memcpy(buf[pos .. pos + 8], &date_buf);
    pos += 8;
    buf[pos] = ':';
    pos += 1;
    @memcpy(buf[pos .. pos + 6], &time_buf);
    pos += 6;
    const part2c = "+1:999:1+6:10:16+280:";
    @memcpy(buf[pos .. pos + part2c.len], part2c);
    pos += part2c.len;

    // BLZ
    @memcpy(buf[pos .. pos + 8], &session.blz);
    pos += 8;
    buf[pos] = ':';
    pos += 1;

    // user_id
    // Kunden-ID in the key name, escaped (a login like "max@mail.de" has '@').
    pos += escapeFintsValue(buf[pos..], session.userIdSlice()) orelse return null;

    // :S:0:0'
    const part3 = ":S:0:0'";
    @memcpy(buf[pos .. pos + part3.len], part3);
    pos += part3.len;

    return pos - offset;
}

/// Write HNSHA (signature footer) segment with PIN and optional TAN.
fn writeSignatureFooter(buf: []u8, offset: usize, num: u16, sec_ref: []const u8, pin: []const u8, tan: []const u8) ?usize {
    var pos: usize = offset;
    const remaining = buf.len - pos;
    if (remaining < 128) return null;

    // HNSHA:num:2+sec_ref++pin(:tan)?'
    const header = "HNSHA:";
    @memcpy(buf[pos .. pos + header.len], header);
    pos += header.len;
    pos += writeUint(buf[pos..], num) orelse return null;

    const part1 = ":2+";
    @memcpy(buf[pos .. pos + part1.len], part1);
    pos += part1.len;

    @memcpy(buf[pos .. pos + sec_ref.len], sec_ref);
    pos += sec_ref.len;

    // ++PIN
    @memcpy(buf[pos .. pos + 2], "++");
    pos += 2;

    // Escaped like every value: a PIN with + : ' ? or @ broke the message.
    pos += escapeFintsValue(buf[pos..], pin) orelse return null;

    // :TAN (if provided)
    if (tan.len > 0) {
        if (pos + 1 > buf.len) return null;
        buf[pos] = ':';
        pos += 1;
        pos += escapeFintsValue(buf[pos..], tan) orelse return null;
    }

    if (pos + 1 > buf.len) return null;
    buf[pos] = '\'';
    pos += 1;

    return pos - offset;
}

/// Wrap inner segments (which include HNSHK/HNSHA) in HNVSK + HNVSD envelope.
/// last_inner_seg: the segment number of the last segment inside HNVSD (e.g. HNSHA).
/// HNHBS will be last_inner_seg + 1.
fn writeAuthEnvelope(session: *const FintsSession, sec_func: []const u8, buf: []u8, inner: []const u8, last_inner_seg: u16) ?usize {
    var sec_buf: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &sec_buf); // the signed segments, PIN included
    var sec_pos: usize = 0;

    // HNVSK:998:3 — Security header (dummy encryption for PIN/TAN)
    // Fields: security_profile(PIN:1) + security_function(998) + security_role(1) +
    //         security_identification(1::0) + security_datetime(1:DATE:TIME) +
    //         encryption_algorithm(2:2:13:@8@\0\0\0\0\0\0\0\0:5:1) +
    //         key_name(280:BLZ:user:V:0:0) + compression(0)
    var hnvsk_buf: [256]u8 = undefined;
    var vsk_pos: usize = 0;

    // python-fints parity: one-step (999) uses profile PIN:1, two-step methods use PIN:2.
    const pin_ver: []const u8 = if (std.mem.eql(u8, sec_func, "999")) "1" else "2";

    // Part before system_id in security_identification
    const vsk_h1 = "HNVSK:998:3+PIN:";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_h1.len], vsk_h1);
    vsk_pos += vsk_h1.len;
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + pin_ver.len], pin_ver);
    vsk_pos += pin_ver.len;
    // security_identification_details = role 1 (message sender) + system_id
    const vsk_h2 = "+998+1+1::";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_h2.len], vsk_h2);
    vsk_pos += vsk_h2.len;

    // System ID in security_identification (0 for sync, real after sync)
    vsk_pos += escapeFintsValue(hnvsk_buf[vsk_pos..], session.systemIdSlice()) orelse return null;

    var date_buf: [8]u8 = undefined;
    var time_buf: [6]u8 = undefined;
    fillCurrentDateTime(&date_buf, &time_buf);

    const vsk_part1 = "+1:";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_part1.len], vsk_part1);
    vsk_pos += vsk_part1.len;
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + 8], &date_buf);
    vsk_pos += 8;
    hnvsk_buf[vsk_pos] = ':';
    vsk_pos += 1;
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + 6], &time_buf);
    vsk_pos += 6;
    const vsk_part1b = "+2:2:13:@8@";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_part1b.len], vsk_part1b);
    vsk_pos += vsk_part1b.len;

    // 8 null bytes (encryption key value — dummy for PIN/TAN)
    @memset(hnvsk_buf[vsk_pos .. vsk_pos + 8], 0);
    vsk_pos += 8;

    // Part after binary key value, up to BLZ
    const vsk_part2 = ":5:1+280:";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_part2.len], vsk_part2);
    vsk_pos += vsk_part2.len;

    // BLZ
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + 8], &session.blz);
    vsk_pos += 8;
    hnvsk_buf[vsk_pos] = ':';
    vsk_pos += 1;

    // user_id
    const uid_len = escapeFintsValue(hnvsk_buf[vsk_pos..], session.userIdSlice()) orelse return null;
    vsk_pos += uid_len;

    const vsk_suffix = ":V:0:0+0'";
    @memcpy(hnvsk_buf[vsk_pos .. vsk_pos + vsk_suffix.len], vsk_suffix);
    vsk_pos += vsk_suffix.len;

    @memcpy(sec_buf[sec_pos .. sec_pos + vsk_pos], hnvsk_buf[0..vsk_pos]);
    sec_pos += vsk_pos;

    // HNVSD:999:1+@len@inner_data'
    const hnvsd_prefix = "HNVSD:999:1+@";
    @memcpy(sec_buf[sec_pos .. sec_pos + hnvsd_prefix.len], hnvsd_prefix);
    sec_pos += hnvsd_prefix.len;

    // Write length as decimal
    sec_pos += writeUint(sec_buf[sec_pos..], @intCast(inner.len)) orelse return null;

    sec_buf[sec_pos] = '@';
    sec_pos += 1;

    // Write the inner data
    if (sec_pos + inner.len + 1 >= sec_buf.len) return null;
    @memcpy(sec_buf[sec_pos .. sec_pos + inner.len], inner);
    sec_pos += inner.len;

    sec_buf[sec_pos] = '\'';
    sec_pos += 1;

    return writeEnvelopeWithNum(session, buf, sec_buf[0..sec_pos], last_inner_seg + 1);
}

// ============================================================
// Internal: Response Parsing
// ============================================================

/// Iterator that splits FinTS message by unescaped ' delimiter.
/// Handles @len@ binary data blocks (skips over them without splitting).
const SegmentIterator = struct {
    data: []const u8,
    pos: usize,

    fn next(self: *SegmentIterator) ?[]const u8 {
        if (self.pos >= self.data.len) return null;

        const start = self.pos;
        while (self.pos < self.data.len) {
            // Skip @len@ binary data blocks
            if (self.data[self.pos] == '@' and !isEscaped(self.data, self.pos)) {
                if (self.parseBinaryLen()) |bin_len| {
                    self.pos += @min(bin_len, self.data.len - self.pos); // skip binary content, never past the end
                    continue;
                }
            }
            if (self.data[self.pos] == '\'' and !isEscaped(self.data, self.pos)) {
                const segment = self.data[start..self.pos];
                self.pos += 1;
                if (segment.len > 0) return segment;
                return self.next();
            }
            self.pos += 1;
        }

        // Remaining data (no trailing ')
        if (start < self.data.len) return self.data[start..];
        return null;
    }

    /// Parse @len@ and advance pos past the closing @. Returns the binary length to skip.
    fn parseBinaryLen(self: *SegmentIterator) ?usize {
        var p = self.pos + 1; // skip opening @
        var len: usize = 0;
        var has_digits = false;
        while (p < self.data.len and self.data[p] >= '0' and self.data[p] <= '9') : (p += 1) {
            len = len *| 10 +| (self.data[p] - '0'); // saturate: untrusted
            has_digits = true;
        }
        if (!has_digits or p >= self.data.len or self.data[p] != '@') return null;
        // Advance past closing @ and the binary data
        self.pos = p + 1; // past closing @
        return len;
    }
};

/// One data element from `start`: up to the next '+' or apostrophe that isn't
/// escaped with '?', unescaped into `out`. Returns bytes written and end index.
/// Bank ids are random: Comdirect's system id "vc+xyXO..." arrives as "vc?+xyXO...".
fn readElement(segment: []const u8, start: usize, out: []u8) struct { len: usize, end: usize } {
    var i = start;
    var n: usize = 0;
    while (i < segment.len) {
        const c = segment[i];
        if (c == '?' and i + 1 < segment.len) {
            if (n < out.len) {
                out[n] = segment[i + 1];
                n += 1;
            }
            i += 2;
            continue;
        }
        if (c == '+' or c == '\'') break;
        if (n < out.len) {
            out[n] = c;
            n += 1;
        }
        i += 1;
    }
    return .{ .len = n, .end = i };
}

/// The byte at `pos` is escaped when an odd number of '?' stands right before
/// it: "??+" is an escaped '?' followed by a real '+'.
fn isEscaped(data: []const u8, pos: usize) bool {
    var n: usize = 0;
    var i = pos;
    while (i > 0 and data[i - 1] == '?') : (i -= 1) n += 1;
    return n % 2 == 1;
}

/// A delimited FinTS value without its '?' escapes.
fn unescapeInto(out: []u8, raw: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len and n < out.len) {
        if (raw[i] == '?' and i + 1 < raw.len) i += 1;
        out[n] = raw[i];
        n += 1;
        i += 1;
    }
    return n;
}

/// Version from a segment header "NAME:number:version[:ref]".
fn segmentVersion(segment: []const u8) u8 {
    var it = std.mem.splitScalar(u8, segment[0 .. std.mem.indexOfScalar(u8, segment, '+') orelse segment.len], ':');
    _ = it.next();
    _ = it.next();
    return std.fmt.parseInt(u8, it.next() orelse return 0, 10) catch 0;
}

/// ING (ING-DiBa) only accepts one-step PIN/TAN; see root.zig selectTanSecFuncFromSync.
pub const ing_blz = "50010517";

pub fn findTanMethod(session: *const FintsSession, sec_func: []const u8) ?*const TanMethod {
    for (session.tan_methods[0..session.tan_method_count]) |*m| {
        if (std.mem.eql(u8, &m.sec_func, sec_func)) return m;
    }
    return null;
}

/// Pick a TAN method the user is allowed to use from the 3920 parameters
/// ("3920::text:910:911:923"), checked against the methods the bank defined in
/// HITANS. App-approval (decoupled) methods win over ones that need a typed TAN:
/// there is no chipTAN flicker UI, so pushTAN is the one a user can finish.
pub fn selectTanMethodFromCodes(sync_resp: *const ParsedResponse, session: *const FintsSession) ?[3]u8 {
    var first: ?[3]u8 = null;
    for (sync_resp.codes[0..sync_resp.code_count]) |*c| {
        if (!std.mem.eql(u8, c.codeSlice(), "3920")) continue;
        var it = std.mem.splitScalar(u8, c.parameterSlice(), ':');
        while (it.next()) |tok| {
            if (tok.len != 3 or std.mem.eql(u8, tok, "999")) continue;
            if (!std.ascii.isDigit(tok[0]) or !std.ascii.isDigit(tok[1]) or !std.ascii.isDigit(tok[2])) continue;
            if (session.tan_method_count > 0) {
                const m = findTanMethod(session, tok) orelse continue;
                if (m.tan_process != '2') continue; // only process variant 2 is implemented
                if (m.decoupled) return tok[0..3].*;
            }
            if (first == null) first = tok[0..3].*;
        }
    }
    return first;
}

/// Copy the selected method's BPD parameters into the session. The HKTAN version
/// must be the HITANS version that defines the method (python-fints parity):
/// a bank may define chipTAN in HITANS v6 and pushTAN in v7.
pub fn applySelectedTanMethod(session: *FintsSession) void {
    const m = findTanMethod(session, session.tanSecFuncSlice()) orelse {
        session.hitan_version = session.hitans_max_version;
        return;
    };
    session.hitan_version = m.hitans_version;
    session.tan_description_required = m.description_required;
    session.tan_supported_media_number = m.supported_media_number;
    session.tan_response_hhd_uc_required = m.response_hhd_uc_required;
    // App-approval methods go to the user's registered app; Sparkasse accepts an empty
    // medium name there (python-fints note), and HKTAB outside a dialog is unproven.
    // So only typed-TAN methods (e.g. smsTAN with several phones) ask the user to pick.
    session.tan_medium_required = (m.supported_media_number > 1 and m.description_required == 2 and !m.decoupled);
    if (m.decoupled_max_poll_number > 0) session.decoupled_max_poll_number = m.decoupled_max_poll_number;
    if (m.wait_before_first_poll > 0) session.wait_before_first_poll = m.wait_before_first_poll;
    if (m.wait_before_next_poll > 0) session.wait_before_next_poll = m.wait_before_next_poll;
    session.automated_polling_allowed = m.automated_polling_allowed;
}

/// Parse the TwoStepParameters entries of one HITANS segment into session.tan_methods.
/// Layout: HITANS:n:v:ref+max+min+class+<J:N:0:> then fixed-width entries, colon separated.
fn parseHitansMethods(session: *FintsSession, segment: []const u8, ver: u8) void {
    // Tokens per entry and positions inside one entry, per HITANS version (python-fints formals).
    const Layout = struct { width: u8, desc: u8, hhd_uc: u8, media: u8 };
    const none: u8 = 255;
    const layout: Layout = switch (ver) {
        2 => .{ .width = 15, .desc = none, .hhd_uc = none, .media = none },
        3 => .{ .width = 18, .desc = 16, .hhd_uc = none, .media = 17 },
        5 => .{ .width = 22, .desc = 20, .hhd_uc = none, .media = 21 },
        6 => .{ .width = 21, .desc = 18, .hhd_uc = 19, .media = 20 },
        7 => .{ .width = 26, .desc = 18, .hhd_uc = 19, .media = 20 },
        else => return, // v1/v4: no HKTAN builder for them
    };

    // The parameter DEG is the 4th data element after the segment header.
    var pos: usize = 0;
    var plus_seen: u8 = 0;
    while (pos < segment.len and plus_seen < 4) : (pos += 1) {
        if (segment[pos] == '+' and !isEscaped(segment, pos)) plus_seen += 1;
    }
    if (plus_seen < 4) return;
    var end = pos;
    while (end < segment.len) : (end += 1) {
        if ((segment[end] == '+' or segment[end] == '\'') and !isEscaped(segment, end)) break;
    }
    const deg = segment[pos..end];

    const prefix_tokens: usize = 3; // onestep_allowed : multiple_tasks : hash_algorithm
    var tok_index: usize = 0;
    var tok_start: usize = 0;
    var m: TanMethod = undefined;
    var i: usize = 0;
    while (i <= deg.len) : (i += 1) {
        if (i < deg.len and !(deg[i] == ':' and !isEscaped(deg, i))) continue;
        const tok = deg[tok_start..i];
        tok_start = i + 1;
        defer tok_index += 1;
        if (tok_index < prefix_tokens) continue;

        const idx: u8 = @intCast((tok_index - prefix_tokens) % layout.width);
        if (idx == 0) {
            m = .{
                .sec_func = "000".*,
                .hitans_version = ver,
                .tan_process = 0,
                .description_required = 0,
                .supported_media_number = 0,
                .response_hhd_uc_required = false,
                .decoupled = false,
                .decoupled_max_poll_number = 0,
                .wait_before_first_poll = 0,
                .wait_before_next_poll = 0,
                .automated_polling_allowed = true,
            };
            if (tok.len == 3) @memcpy(&m.sec_func, tok);
        } else if (idx == 1) {
            if (tok.len > 0) m.tan_process = tok[0];
        } else if (idx == 3 and ver == 7) {
            // DK TAN-Verfahren: "Decoupled" / "DecoupledPush"
            if (std.ascii.startsWithIgnoreCase(tok, "decoupled")) m.decoupled = true;
        } else if (idx == layout.desc) {
            if (tok.len > 0 and tok[0] >= '0' and tok[0] <= '2') m.description_required = tok[0] - '0';
        } else if (idx == layout.hhd_uc) {
            m.response_hhd_uc_required = (tok.len > 0 and tok[0] == 'J');
        } else if (idx == layout.media) {
            m.supported_media_number = parseSmallUint(tok);
        } else if (ver == 7 and idx == 21) {
            m.decoupled_max_poll_number = parseSmallUint(tok);
            if (m.decoupled_max_poll_number > 0) m.decoupled = true;
        } else if (ver == 7 and idx == 22) {
            m.wait_before_first_poll = parseSmallUint(tok);
        } else if (ver == 7 and idx == 23) {
            m.wait_before_next_poll = parseSmallUint(tok);
        } else if (ver == 7 and idx == 25) {
            m.automated_polling_allowed = !(tok.len > 0 and tok[0] == 'N');
        }

        // Entry complete (or input ended inside the last entry): store it.
        const last_of_entry = idx == layout.width - 1;
        if ((last_of_entry or i == deg.len) and idx >= 1 and !std.mem.eql(u8, &m.sec_func, "000")) {
            storeTanMethod(session, m);
            m.sec_func = "000".*;
        }
    }
}

fn storeTanMethod(session: *FintsSession, m: TanMethod) void {
    for (session.tan_methods[0..session.tan_method_count]) |*existing| {
        if (std.mem.eql(u8, &existing.sec_func, &m.sec_func)) {
            // Same method in several HITANS versions: the highest version wins.
            if (m.hitans_version >= existing.hitans_version) existing.* = m;
            return;
        }
    }
    if (session.tan_method_count >= max_tan_methods) return;
    session.tan_methods[session.tan_method_count] = m;
    session.tan_method_count += 1;
}

/// Parse a small decimal, clamped to 255 (BPD poll counts go up to 999).
fn parseSmallUint(tok: []const u8) u8 {
    if (tok.len == 0) return 0;
    const v = std.fmt.parseInt(u16, tok, 10) catch return 0;
    return @intCast(@min(v, 255));
}

fn parseResponseCodes(segment: []const u8, out: *ParsedResponse) void {
    // Format: HIRMG:2:2+CODE:TEXT+CODE:TEXT+...
    // or HIRMS:3:2:REF+CODE:TEXT+...
    // Find the first + to skip the header
    var pos: usize = 0;
    while (pos < segment.len and segment[pos] != '+') : (pos += 1) {}
    if (pos >= segment.len) return;
    pos += 1;

    // Parse each code group (separated by +)
    while (pos < segment.len) {
        // Read one response group first (until next unescaped '+').
        const group_start = pos;
        while (pos < segment.len) {
            if (segment[pos] == '+' and !isEscaped(segment, pos)) break;
            pos += 1;
        }
        const group = segment[group_start..pos];
        if (group.len < 4) {
            if (pos < segment.len and segment[pos] == '+') pos += 1;
            continue;
        }
        if (out.code_count >= 16) break;

        var code = &out.codes[out.code_count];
        @memset(&code.code, 0);
        @memset(&code.reference, 0);
        @memset(&code.text, 0);
        @memset(&code.parameter, 0);
        code.reference_len = 0;
        code.text_len = 0;
        code.parameter_len = 0;

        // Split group by unescaped ':' into up to 4 parts:
        // - HIRMG style: code:text
        // - HIRMS style: code:reference:text:parameter
        var part_start: usize = 0;
        var parts: [4][]const u8 = .{ "", "", "", "" };
        var part_count: u8 = 0;
        var gp: usize = 0;
        while (gp <= group.len and part_count < 4) : (gp += 1) {
            if (gp == group.len or (group[gp] == ':' and !isEscaped(group, gp))) {
                // 4th part = all remaining parameters ("910:911:923"), not just the first.
                const end = if (part_count == 3) group.len else gp;
                parts[part_count] = group[part_start..end];
                part_count += 1;
                part_start = gp + 1;
            }
        }

        const code_src = parts[0];
        if (code_src.len < 4) {
            if (pos < segment.len and segment[pos] == '+') pos += 1;
            continue;
        }
        @memcpy(code.code[0..4], code_src[0..4]);

        if (part_count >= 3) {
            // code:reference:text(:parameter)
            const ref_len = @min(parts[1].len, code.reference.len);
            @memcpy(code.reference[0..ref_len], parts[1][0..ref_len]);
            code.reference_len = @intCast(ref_len);

            const text_len = @min(parts[2].len, code.text.len);
            @memcpy(code.text[0..text_len], parts[2][0..text_len]);
            code.text_len = @intCast(text_len);

            if (part_count >= 4) {
                const param_len = @min(parts[3].len, code.parameter.len);
                @memcpy(code.parameter[0..param_len], parts[3][0..param_len]);
                code.parameter_len = @intCast(param_len);
            }
        } else if (part_count >= 2) {
            // code:text
            const text_len = @min(parts[1].len, code.text.len);
            @memcpy(code.text[0..text_len], parts[1][0..text_len]);
            code.text_len = @intCast(text_len);
        }

        out.code_count += 1;

        // 3955 = "approve in your app" (decoupled SCA), 3956 = approval still pending.
        // The accompanying HITAN echoes the request's TAN process, so the code is the signal.
        if (std.mem.eql(u8, &code.code, "3955") or std.mem.eql(u8, &code.code, "3956")) {
            out.decoupled = true;
        }

        // Check for dialog_id in certain response codes
        if (std.mem.eql(u8, &code.code, "0020")) {
            // Dialog-ID is usually in HNHBK, but extract from HIRMG if present
        }

        if (pos < segment.len and segment[pos] == '+') pos += 1;
    }
}

fn extractSystemId(segment: []const u8, out: *ParsedResponse) void {
    // HISYN:N:V+system_id'
    var pos: usize = 0;
    while (pos < segment.len and segment[pos] != '+') : (pos += 1) {}
    if (pos >= segment.len) return;
    pos += 1;

    const r = readElement(segment, pos, &out.system_id);
    out.system_id_len = @intCast(r.len);
}

fn extractTanChallenge(segment: []const u8, out: *ParsedResponse) void {
    // HITAN:N:V+... (field mapping depends on HITAN version)
    out.has_tan_request = true;

    // Parse HITAN version from header (HITAN:<num>:<ver>...)
    var hitan_ver: u8 = 0;
    var c: usize = 0;
    var colon_count: u8 = 0;
    while (c < segment.len) : (c += 1) {
        if (segment[c] == ':') {
            colon_count += 1;
            if (colon_count == 2) {
                c += 1;
                while (c < segment.len and segment[c] >= '0' and segment[c] <= '9') : (c += 1) {
                    hitan_ver = hitan_ver *| 10 +| @as(u8, segment[c] - '0'); // saturate: untrusted
                }
                break;
            }
        }
    }

    // python-fints mapping:
    // HITAN6/7: field2=task_hash_value, field3=task_reference, field4=challenge, field5=challenge_hhduc
    // older HITAN variants: field2=task_reference, field4=challenge, field5=challenge_hhduc
    const ref_field_num: u8 = if (hitan_ver >= 6) 3 else 2;
    const challenge_field_num: u8 = 4;
    const hhduc_field_num: u8 = 5;

    // Split by + to find challenge fields
    var field_num: u8 = 0;
    var pos: usize = 0;

    // Skip segment header
    while (pos < segment.len and segment[pos] != '+') : (pos += 1) {}
    if (pos >= segment.len) return;
    pos += 1;
    field_num = 1;

    while (pos < segment.len) {
        const field_start = pos;
        var parsed_binary_field = false;

        // FinTS binary fields are encoded as @len@<raw-bytes>. Those bytes may contain
        // '+' or '\'' and must be consumed by length, not delimiter scanning.
        if (segment[pos] == '@') {
            var p = pos + 1;
            var bin_len: usize = 0;
            var has_digits = false;
            while (p < segment.len and segment[p] >= '0' and segment[p] <= '9') : (p += 1) {
                has_digits = true;
                bin_len = bin_len *| 10 +| @as(usize, segment[p] - '0'); // saturate: untrusted
            }
            if (has_digits and p < segment.len and segment[p] == '@') {
                const data_start = p + 1;
                if (data_start <= segment.len and bin_len <= (segment.len - data_start)) {
                    pos = data_start + bin_len;
                    parsed_binary_field = true;
                }
            }
        }

        if (!parsed_binary_field) {
            // Find next unescaped '+' or segment terminator.
            while (pos < segment.len) {
                if ((segment[pos] == '+' or segment[pos] == '\'') and !isEscaped(segment, pos)) break;
                pos += 1;
            }
        }
        const field = segment[field_start..pos];

        if (field_num == 1) {
            // Process variant — check for "S" (decoupled)
            if (std.mem.eql(u8, field, "S")) {
                out.decoupled = true;
            }
        } else if (field_num == ref_field_num) {
            // Task reference, unescaped (written back escaped by writeSegment).
            out.challenge_ref_len = @intCast(unescapeInto(&out.challenge_ref, field));
        } else if (field_num == challenge_field_num) {
            // Challenge text, unescaped (shown to the user).
            out.challenge_len = @intCast(unescapeInto(&out.challenge, field));
        } else if (field_num == hhduc_field_num) {
            // Challenge HHDUC — photoTAN image data
            // May be prefixed with @len@ binary marker
            if (std.mem.indexOf(u8, field, "@")) |at_pos| {
                const after = field[at_pos + 1 ..];
                if (std.mem.indexOf(u8, after, "@")) |end_at| {
                    const data_start = at_pos + 1 + end_at + 1;
                    if (data_start < field.len) {
                        const data = field[data_start..];
                        const copy_len = @min(data.len, 8192);
                        @memcpy(out.challenge_hhduc[0..copy_len], data[0..copy_len]);
                        out.challenge_hhduc_len = @intCast(copy_len);
                    }
                }
            } else if (field.len > 0) {
                // Raw data without @len@ prefix
                const copy_len = @min(field.len, 8192);
                @memcpy(out.challenge_hhduc[0..copy_len], field[0..copy_len]);
                out.challenge_hhduc_len = @intCast(copy_len);
            }
        }

        field_num += 1;
        if (pos < segment.len and segment[pos] == '+') pos += 1 else break;
    }
}

/// Calls `onBinary(field, raw)` for every binary value `@len@<bytes>` in a
/// segment, with `field` = the 1-based data element it sits in (after the
/// segment header). Binary values inside one data element group (separated by
/// ':') share the element's number.
fn forEachBinary(segment: []const u8, ctx: anytype, comptime onBinary: fn (@TypeOf(ctx), usize, []const u8) void) void {
    var pos: usize = 0;
    while (pos < segment.len and segment[pos] != '+') : (pos += 1) {}
    if (pos >= segment.len) return;
    pos += 1; // first data element after the header
    var field: usize = 1;

    while (pos < segment.len) {
        if (segment[pos] == '@' and !isEscaped(segment, pos)) {
            var p = pos + 1;
            var bin_len: usize = 0;
            var has_digits = false;
            while (p < segment.len and segment[p] >= '0' and segment[p] <= '9') : (p += 1) {
                has_digits = true;
                bin_len = bin_len *| 10 +| (segment[p] - '0'); // saturate: untrusted
            }
            if (has_digits and p < segment.len and segment[p] == '@') {
                const data_start = p + 1;
                const available = segment.len - data_start;
                const raw = segment[data_start .. data_start + @min(bin_len, available)];
                onBinary(ctx, field, raw);
                pos = data_start + @min(bin_len, available);
                if (pos < segment.len and !isEscaped(segment, pos)) {
                    if (segment[pos] == '+') {
                        field += 1;
                        pos += 1;
                    } else if (segment[pos] == ':') {
                        pos += 1; // next value of the same group
                    }
                }
                continue;
            }
        }
        // Non-binary value: skip to the next unescaped + (next data element)
        // or : (next value in this group).
        while (pos < segment.len) : (pos += 1) {
            if (isEscaped(segment, pos)) continue;
            if (segment[pos] == '+') {
                field += 1;
                pos += 1;
                break;
            }
            if (segment[pos] == ':') {
                pos += 1;
                break;
            }
        }
    }
}

const Mt940Collect = struct {
    out: *ParsedResponse,
    appended_any: bool = false,
    first_binary: []const u8 = "",
};

fn collectMt940(c: *Mt940Collect, field: usize, raw: []const u8) void {
    // HIKAZ: DE 1 = booked (MT940), DE 2 = not yet booked (MT942).
    if (field == 2) {
        if (looksLikeMt940(raw)) appendPendingMt940(c.out, raw);
        return;
    }
    if (field != 1) return;
    if (c.first_binary.len == 0) c.first_binary = raw;
    if (looksLikeMt940(raw)) {
        appendMt940(c.out, raw);
        c.appended_any = true;
    }
}

fn extractMt940(segment: []const u8, out: *ParsedResponse) void {
    var c = Mt940Collect{ .out = out };
    forEachBinary(segment, &c, collectMt940);
    // If nothing matched MT940 heuristics, keep old behavior and use the first booked block.
    if (!c.appended_any and c.first_binary.len > 0) appendMt940(out, c.first_binary);
}

fn appendMt940(out: *ParsedResponse, chunk: []const u8) void {
    if (chunk.len == 0) return;
    const offset: usize = out.mt940_len;
    if (offset >= out.mt940_data.len) {
        out.truncated = true;
        return;
    }
    const copy_len = @min(chunk.len, out.mt940_data.len - offset);
    if (copy_len < chunk.len) out.truncated = true;
    @memcpy(out.mt940_data[offset .. offset + copy_len], chunk[0..copy_len]);
    out.mt940_len = @intCast(offset + copy_len);
}

fn appendPendingMt940(out: *ParsedResponse, chunk: []const u8) void {
    const offset: usize = out.pending_mt940_len;
    if (chunk.len == 0) return;
    if (offset >= out.pending_mt940_data.len) {
        out.truncated = true;
        return;
    }
    const copy_len = @min(chunk.len, out.pending_mt940_data.len - offset);
    if (copy_len < chunk.len) out.truncated = true;
    @memcpy(out.pending_mt940_data[offset .. offset + copy_len], chunk[0..copy_len]);
    out.pending_mt940_len = @intCast(offset + copy_len);
}

fn appendPendingCamt(out: *ParsedResponse, chunk: []const u8) void {
    const offset: usize = out.pending_camt_len;
    if (chunk.len == 0) return;
    if (offset >= out.pending_camt_data.len) {
        out.truncated = true;
        return;
    }
    const copy_len = @min(chunk.len, out.pending_camt_data.len - offset);
    if (copy_len < chunk.len) out.truncated = true;
    @memcpy(out.pending_camt_data[offset .. offset + copy_len], chunk[0..copy_len]);
    out.pending_camt_len = @intCast(offset + copy_len);
}

fn appendCamt(out: *ParsedResponse, chunk: []const u8) void {
    if (chunk.len == 0) return;
    const offset: usize = out.camt_len;
    if (offset >= out.camt_data.len) {
        out.truncated = true;
        return;
    }
    const copy_len = @min(chunk.len, out.camt_data.len - offset);
    if (copy_len < chunk.len) out.truncated = true;
    @memcpy(out.camt_data[offset .. offset + copy_len], chunk[0..copy_len]);
    out.camt_len = @intCast(offset + copy_len);
}

fn looksLikeMt940(data: []const u8) bool {
    if (data.len == 0) return false;
    // Trim leading whitespace/newlines before checking markers.
    var start: usize = 0;
    while (start < data.len and (data[start] == '\r' or data[start] == '\n' or data[start] == ' ' or data[start] == '\t')) : (start += 1) {}
    if (start >= data.len) return false;
    const s = data[start..];

    if (std.mem.startsWith(u8, s, ":20:")) return true;
    if (std.mem.indexOf(u8, s, "\n:20:") != null) return true;
    if (std.mem.indexOf(u8, s, "\r:20:") != null) return true;
    // Some banks omit :20: in fragments, but :61: still indicates statement body.
    if (std.mem.startsWith(u8, s, ":61:")) return true;
    if (std.mem.indexOf(u8, s, "\n:61:") != null) return true;
    if (std.mem.indexOf(u8, s, "\r:61:") != null) return true;
    return false;
}

fn looksLikeCamtXml(data: []const u8) bool {
    if (data.len == 0) return false;
    if (std.mem.indexOf(u8, data, "<Document") != null) return true;
    if (std.mem.indexOf(u8, data, "<BkToCstmrStmt") != null) return true;
    if (std.mem.indexOf(u8, data, "<BkToCstmrAcctRpt") != null) return true;
    if (std.mem.indexOf(u8, data, "camt.052") != null) return true;
    if (std.mem.indexOf(u8, data, "camt.053") != null) return true;
    return false;
}

const CamtCollect = struct {
    out: *ParsedResponse,
    appended_any: bool = false,
    first_binary: []const u8 = "",
};

fn collectCamt(c: *CamtCollect, field: usize, raw: []const u8) void {
    // HICAZ: DE 1 = account, DE 2 = camt format, DE 3 = booked (one or more
    // documents), DE 4 = not yet booked (camt.052).
    if (field == 4) {
        if (looksLikeCamtXml(raw)) appendPendingCamt(c.out, raw);
        return;
    }
    if (field != 3) return;
    if (c.first_binary.len == 0) c.first_binary = raw;
    if (looksLikeCamtXml(raw)) {
        appendCamt(c.out, raw);
        c.appended_any = true;
    }
}

fn extractCamtXml(segment: []const u8, out: *ParsedResponse) void {
    var c = CamtCollect{ .out = out };
    forEachBinary(segment, &c, collectCamt);
    if (!c.appended_any and c.first_binary.len > 0) appendCamt(out, c.first_binary);
}

fn extractCamtFormatFromHicazs(session: *FintsSession, segment: []const u8) void {
    // Keep first supported CAMT format token that contains "camt.".
    var pos: usize = 0;
    while (pos < segment.len and segment[pos] != '+') : (pos += 1) {}
    if (pos >= segment.len) return;
    pos += 1;

    var field_start = pos;
    while (pos <= segment.len) : (pos += 1) {
        if (pos == segment.len or ((segment[pos] == '+' or segment[pos] == '\'') and !isEscaped(segment, pos))) {
            const field = segment[field_start..pos];
            if (field.len > 0 and std.mem.indexOf(u8, field, "camt.") != null) {
                var token_start: usize = 0;
                var fp: usize = 0;
                while (fp <= field.len) : (fp += 1) {
                    if (fp == field.len or (field[fp] == ':' and !isEscaped(field, fp))) {
                        const tok = field[token_start..fp];
                        if (tok.len > 0 and std.mem.indexOf(u8, tok, "camt.") != null) {
                            const copy_len = @min(tok.len, session.camt_format.len);
                            @memcpy(session.camt_format[0..copy_len], tok[0..copy_len]);
                            session.camt_format_len = @intCast(copy_len);
                            return;
                        }
                        token_start = fp + 1;
                    }
                }
            }
            field_start = pos + 1;
        }
    }
}

/// Write a KTI1 account DEG: IBAN:BIC:Konto:Unterkonto:280:BLZ.
/// KTI1 is ONE data element, so its parts are separated by ':' (not '+').
/// HBCI4Java-style full form; IBAN/BIC stay empty when HIUPD gave no IBAN.
fn writeKti1(session: *const FintsSession, out: []u8, short: bool) ?usize {
    var account: []const u8 = session.userIdSlice();
    var subaccount: []const u8 = "";
    var blz: []const u8 = &session.blz;
    if (session.account_ktv_len > 0) {
        if (splitAccountKtv(session.accountKtvSlice())) |parts| {
            account = parts.account;
            subaccount = parts.subaccount;
            blz = parts.blz;
        }
    }
    const iban = session.account_iban[0..session.account_iban_len];
    var bic: []const u8 = "";
    if (iban.len > 0) {
        if (banks_mod.findByBlz(&session.blz)) |bank| bic = bank.bicSlice();
    }
    // IBAN:BIC alone (python-fints form). Comdirect rejects the long form in
    // HKCAZ ("Kontonummer ist ungültig") because of its named sub-account.
    if (short and iban.len > 0 and bic.len > 0) {
        const w = std.fmt.bufPrint(out, "{s}:{s}", .{ iban, bic }) catch return null;
        return w.len;
    }
    const written = std.fmt.bufPrint(out, "{s}:{s}:{s}:{s}:280:{s}", .{ iban, bic, account, subaccount, blz }) catch return null;
    return written.len;
}

fn looksLikeIban(s: []const u8) bool {
    if (s.len < 15 or s.len > 34) return false;
    if (!std.ascii.isUpper(s[0]) or !std.ascii.isUpper(s[1])) return false;
    if (!std.ascii.isDigit(s[2]) or !std.ascii.isDigit(s[3])) return false;
    for (s[4..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

/// Which account of the login to fetch: one whose HIUPD allows statements
/// (HKKAZ/HKCAZ) beats one that doesn't, a current account (Kontoart 1-9) beats a
/// depot or card. Comdirect, 2026-11-16: with the last listed account winning, a
/// statement request went to an account that has none and came back as
/// "9900 Interner Fehler".
fn hiupdScore(segment: []const u8) u8 {
    var score: u8 = 1;
    if (std.mem.indexOf(u8, segment, "HKKAZ") != null or std.mem.indexOf(u8, segment, "HKCAZ") != null) score += 4;
    // Kontoart: the first data element after the account that is 1-2 digits.
    var it = std.mem.splitScalar(u8, segment, '+');
    _ = it.next(); // segment head
    _ = it.next(); // Kontoverbindung
    while (it.next()) |f| {
        if (f.len >= 1 and f.len <= 2 and std.ascii.isDigit(f[0]) and (f.len == 1 or std.ascii.isDigit(f[1]))) {
            const art = std.fmt.parseInt(u8, f, 10) catch break;
            if (art >= 1 and art <= 9) score += 2;
            break;
        }
    }
    return score;
}

fn extractAccountKtvFromHiupd(session: *FintsSession, segment: []const u8) void {
    const score = hiupdScore(segment);
    if (score <= session.account_score) return;
    // Find a field like "Ktonr:Unterkonto:280:BLZ" and keep it for HKKAZ requests.
    var pos: usize = 0;
    while (pos < segment.len and segment[pos] != '+') : (pos += 1) {}
    if (pos >= segment.len) return;
    pos += 1;

    var field_start = pos;
    while (pos <= segment.len) : (pos += 1) {
        if (pos == segment.len or (segment[pos] == '+' and !isEscaped(segment, pos))) {
            const field = segment[field_start..pos];
            if (std.mem.indexOf(u8, field, ":280:")) |country_pos| {
                if (country_pos > 0 and country_pos + 13 <= field.len) {
                    const blz = field[country_pos + 5 .. country_pos + 13];
                    if (std.mem.eql(u8, blz, &session.blz) and std.mem.indexOfScalar(u8, field[0..country_pos], ':') != null) {
                        const candidate = field[0 .. country_pos + 13];
                        const copy_len = @min(candidate.len, session.account_ktv.len);
                        @memcpy(session.account_ktv[0..copy_len], candidate[0..copy_len]);
                        session.account_ktv_len = @intCast(copy_len);
                        session.account_score = score;
                        // HIUPD v6+: the next data element is this account's IBAN.
                        session.account_iban_len = 0;
                        if (pos < segment.len) {
                            var e = pos + 1;
                            while (e < segment.len and segment[e] != '+' and segment[e] != '\'') : (e += 1) {}
                            const next = segment[pos + 1 .. e];
                            if (looksLikeIban(next)) {
                                @memcpy(session.account_iban[0..next.len], next);
                                session.account_iban_len = @intCast(next.len);
                            }
                        }
                        session.owner_name_len = @intCast(hiupdOwner(segment[pos..], &session.owner_name).len);
                        return;
                    }
                }
            }
            field_start = pos + 1;
        }
    }
}

/// "Name des Kontoinhabers 1": the data element after the currency
/// (…+Kundenkennung+Kontoart+EUR+Max Mustermann++Girokonto). Escapes ("?+")
/// are kept as they are; a name never has them in practice.
fn hiupdOwner(rest: []const u8, out: *[64]u8) []const u8 {
    var it = std.mem.splitScalar(u8, rest, '+');
    while (it.next()) |f| {
        if (f.len == 3 and std.ascii.isUpper(f[0]) and std.ascii.isUpper(f[1]) and std.ascii.isUpper(f[2])) {
            const name = it.next() orelse return out[0..0];
            const end = std.mem.indexOfScalar(u8, name, '\'') orelse name.len;
            const n = @min(end, out.len);
            @memcpy(out[0..n], name[0..n]);
            return out[0..n];
        }
    }
    return out[0..0];
}

const AccountKtvParts = struct {
    account: []const u8,
    subaccount: []const u8,
    blz: []const u8,
};

fn splitAccountKtv(ktv: []const u8) ?AccountKtvParts {
    // Expected format: account:subaccount:280:BLZ
    var first_colon: ?usize = null;
    var second_colon: ?usize = null;
    var third_colon: ?usize = null;

    for (ktv, 0..) |ch, i| {
        if (ch != ':') continue;
        if (first_colon == null) {
            first_colon = i;
        } else if (second_colon == null) {
            second_colon = i;
        } else {
            third_colon = i;
            break;
        }
    }

    if (first_colon == null or second_colon == null or third_colon == null) return null;
    const c1 = first_colon.?;
    const c2 = second_colon.?;
    const c3 = third_colon.?;
    if (c2 <= c1 or c3 <= c2 + 1) return null;
    if (!std.mem.eql(u8, ktv[c2 + 1 .. c3], "280")) return null;

    const account = ktv[0..c1];
    const subaccount = ktv[c1 + 1 .. c2];
    const blz = ktv[c3 + 1 ..];
    if (blz.len == 0) return null;

    return .{
        .account = account,
        .subaccount = subaccount,
        .blz = blz,
    };
}

fn extractEnvelopeContent(segment: []const u8) ?[]const u8 {
    // Find @len@ marker in HNVSD segment and return exactly len bytes
    if (std.mem.indexOf(u8, segment, "@")) |at_pos| {
        var p = at_pos + 1;
        var len: usize = 0;
        var has_digits = false;
        while (p < segment.len and segment[p] >= '0' and segment[p] <= '9') : (p += 1) {
            len = len *| 10 +| (segment[p] - '0'); // saturate: untrusted
            has_digits = true;
        }
        if (!has_digits or p >= segment.len or segment[p] != '@') return null;
        const data_start = p + 1; // after closing @
        if (data_start <= segment.len and len <= segment.len - data_start) {
            return segment[data_start .. data_start + len];
        }
        // Fallback: return everything after @len@
        if (data_start < segment.len) {
            return segment[data_start..];
        }
    }
    return null;
}

// ============================================================
// Internal: Helpers
// ============================================================

/// Escape FinTS special characters: ? before +, :, ', ?
/// FinTS syntax characters are escaped with '?': + : ' ? and @ (which starts a
/// binary field "@len@"; unescaped, a name with '@' makes the bank answer
/// 9130 "kein Binaerfeld gefunden").
/// Text goes to the bank as ISO-8859-1 (as python-fints sends it): UTF-8 for
/// U+0080..U+00FF (umlauts, ß) becomes its one Latin-1 byte, so a TAN medium
/// named "Mein Gerät" by the bank is sent back the way the bank wrote it.
/// Other bytes pass unchanged.
fn escapeFintsValue(buf: []u8, value: []const u8) ?usize {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        var c = value[i];
        if ((c == 0xC2 or c == 0xC3) and i + 1 < value.len and value[i + 1] & 0xC0 == 0x80) {
            c = ((c & 0x03) << 6) | (value[i + 1] & 0x3F);
            i += 1;
        }
        if (c == '?' or c == '+' or c == ':' or c == '\'' or c == '@') {
            if (pos + 2 > buf.len) return null;
            buf[pos] = '?';
            pos += 1;
        } else {
            if (pos + 1 > buf.len) return null;
        }
        buf[pos] = c;
        pos += 1;
    }
    return pos;
}

fn writeUint(buf: []u8, val: usize) ?usize {
    var tmp: [20]u8 = undefined;
    var n = val;
    var len: usize = 0;

    if (n == 0) {
        if (buf.len == 0) return null;
        buf[0] = '0';
        return 1;
    }

    while (n > 0) : (len += 1) {
        tmp[len] = @intCast('0' + (n % 10));
        n /= 10;
    }

    if (len > buf.len) return null;

    // Reverse
    for (0..len) |i| {
        buf[i] = tmp[len - 1 - i];
    }
    return len;
}

fn formatFixedWidth(buf: *[12]u8, val: usize) void {
    var n = val;
    var i: usize = 12;
    while (i > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
    }
}

fn countSegments(data: []const u8) u16 {
    var count: u16 = 0;
    for (data) |c| {
        if (c == '\'') count += 1;
    }
    return count;
}

/// Encode data as Base64.
pub fn base64Encode(buf: []u8, data: []const u8) ?usize {
    const encoder = std.base64.standard.Encoder;
    const needed = encoder.calcSize(data.len);
    if (needed > buf.len) return null;
    const encoded = encoder.encode(buf, data);
    return encoded.len;
}

/// Decode Base64 data.
pub fn base64Decode(buf: []u8, data: []const u8) ?usize {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(data) catch return null;
    if (size > buf.len) return null;
    decoder.decode(buf, data) catch return null;
    return size;
}

// ============================================================
// Tests
// ============================================================

// --- Helpers for a whole sign-in and fetch (used by wimg's root.zig) ---

pub fn classifyHhduc(payload: []const u8) []const u8 {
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

pub fn pngHasIend(data: []const u8) bool {
    if (data.len < 12) return false;
    // IEND chunk marker appears as 49 45 4E 44
    return std.mem.indexOf(u8, data, "IEND") != null;
}

pub fn extractMatrixImagePayload(raw: []const u8) ?[]const u8 {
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

pub fn normalizePhotoTanPayload(raw: []const u8, decoded_buf: []u8) []const u8 {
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

pub fn isNoChallenge(challenge: []const u8) bool {
    if (challenge.len == 0) return true;
    var start: usize = 0;
    while (start < challenge.len and (challenge[start] == ' ' or challenge[start] == '\t' or challenge[start] == '\r' or challenge[start] == '\n')) : (start += 1) {}
    if (start >= challenge.len) return true;
    return std.ascii.startsWithIgnoreCase(challenge[start..], "nochallenge");
}

/// Update selected TAN security function from sync response (python-fints style).
/// Prefers the 3920 parameters; falls back to scanning the 3920 text.
pub fn selectTanSecFuncFromSync(sync_resp: *const ParsedResponse, session: *FintsSession) void {
    defer applySelectedTanMethod(session);
    // ING lists two-step methods in 3920 but only accepts one-step (999, read
    // only); a two-step login gets 9800/9010. python-fints special-cases it too.
    if (std.mem.eql(u8, &session.blz, ing_blz)) {
        @memcpy(session.tan_sec_func[0..3], "999");
        session.tan_sec_func_len = 3;
        return;
    }
    if (selectTanMethodFromCodes(sync_resp, session)) |sf| {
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
            if (containsIgnoreCase(txt, "phototan") or containsIgnoreCase(txt, "photo tan")) {
                @memcpy(selected_buf[0..3], "902");
                has_selected = true;
            } else if (containsIgnoreCase(txt, "mobiletan") or containsIgnoreCase(txt, "sms")) {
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

pub fn extractTouchdownToken(resp: *const ParsedResponse, out_buf: []u8) []const u8 {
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

pub fn normalizeTouchdownToken(raw: []const u8, out_buf: []u8) []const u8 {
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

/// Which statement format a fetch asks for. CAMT first wherever the bank offers
/// it (the German banks' rulebook ends MT940; Commerzbank moved in 2026), sent with
/// the short IBAN:BIC account and twins skipped, because MT940 history may be there
/// already. `{"format":"mt940"}` asks for MT940 (an app's fallback when CAMT fails
/// at a bank). A bank with only CAMT (Atruvia) keeps its plain HKCAZ request;
/// unknown BPD stays MT940.
pub const FetchFormat = struct { camt: bool, short: bool };

pub fn chooseFetchFormat(supports_mt940: bool, supports_camt: bool, format: []const u8) FetchFormat {
    if (supports_camt and !supports_mt940) return .{ .camt = true, .short = false };
    if (supports_camt and !std.mem.eql(u8, format, "mt940")) return .{ .camt = true, .short = true };
    return .{ .camt = false, .short = false };
}

/// The bank refused the login itself (wrong or blocked PIN, blocked access), as
/// opposed to any other error at sign-in (dialog aborted, maintenance, message
/// error). Only this may make the app forget the stored PIN.
pub fn isLoginRejected(resp: *const ParsedResponse) bool {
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

test "FintsSession.init sets fields correctly" {
    const s = FintsSession.init("20041133", "https://fints.comdirect.de/fints", "testuser", "12345");
    try std.testing.expectEqualStrings("20041133", &s.blz);
    try std.testing.expectEqualStrings("https://fints.comdirect.de/fints", s.urlSlice());
    try std.testing.expectEqualStrings("testuser", s.userIdSlice());
    try std.testing.expectEqualStrings("12345", s.pinSlice());
    try std.testing.expectEqualStrings("0", s.systemIdSlice());
    try std.testing.expectEqualStrings("0", s.dialogIdSlice());
    try std.testing.expectEqual(@as(u16, 1), s.msg_num);
}

test "FintsSession.clearPin zeros the PIN" {
    var s = FintsSession.init("20041133", "https://x.de/f", "user", "secretPIN");
    try std.testing.expectEqualStrings("secretPIN", s.pinSlice());
    s.clearPin();
    try std.testing.expectEqual(@as(u8, 0), s.pin_len);
    // Verify memory is zeroed
    for (s.pin[0..9]) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
}

test "escapeFintsValue escapes special characters" {
    var buf: [64]u8 = undefined;
    const len = escapeFintsValue(&buf, "Hello+World:Test?End'Done") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Hello?+World?:Test??End?'Done", buf[0..len]);
}

test "escapeFintsValue no escaping needed" {
    var buf: [64]u8 = undefined;
    const len = escapeFintsValue(&buf, "plain text 123") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("plain text 123", buf[0..len]);
}

test "base64 roundtrip" {
    var enc_buf: [128]u8 = undefined;
    var dec_buf: [128]u8 = undefined;
    const original = "HNHBK:1:3+000000000095+300+0+1'";
    const enc_len = base64Encode(&enc_buf, original) orelse return error.TestUnexpectedResult;
    const dec_len = base64Decode(&dec_buf, enc_buf[0..enc_len]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(original, dec_buf[0..dec_len]);
}

test "writeSegment basic" {
    var buf: [256]u8 = undefined;
    const len = writeHkidn(&buf, 0, 3, "20041133", "testuser", "0", "1") orelse return error.TestUnexpectedResult;
    const seg = buf[0..len];
    try std.testing.expect(std.mem.startsWith(u8, seg, "HKIDN:3:2+"));
    try std.testing.expect(seg[seg.len - 1] == '\'');
    try std.testing.expect(std.mem.indexOf(u8, seg, "20041133") != null);
    try std.testing.expect(std.mem.indexOf(u8, seg, "testuser") != null);
}

test "buildAnonInit produces valid envelope with 9999999999 customer_id" {
    var s = FintsSession.init("20041133", "https://x.de/f", "user", "pin");
    s.product_id_len = 25;
    @memcpy(s.product_id[0..25], "F7C4049477F6136957A46EC28");

    var buf: [4096]u8 = undefined;
    const len = buildAnonInit(&s, &buf) orelse return error.TestUnexpectedResult;
    const msg = buf[0..len];

    // Must start with HNHBK and end with HNHBS
    try std.testing.expect(std.mem.startsWith(u8, msg, "HNHBK:1:3+"));
    // Must contain HKIDN and HKVVB
    try std.testing.expect(std.mem.indexOf(u8, msg, "HKIDN") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "HKVVB") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "HNHBS") != null);
    // Must use 9999999999 as anonymous customer_id (FinTS spec)
    try std.testing.expect(std.mem.indexOf(u8, msg, "9999999999") != null);
    // Must NOT contain HNVSK (bare envelope for standard banks)
    try std.testing.expect(std.mem.indexOf(u8, msg, "HNVSK") == null);
}

test "FintsSession detects bank_family from URL" {
    const s1 = FintsSession.init("10070000", "https://fints.deutsche-bank.de/", "u", "p");
    try std.testing.expectEqual(banks_mod.BankFamily.deutsche_bank, s1.bank_family);

    const s2 = FintsSession.init("10010010", "https://hbci.postbank.de/banking/hbci.do", "u", "p");
    try std.testing.expectEqual(banks_mod.BankFamily.postbank, s2.bank_family);

    const s3 = FintsSession.init("20041133", "https://fints.comdirect.de/fints", "u", "p");
    try std.testing.expectEqual(banks_mod.BankFamily.standard, s3.bank_family);
}

test "writeEnvelope size field is correct" {
    var s = FintsSession.init("12345678", "https://x.de/f", "u", "p");
    var buf: [4096]u8 = undefined;
    const inner = "HKIDN:3:2+12345678+0+0+1'";
    const len = writeEnvelope(&s, &buf, inner) orelse return error.TestUnexpectedResult;

    // Extract size from header (after "HNHBK:1:3+", 12 digits)
    const size_start = 10;
    const size_str = buf[size_start .. size_start + 12];
    const declared_size = std.fmt.parseInt(usize, size_str, 10) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(len, declared_size);
}

test "formatFixedWidth pads to 12 digits" {
    var buf: [12]u8 = undefined;
    formatFixedWidth(&buf, 95);
    try std.testing.expectEqualStrings("000000000095", &buf);
}

test "parseResponse extracts response codes" {
    var s = FintsSession.init("12345678", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HIRMG:2:2+0010:Nachricht entgegengenommen+0100:Dialog initialisiert'";
    parseResponse(&s, data, &resp);

    try std.testing.expectEqual(@as(u8, 2), resp.code_count);
    try std.testing.expectEqualStrings("0010", resp.codes[0].codeSlice());
    try std.testing.expect(resp.codes[0].isSuccess());
}

test "parseResponse extracts HIRMS reference and parameter" {
    var s = FintsSession.init("12345678", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HIRMS:3:2:4+3040:4:Weitere Daten folgen:TD_TOKEN_123'";
    parseResponse(&s, data, &resp);

    try std.testing.expectEqual(@as(u8, 1), resp.code_count);
    try std.testing.expectEqualStrings("3040", resp.codes[0].codeSlice());
    try std.testing.expectEqualStrings("Weitere Daten folgen", resp.codes[0].textSlice());
    try std.testing.expectEqualStrings("TD_TOKEN_123", resp.codes[0].parameterSlice());
}

test "parseResponse detects error codes" {
    var s = FintsSession.init("12345678", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HIRMG:2:2+9800:Nicht erlaubt'";
    parseResponse(&s, data, &resp);

    try std.testing.expectEqual(@as(u8, 1), resp.code_count);
    try std.testing.expect(resp.codes[0].isError());
}

test "parseResponse extracts dialog_id from HNHBK with HNVSK binary data" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();

    // Build data with HNHBK + HNVSK (with @8@ null bytes) + HNHBS
    var data: [512]u8 = undefined;
    var pos: usize = 0;
    const hnhbk = "HNHBK:1:3+000000000200+300+TestDid123+1'";
    @memcpy(data[pos .. pos + hnhbk.len], hnhbk);
    pos += hnhbk.len;
    const vsk_pre = "HNVSK:998:3+PIN:1+998+1+2::0+1+2:2:13:@8@";
    @memcpy(data[pos .. pos + vsk_pre.len], vsk_pre);
    pos += vsk_pre.len;
    @memset(data[pos .. pos + 8], 0);
    pos += 8;
    const vsk_post = ":5:1+280:20041177:u:V:0:0+0'";
    @memcpy(data[pos .. pos + vsk_post.len], vsk_post);
    pos += vsk_post.len;
    const hnhbs = "HNHBS:3:1+1'";
    @memcpy(data[pos .. pos + hnhbs.len], hnhbs);
    pos += hnhbs.len;

    parseResponse(&s, data[0..pos], &resp);
    try std.testing.expectEqualStrings("TestDid123", s.dialogIdSlice());
}

test "parseResponse extracts system ID from HISYN" {
    var s = FintsSession.init("12345678", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HISYN:5:4+mySystemId123'";
    parseResponse(&s, data, &resp);

    try std.testing.expectEqualStrings("mySystemId123", s.systemIdSlice());
}

test "buildAuthInit uses MS role code in HNSHK and HNVSK" {
    var s = FintsSession.init("20041177", "https://x.de/f", "46236380", "191819");
    s.product_id_len = 25;
    @memcpy(s.product_id[0..25], "F7C4049477F6136957A46EC28");
    @memcpy(s.tan_sec_func[0..3], "902");
    s.tan_sec_func_len = 3;
    s.system_id_len = 28;
    @memcpy(s.system_id[0..28], "DEc3N2PD/ZwBAACkKjPRyAWCCgQA");

    var buf: [8192]u8 = undefined;
    const len = buildAuthInit(&s, &buf) orelse return error.TestUnexpectedResult;
    const msg = buf[0..len];

    try std.testing.expect(std.mem.indexOf(u8, msg, "HNVSK:998:3+PIN:2+998+1+1::DEc3N2PD/ZwBAACkKjPRyAWCCgQA") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "HNSHK:2:4+PIN:1+902+") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "+1+1+1::DEc3N2PD/ZwBAACkKjPRyAWCCgQA+1+1:") != null);
}

test "parseResponse extracts TAN challenge" {
    var s = FintsSession.init("12345678", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HITAN:5:7+4++REF123+Bitte TAN eingeben+moredata'";
    parseResponse(&s, data, &resp);

    try std.testing.expect(resp.has_tan_request);
    try std.testing.expect(s.has_pending_tan);
    try std.testing.expectEqualStrings("REF123", s.challenge_ref[0..s.challenge_ref_len]);
}

// Real HITANS segments from anonymous BPD probes (Nov 2026). Public bank parameters.
const test_hitans_sparkasse =
    "HITANS:139:6:3+1+1+1+J:N:0:910:2:HHD1.3.0:::chipTAN manuell:6:1:TAN-Nummer:3:J:2:N:0:0:N:N:00:0:N:1:" ++
    "911:2:HHD1.3.2OPT:HHDOPT1:1.3.2:chipTAN optisch:6:1:TAN-Nummer:3:J:2:N:0:0:N:N:00:0:N:1:912:2:HHD1.3" ++
    ".2USB:HHDUSB1:1.3.2:chipTAN-USB:6:1:TAN-Nummer:3:J:2:N:0:0:N:N:00:0:N:1:913:2:Q1S:Secoder_UC:1.2.0:c" ++
    "hipTAN-QR:6:1:TAN-Nummer:3:J:2:N:0:0:N:N:00:0:N:1'" ++
    "HITANS:140:7:3+1+1+1+N:N:0:923:2:pushTAN-cas:Decoupled::pushTAN 2.0:::Aufforderung:2048:J:2:N:0:0:N:" ++
    "N:00:2:N:5:180:1:1:J:J'";
const test_hitans_comdirect =
    "HITANS:36:6:3+1+1+1+N:N:0:901:2:TechnicalId901:::mobileTAN-Verfahren:6:1:Freigabe durch mobileTAN:1:" ++
    "N:4:N:0:0:N:N:00:0:N::902:2:MS1.0.0:::photoTAN-Verfahren:7:1:Freigabe durch photoTAN:1:N:4:N:0:0:N:N" ++
    ":00:0:N:'";
const test_hitans_subsembly =
    "HITANS:62:6:3+1+1+0+N:N:0:930:2:smsTAN:mobileTAN::Mobile TAN per SMS:6:1:Challenge:128:N:1:N:0:0:J:N" ++
    ":00:2:N::931:2:pushTAN:::Push-TAN per App:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N::932:2:MS1.0.0:::Ph" ++
    "oto-TAN:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N::910:2:HHD1.3.2:HHD:1.3.2:Chip-TAN manuell HHD 1.3.2:" ++
    "6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N::911:2:HHD1.3.2OPT:HHDOPT1:1.3.2:Chip-TAN optisch HHD 1.3.2:6" ++
    ":1:Challenge:128:N:1:N:0:0:J:N:00:1:N::921:2:HHD1.4OPT:HHDOPT1:1.4:Chip-TAN optisch HHD 1.4:6:1:Chal" ++
    "lenge:128:N:1:N:0:0:J:N:00:1:N::913:2:HHD1.3.2QR:HHDUC:1.3.2:Chip-TAN QR:6:1:Challenge:128:N:1:N:0:0" ++
    ":J:N:00:1:N::912:2:HHD1.3.2USB:HHDUC:1.3.2:Chip-TAN USB:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N'" ++
    "HITANS:63:7:3+1+1+0+N:N:0:940:2:Decoupled:Decoupled::Decoupled:::Challenge:128:N:1:N:0:0:J:N:00:1:N:" ++
    ":999:1:1:J:J:930:2:smsTAN:mobileTAN::Mobile TAN per SMS:6:1:Challenge:128:N:1:N:0:0:J:N:00:2:N::::::" ++
    ":931:2:pushTAN:::Push-TAN per App:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N:::::::932:2:MS1.0.0:::Photo" ++
    "-TAN:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N:::::::910:2:HHD1.3.2:HHD:1.3.2:Chip-TAN manuell HHD 1.3." ++
    "2:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N:::::::911:2:HHD1.3.2OPT:HHDOPT1:1.3.2:Chip-TAN optisch HHD " ++
    "1.3.2:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N:::::::921:2:HHD1.4OPT:HHDOPT1:1.4:Chip-TAN optisch HHD " ++
    "1.4:6:1:Challenge:128:N:1:N:0:0:J:N:00:1:N:::::::913:2:HHD1.3.2QR:HHDUC:1.3.2:Chip-TAN QR:6:1:Challe" ++
    "nge:128:N:1:N:0:0:J:N:00:1:N:::::::912:2:HHD1.3.2USB:HHDUC:1.3.2:Chip-TAN USB:6:1:Challenge:128:N:1:" ++
    "N:0:0:J:N:00:1:N::::::'";

fn testSessionWithBpd(sec_func: []const u8, bpd: []const u8) FintsSession {
    var s = FintsSession.init("10050000", "https://x.de/f", "u", "p");
    @memcpy(s.tan_sec_func[0..3], sec_func);
    s.tan_sec_func_len = 3;
    var resp = ParsedResponse.init();
    parseResponse(&s, bpd, &resp);
    return s;
}

test "HITANS: Sparkasse pushTAN 2.0 is decoupled, uses HKTAN v7, no medium picker" {
    const s = testSessionWithBpd("923", test_hitans_sparkasse);
    try std.testing.expectEqual(@as(u8, 5), s.tan_method_count);
    try std.testing.expectEqual(@as(u8, 7), s.hitan_version);
    try std.testing.expectEqual(@as(u8, 2), s.tan_description_required);
    try std.testing.expectEqual(@as(u8, 5), s.tan_supported_media_number);
    try std.testing.expect(!s.tan_medium_required); // decoupled: no picker
    try std.testing.expectEqual(@as(u8, 180), s.decoupled_max_poll_number);
    try std.testing.expectEqual(@as(u8, 1), s.wait_before_first_poll);
    try std.testing.expectEqual(@as(u8, 1), s.wait_before_next_poll);
    try std.testing.expect(s.automated_polling_allowed);
    try std.testing.expect(findTanMethod(&s, "923").?.decoupled);
}

test "HITANS: Sparkasse chipTAN is defined in v6, so HKTAN goes out as v6" {
    const s = testSessionWithBpd("911", test_hitans_sparkasse);
    try std.testing.expectEqual(@as(u8, 6), s.hitan_version);
    try std.testing.expect(!s.tan_medium_required);
    try std.testing.expect(!findTanMethod(&s, "911").?.decoupled);

    var buf: [4096]u8 = undefined;
    const n = buildAuthInit(&s, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HKTAN:5:6+4+HKIDN") != null);
}

test "HITANS: Comdirect photoTAN stays HKTAN v6 without a TAN medium" {
    const s = testSessionWithBpd("902", test_hitans_comdirect);
    try std.testing.expectEqual(@as(u8, 2), s.tan_method_count);
    try std.testing.expectEqual(@as(u8, 6), s.hitan_version);
    try std.testing.expect(!s.tan_medium_required);
    try std.testing.expectEqual(@as(u8, 10), s.decoupled_max_poll_number); // defaults untouched
}

test "HITANS: method listed in v6 and v7 uses the higher version; poll count clamps" {
    const s = testSessionWithBpd("940", test_hitans_subsembly);
    try std.testing.expectEqual(@as(u8, 7), s.hitan_version);
    try std.testing.expect(findTanMethod(&s, "940").?.decoupled);
    try std.testing.expectEqual(@as(u8, 255), s.decoupled_max_poll_number); // bank says 999
    const sms = findTanMethod(&s, "930").?;
    try std.testing.expectEqual(@as(u8, 7), sms.hitans_version);
    try std.testing.expectEqual(@as(u8, 2), sms.description_required);
    try std.testing.expect(!sms.decoupled);
}

test "HITANS: typed-TAN method with several media requires the medium picker" {
    const s = testSessionWithBpd("920", "HITANS:1:6:3+1+1+1+J:N:0:920:2:smsTAN:mobileTAN::smsTAN:6:1:TAN:3:J:2:N:0:0:N:N:00:2:N:2'");
    try std.testing.expectEqual(@as(u8, 2), s.tan_supported_media_number);
    try std.testing.expect(s.tan_medium_required);
}

test "HITANS: unknown method falls back to the highest advertised version" {
    const s = testSessionWithBpd("555", test_hitans_sparkasse);
    try std.testing.expectEqual(@as(u8, 7), s.hitan_version);
}

test "parseResponse keeps every 3920 parameter" {
    var s = FintsSession.init("10050000", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    parseResponse(&s, "HIRMS:4:2:4+3920::Zugelassene Zwei-Schritt-Verfahren.:910:911:923'", &resp);
    try std.testing.expectEqualStrings("910:911:923", resp.codes[0].parameterSlice());
}

test "parseResponse treats 3955 as a decoupled (app approval) challenge" {
    var s = FintsSession.init("10050000", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    parseResponse(&s, "HIRMS:4:2:5+3955::Bitte Auftrag in Ihrer App freigeben.'HITAN:5:7:5+4++REF123+Bitte freigeben'", &resp);
    try std.testing.expect(s.has_pending_tan);
    try std.testing.expect(s.decoupled);
    try std.testing.expectEqualStrings("REF123", s.challenge_ref[0..s.challenge_ref_len]);

    // Status reply without a reference: still pending, original reference kept.
    var poll = ParsedResponse.init();
    parseResponse(&s, "HIRMS:4:2:3+3956::Starke Kundenauthentifizierung noch ausstehend.'HITAN:5:7:3+S'", &poll);
    try std.testing.expect(poll.hasCode("3956"));
    try std.testing.expect(s.decoupled);
    try std.testing.expectEqualStrings("REF123", s.challenge_ref[0..s.challenge_ref_len]);
}

fn testResp3920(params: []const u8) ParsedResponse {
    var resp = ParsedResponse.init();
    resp.code_count = 1;
    @memcpy(resp.codes[0].code[0..4], "3920");
    @memcpy(resp.codes[0].parameter[0..params.len], params);
    resp.codes[0].parameter_len = @intCast(params.len);
    return resp;
}

test "selectTanMethodFromCodes prefers app approval over a typed TAN" {
    const s = testSessionWithBpd("999", test_hitans_sparkasse);
    const resp = testResp3920("910:911:923");
    try std.testing.expectEqualStrings("923", &selectTanMethodFromCodes(&resp, &s).?);
}

test "selectTanMethodFromCodes takes the first allowed method otherwise" {
    const s = testSessionWithBpd("999", test_hitans_sparkasse);
    const resp = testResp3920("911:912");
    try std.testing.expectEqualStrings("911", &selectTanMethodFromCodes(&resp, &s).?);
}

test "selectTanMethodFromCodes skips one-step and methods the bank did not define" {
    const s = testSessionWithBpd("999", test_hitans_sparkasse);
    const resp = testResp3920("999:555:913");
    try std.testing.expectEqualStrings("913", &selectTanMethodFromCodes(&resp, &s).?);
}

test "selectTanMethodFromCodes works without HITANS and returns null without parameters" {
    const s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    const resp = testResp3920("902");
    try std.testing.expectEqualStrings("902", &selectTanMethodFromCodes(&resp, &s).?);
    const empty = testResp3920("");
    try std.testing.expect(selectTanMethodFromCodes(&empty, &s) == null);
}

// KTI1 reference output from python-fints: HKKAZ:3:7+IBAN:BIC+N+from+to and
// HKCAZ:3:1+IBAN:BIC+<camt urn>+N+from+to. We send the full HBCI4Java-style
// DEG (IBAN:BIC:Konto:Unterkonto:280:BLZ); what matters is that it is ONE
// data element, so all_accounts/date fields stay in their positions.
fn testSessionWithHiupd() FintsSession {
    var s = FintsSession.init("10050000", "https://x.de/f", "u", "p");
    @memcpy(s.tan_sec_func[0..3], "923");
    var resp = ParsedResponse.init();
    parseResponse(&s, "HIUPD:151:6:4+1234567890::280:10050000+DE12100500001234567890+testuser+1+EUR+Max Mustermann++Girokonto'", &resp);
    return s;
}

test "HIUPD: the account that allows statements wins, whatever the order" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    // Girokonto first, then a depot (no HKKAZ, Kontoart 30) and a card: Girokonto stays.
    parseResponse(&s, "HIUPD:5:6:4+1111111111::280:20041177+DE11200411771111111111+u+1+EUR+Max Muster++Girokonto++HKKAZ:1+HKSAL:1'HIUPD:6:6:4+2222222222::280:20041177+DE22200411772222222222+u+30+EUR+Max Muster++Depot++HKWPD:1'HIUPD:7:6:4+3333333333::280:20041177+DE33200411773333333333+u+50+EUR+Max Muster++Visa'", &resp);
    try std.testing.expectEqualStrings("1111111111::280:20041177", s.accountKtvSlice());
    try std.testing.expectEqualStrings("DE11200411771111111111", s.account_iban[0..s.account_iban_len]);
    // Depot listed first: the Girokonto after it still wins.
    var t = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    parseResponse(&t, "HIUPD:5:6:4+2222222222::280:20041177+DE22200411772222222222+u+30+EUR+Max Muster++Depot++HKWPD:1'HIUPD:6:6:4+1111111111::280:20041177+DE11200411771111111111+u+1+EUR+Max Muster++Girokonto++HKKAZ:1'", &resp);
    try std.testing.expectEqualStrings("1111111111::280:20041177", t.accountKtvSlice());
}

test "HIUPD: account IBAN is kept next to the account reference" {
    const s = testSessionWithHiupd();
    try std.testing.expectEqualStrings("1234567890::280:10050000", s.accountKtvSlice());
    try std.testing.expectEqualStrings("DE12100500001234567890", s.account_iban[0..s.account_iban_len]);
}

test "HKKAZ v7 writes the account as one KTI1 data element" {
    var s = testSessionWithHiupd();
    s.hikaz_version = 7;
    var buf: [4096]u8 = undefined;
    const n = buildFetchStatements(&s, "20260301", "20260331", "", &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HKKAZ:3:7+DE12100500001234567890:BELADEBEXXX:1234567890::280:10050000+N+20260301+20260331+") != null);
}

test "HKKAZ v7 without an IBAN falls back to the national account in KTI1" {
    var s = FintsSession.init("10050000", "https://x.de/f", "u", "p");
    const ktv = "1234567890::280:10050000";
    @memcpy(s.account_ktv[0..ktv.len], ktv);
    s.account_ktv_len = ktv.len;
    s.hikaz_version = 7;
    var buf: [4096]u8 = undefined;
    const n = buildFetchStatements(&s, "20260301", "20260331", "", &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HKKAZ:3:7+::1234567890::280:10050000+N+20260301+") != null);
}

test "HKCAZ writes the account as one KTI1 data element before the camt format" {
    var s = testSessionWithHiupd();
    var resp = ParsedResponse.init();
    parseResponse(&s, "HICAZS:52:1:3+1+1+1+740:N:N:urn?:iso?:std?:iso?:20022?:tech?:xsd?:camt.052.001.08'", &resp);
    var buf: [4096]u8 = undefined;
    const n = buildFetchStatementsCamt(&s, "20260301", "20260331", "", &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HKCAZ:3:1+DE12100500001234567890:BELADEBEXXX:1234567890::280:10050000+urn?:iso?:std?:iso?:20022?:tech?:xsd?:camt.052.001.08+N+20260301+20260331+") != null);
}

test "BPD without HIKAZS marks the bank as CAMT-only" {
    var s = FintsSession.init("13091054", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    parseResponse(&s, "HICAZS:52:1:3+1+1+1+740:N:N:urn?:iso?:std?:iso?:20022?:tech?:xsd?:camt.052.001.08'", &resp);
    try std.testing.expect(s.supports_camt);
    try std.testing.expect(!s.supports_mt940);

    var resp2 = ParsedResponse.init();
    parseResponse(&s, "HIKAZS:104:5:3+1+1+360:J:N'", &resp2);
    try std.testing.expect(s.supports_mt940);
}

test "TAN media dialog init names HKTAB in its HKTAN (no SCA), HKTAB version follows HITABS" {
    var s = testSessionWithBpd("920", "HITANS:1:6:3+1+1+1+J:N:0:920:2:smsTAN:mobileTAN::smsTAN:6:1:TAN:3:J:2:N:0:0:N:N:00:2:N:2'");
    var buf: [4096]u8 = undefined;
    const n = buildTanMediaDialogInit(&s, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HKIDN:3:2+") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HKTAN:5:6+4+HKTAB+") != null);

    const n4 = buildFetchTanMedia(&s, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n4], "HKTAB:3:4+0+A'") != null);

    var resp = ParsedResponse.init();
    parseResponse(&s, "HITABS:128:2:3+1+1+0'HITABS:129:5:3+1+1+0'", &resp);
    const n5 = buildFetchTanMedia(&s, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n5], "HKTAB:3:5+0+A'") != null);
}

test "SegmentIterator splits correctly" {
    const data = "SEG1:1:1+data1'SEG2:2:1+data2'SEG3:3:1+data3'";
    var iter = SegmentIterator{ .data = data, .pos = 0 };

    const s1 = iter.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, s1, "SEG1"));

    const s2 = iter.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, s2, "SEG2"));

    const s3 = iter.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, s3, "SEG3"));

    try std.testing.expect(iter.next() == null);
}

test "parseResponse concatenates split HIKAZ mt940 payload" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HIKAZ:1:5+@5@abcde'HIKAZ:2:5+@5@12345'";
    parseResponse(&s, data, &resp);

    try std.testing.expectEqual(@as(u32, 10), resp.mt940_len);
    try std.testing.expectEqualStrings("abcde12345", resp.mt940_data[0..resp.mt940_len]);
}

test "HIKAZ: booked (DE 1) and not yet booked (DE 2) are kept apart" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HIKAZ:1:5+@11@:20:BOOKED\n+@12@:20:PENDING\n'";
    parseResponse(&s, data, &resp);
    try std.testing.expectEqualStrings(":20:BOOKED\n", resp.mt940_data[0..resp.mt940_len]);
    try std.testing.expectEqualStrings(":20:PENDING\n", resp.pending_mt940_data[0..resp.pending_mt940_len]);
}

test "HIKAZ: only pending (empty DE 1) imports nothing as booked" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HIKAZ:1:5++@12@:20:PENDING\n'";
    parseResponse(&s, data, &resp);
    try std.testing.expectEqual(@as(u32, 0), resp.mt940_len);
    try std.testing.expectEqualStrings(":20:PENDING\n", resp.pending_mt940_data[0..resp.pending_mt940_len]);
}

test "HIKAZ: DE 1 without MT940 markers still counts as booked (old fallback)" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HIKAZ:1:5+@6@ABCDEF'";
    parseResponse(&s, data, &resp);
    try std.testing.expectEqualStrings("ABCDEF", resp.mt940_data[0..resp.mt940_len]);
    try std.testing.expectEqual(@as(u32, 0), resp.pending_mt940_len);
}

test "HICAZ: booked documents (DE 3, a group) and not yet booked (DE 4) are kept apart" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HICAZ:1:1:3+DE12::::280:1+urn?:iso?:std?:iso?:20022?:tech?:xsd?:camt.052.001.08+@11@<Document>A:@11@<Document>B+@11@<Document>P'";
    parseResponse(&s, data, &resp);
    try std.testing.expectEqualStrings("<Document>A<Document>B", resp.camt_data[0..resp.camt_len]);
    try std.testing.expectEqualStrings("<Document>P", resp.pending_camt_data[0..resp.pending_camt_len]);
}

test "parseResponse extracts HICAZS camt format token" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const data = "HICAZS:2:1+urn?:iso?:std?:iso?:20022?:tech?:xsd?:camt.053.001.02'";
    parseResponse(&s, data, &resp);

    try std.testing.expect(s.supports_camt);
    try std.testing.expect(std.mem.indexOf(u8, s.camtFormatSlice(), "camt.053.001.02") != null);
    try std.testing.expectEqual(@as(u32, 0), resp.camt_len);
}

test "parseResponse extracts HICAZ xml payload" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    const xml = "<Document><BkToCstmrStmt><Stmt/></BkToCstmrStmt></Document>";

    var msg_buf: [512]u8 = undefined;
    const prefix = "HICAZ:1:1+foo+bar+@";
    @memcpy(msg_buf[0..prefix.len], prefix);
    var pos: usize = prefix.len;
    const len_written = writeUint(msg_buf[pos..], xml.len) orelse return error.TestUnexpectedResult;
    pos += len_written;
    msg_buf[pos] = '@';
    pos += 1;
    @memcpy(msg_buf[pos .. pos + xml.len], xml);
    pos += xml.len;
    msg_buf[pos] = '\'';
    pos += 1;

    parseResponse(&s, msg_buf[0..pos], &resp);
    try std.testing.expectEqual(@as(u32, @intCast(xml.len)), resp.camt_len);
    try std.testing.expect(std.mem.indexOf(u8, resp.camt_data[0..resp.camt_len], "<Document>") != null);
}

test "parseHitab extracts typical TAN media names" {
    const seg = "HITAB:6:4+M:1:12345:0:iPhone von Max:SMS+P:0:00000:0:photoTAN App'";
    var media: [8]TanMedium = undefined;
    const n = parseHitab(seg, &media);
    try std.testing.expectEqual(@as(u8, 2), n);
    try std.testing.expectEqualStrings("iPhone von Max", media[0].nameSlice());
    try std.testing.expectEqual(@as(u8, 1), media[0].status);
    try std.testing.expectEqualStrings("photoTAN App", media[1].nameSlice());
}

test "parseHitab takes the name, not the masked phone number or the debit IBAN" {
    // TANMedia4 as python-fints serialises it, plus a debit account after the numbers.
    const seg = "HITAB:4:4:3+0+M:1::::::::Handy Eins:********5678:017012345678:DE12100500001234567890+M:1::::::::Handy Zwei:********5679'";
    var media: [8]TanMedium = undefined;
    const n = parseHitab(seg, &media);
    try std.testing.expectEqual(@as(u8, 2), n);
    try std.testing.expectEqualStrings("Handy Eins", media[0].nameSlice());
    try std.testing.expectEqualStrings("Handy Zwei", media[1].nameSlice());
}

test "parseHitab handles reordered tokens and picks best name token" {
    // Name is intentionally the longest non-numeric token in this entry.
    const seg = "HITAB:6:4+P:1:1:2:3:DeviceNameLongerThanOthers:XYZ:123'";
    var media: [8]TanMedium = undefined;
    const n = parseHitab(seg, &media);
    try std.testing.expectEqual(@as(u8, 1), n);
    try std.testing.expectEqualStrings("DeviceNameLongerThanOthers", media[0].nameSlice());
    try std.testing.expectEqual(@as(u8, 1), media[0].status);
}

test "parseHitab supports names with non-ascii bytes" {
    const seg = "HITAB:6:4+M:1:123:0:Ger\xc3\xa4t M\xc3\xbcller'";
    var media: [8]TanMedium = undefined;
    const n = parseHitab(seg, &media);
    try std.testing.expectEqual(@as(u8, 1), n);
    try std.testing.expectEqualStrings("Ger\xc3\xa4t M\xc3\xbcller", media[0].nameSlice());
}

test "ResponseCode classification" {
    var c: ResponseCode = undefined;
    c.code = "0010".*;
    try std.testing.expect(c.isSuccess());
    try std.testing.expect(!c.isError());

    c.code = "9800".*;
    try std.testing.expect(!c.isSuccess());
    try std.testing.expect(c.isError());
}

test "the pending-only HKCAZ sends the account as IBAN:BIC" {
    var s = testSessionWithHiupd();
    var resp = ParsedResponse.init();
    parseResponse(&s, "HICAZS:19:1:4+999+1+0+9999:J:N:urn?:iso?:std?:iso?:20022?:tech?:xsd?:camt.052.001.02'", &resp);
    var buf: [4096]u8 = undefined;
    const n = buildPendingCamt(&s, "20261015", "20261114", &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "HKCAZ:3:1+DE12100500001234567890:BELADEBEXXX+") != null);
    // The regular CAMT request keeps the long form.
    const m = buildFetchStatementsCamt(&s, "20261015", "20261114", "", &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..m], "HKCAZ:3:1+DE12100500001234567890:BELADEBEXXX:1234567890::280:10050000+") != null);
}

test "escapeFintsValue escapes all five syntax characters, @ included" {
    var buf: [64]u8 = undefined;
    const n = escapeFintsValue(&buf, "Max@Pixel+1:2'?").?;
    try std.testing.expectEqualStrings("Max?@Pixel?+1?:2?'??", buf[0..n]);
}

test "HISYN and HNHBK: ids with escaped characters are read whole and written escaped" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    // Comdirect, 2026-11-16: the system id contains '+', sent as "?+".
    parseResponse(&s, "HNHBK:1:3+000000000200+300+Ps6?+xyXO+1'HISYN:40:4:5+vc?+xyXOn5KEBAACeOPWCFQWCCgQA'", &resp);
    try std.testing.expectEqualStrings("vc+xyXOn5KEBAACeOPWCFQWCCgQA", s.systemIdSlice());
    try std.testing.expectEqualStrings("Ps6+xyXO", s.dialogIdSlice());
    // Written back escaped (HKIDN, HNSHK, HNHBK header), never raw.
    var buf: [8192]u8 = undefined;
    const n = buildAuthInit(&s, &buf) orelse return error.TestUnexpectedResult;
    const msg = buf[0..n];
    try std.testing.expect(std.mem.indexOf(u8, msg, "vc?+xyXOn5KEBAACeOPWCFQWCCgQA") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, ":vc+xyX") == null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "+vc+xyX") == null);
}

test "isEscaped counts the run of '?': ??+ is a real '+'" {
    try std.testing.expect(isEscaped("a?+", 2));
    try std.testing.expect(!isEscaped("a??+", 3));
    try std.testing.expect(isEscaped("a???+", 4));
    try std.testing.expect(!isEscaped("+", 0));
}

test "HITAN: task reference and challenge are kept unescaped" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    var resp = ParsedResponse.init();
    parseResponse(&s, "HITAN:5:6:4+4++Ref?+12?:ab+Bitte TAN f?:r 50?,00 EUR eingeben'", &resp);
    try std.testing.expectEqualStrings("Ref+12:ab", resp.challenge_ref[0..resp.challenge_ref_len]);
    try std.testing.expectEqualStrings("Bitte TAN f:r 50,00 EUR eingeben", resp.challenge[0..resp.challenge_len]);
}

test "HITAB: a medium name with escaped characters is read whole" {
    var media: [4]TanMedium = undefined;
    const n = parseHitab("HITAB:5:4:3+0+M:1:::::::::::Handy?: Max?+Pixel::::::'", &media);
    try std.testing.expectEqual(@as(u8, 1), n);
    try std.testing.expectEqualStrings("Handy: Max+Pixel", media[0].name[0..media[0].name_len]);
}

test "a login with special characters is escaped in every header" {
    var s = FintsSession.init("20041177", "https://x.de/f", "max@mail.de", "p");
    var buf: [8192]u8 = undefined;
    const n = buildAuthInit(&s, &buf) orelse return error.TestUnexpectedResult;
    const msg = buf[0..n];
    try std.testing.expect(std.mem.indexOf(u8, msg, "max?@mail.de") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "max@mail.de") == null);
}

test "first dialog with a kept system id: no HKSYN, the id in HKIDN and the signature" {
    var s = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    const id = "vc+xyXOn5KEBAACeOPWCFQWCCgQA";
    @memcpy(s.system_id[0..id.len], id);
    s.system_id_len = id.len;
    var buf: [8192]u8 = undefined;
    const n = buildBpdInit(&s, &buf) orelse return error.TestUnexpectedResult;
    const msg = buf[0..n];
    try std.testing.expect(std.mem.indexOf(u8, msg, "HKSYN") == null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "HKIDN:3:2+280:20041177+u+vc?+xyXOn5KEBAACeOPWCFQWCCgQA+1") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "HNSHA:5:2+") != null);
    // Without a kept id: HKSYN asks for one, system id 0.
    var t = FintsSession.init("20041177", "https://x.de/f", "u", "p");
    const m = buildSyncInit(&t, &buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..m], "HKSYN:5:3+0") != null);
}

test "escapeFintsValue sends umlauts as ISO-8859-1" {
    var buf: [32]u8 = undefined;
    const n = escapeFintsValue(&buf, "Mein Gerät ß").?;
    try std.testing.expectEqualSlices(u8, "Mein Ger\xE4t \xDF", buf[0..n]);
}

test "escapeFintsValue keeps Latin-1 bytes and other UTF-8 as they are" {
    var buf: [32]u8 = undefined;
    const n = escapeFintsValue(&buf, "Ger\xE4t €").?;
    try std.testing.expectEqualSlices(u8, "Ger\xE4t \xE2\x82\xAC", buf[0..n]);
}

test "the signature footer escapes PIN and TAN" {
    var buf: [256]u8 = undefined;
    const n = writeSignatureFooter(&buf, 0, 5, "1234", "a+b:c'd?e@", "12?3").?;
    try std.testing.expectEqualStrings("HNSHA:5:2+1234++a?+b?:c?'d??e?@:12??3'", buf[0..n]);
}

test "HIUPD: the account holder's name is kept" {
    const s = testSessionWithHiupd();
    try std.testing.expectEqualStrings("Max Mustermann", s.owner_name[0..s.owner_name_len]);
}

test "parseResponse survives oversized numbers from the bank (found by fuzzing)" {
    const S = struct {
        var s: FintsSession = undefined;
        var r: ParsedResponse = undefined;
    };
    S.s = FintsSession.init("12345678", "https://x.de/f", "u", "p");
    S.r = ParsedResponse.init();
    // A HITAN segment version of 791 overflowed u8 in extractTanChallenge.
    parseResponse(&S.s, "HIRMS:4:2:3+3956::Starke Kundenauthentifizierung noch ausstehend.'HITAN:5:791\xbf\xca\xf9 \x16", &S.r);
    // A @len@ far larger than the reply (and than usize) must not run past the end.
    S.r = ParsedResponse.init();
    parseResponse(&S.s, "HNVSD:999:1+@99999999999999999999999@x'HIRMG:2:2+0010:ok'", &S.r);
    S.r = ParsedResponse.init();
    parseResponse(&S.s, "HITANS:4:9999+1+1+1+J:N:0'HIKAZS:5:300+1'", &S.r);
}
