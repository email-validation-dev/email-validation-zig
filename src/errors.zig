//! One error family. Zig errors carry no payload, so every call returns one error per kind
//! (`error.RateLimit`, …) and, when the caller passes `.diagnostics = &diag`, fills `diag` with the kind, the HTTP
//! status, the code, the message, the request id and `Retry-After`. Branch on the error or on `diag.code`, never on
//! the message.

const std = @import("std");
const vocabulary = @import("vocabulary.zig");

pub const Kind = vocabulary.Kind;

/// One Zig error per kind. `EmailValidation` is the base kind, used directly for a 2xx answer that is not JSON and
/// for a partial download that does not match the result file.
pub const Error = error{
    EmailValidation,
    InvalidRequest,
    Authentication,
    InsufficientCredits,
    PermissionDenied,
    NotFound,
    Conflict,
    RateLimit,
    ServiceUnavailable,
    Server,
    Connection,
};

/// What every SDK call can return: an API or connection error, an argument error (`error.InvalidArgument`, raised
/// before any request), `error.OutOfMemory`, or `error.Canceled` when the caller cancels the task the call runs in
/// (Zig's own cancellation error; `diagnostics` then says `aborted`).
pub const CallError = Error || error{ InvalidArgument, OutOfMemory, Canceled };

pub fn kindError(kind: Kind) Error {
    return switch (kind) {
        .email_validation => error.EmailValidation,
        .invalid_request => error.InvalidRequest,
        .authentication => error.Authentication,
        .insufficient_credits => error.InsufficientCredits,
        .permission_denied => error.PermissionDenied,
        .not_found => error.NotFound,
        .conflict => error.Conflict,
        .rate_limit => error.RateLimit,
        .service_unavailable => error.ServiceUnavailable,
        .server => error.Server,
        .connection => error.Connection,
    };
}

pub const message_capacity = 512;
pub const request_id_capacity = 64;

/// The details of the last failed call that was given this value. Holds no pointers into freed memory: the message
/// and the request id are copied into fixed buffers (a longer message is cut at 512 bytes).
pub const Diagnostics = struct {
    kind: Kind = .email_validation,
    /// The HTTP status, or 0 when no answer arrived (or the call was refused before sending).
    status: u16 = 0,
    /// An API error code (`vocabulary.error_codes`) or a client code (`connection_error`, `timeout`,
    /// `unexpected_response`, `aborted`).
    code: []const u8 = "",
    /// Whole seconds from `Retry-After`, or null.
    retry_after: ?u64 = null,
    message_buf: [message_capacity]u8 = undefined,
    message_len: usize = 0,
    request_id_buf: [request_id_capacity]u8 = undefined,
    request_id_len: ?usize = null,

    /// The message for people (it may change: never branch on it).
    pub fn message(d: *const Diagnostics) []const u8 {
        return d.message_buf[0..d.message_len];
    }

    /// The request id from the error envelope or the `X-Request-Id` header, or null.
    pub fn requestId(d: *const Diagnostics) ?[]const u8 {
        const len = d.request_id_len orelse return null;
        return d.request_id_buf[0..len];
    }

    pub fn setMessage(d: *Diagnostics, text: []const u8) void {
        const n = @min(text.len, message_capacity);
        @memcpy(d.message_buf[0..n], text[0..n]);
        d.message_len = n;
    }

    pub fn setRequestId(d: *Diagnostics, id: ?[]const u8) void {
        const value = id orelse {
            d.request_id_len = null;
            return;
        };
        const n = @min(value.len, request_id_capacity);
        @memcpy(d.request_id_buf[0..n], value[0..n]);
        d.request_id_len = n;
    }

    /// Kind, status, code and request id; never the key, a request body or a checked address.
    pub fn format(d: *const Diagnostics, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} (status {d}, code {s}, request id {s}): {s}", .{
            d.kind.canonicalName(),
            d.status,
            d.code,
            d.requestId() orelse "none",
            d.message(),
        });
    }
};

/// Builds a client-side failure (status 0 unless given).
pub fn clientFailure(kind: Kind, status: u16, code: []const u8, text: []const u8) Diagnostics {
    var d: Diagnostics = .{ .kind = kind, .status = status, .code = code };
    d.setMessage(text);
    return d;
}

pub const msg_not_json = "The API answered with something other than JSON.";
pub const msg_unreachable = "The API could not be reached.";
pub const msg_timeout = "The request timed out.";
pub const msg_aborted = "The request was aborted.";
pub const msg_bad_job_id = "Not a bulk job id (expected job_ followed by 22 letters and digits).";
pub const msg_range_refused = "This download cannot be fetched in parts: use filter .all (or valid, invalid or unknown alone with escape_formulas false) and columns .original with a range.";
pub const msg_partial_mismatch = "The partial download does not match the result file.";

/// Whether `text` holds 12 characters of the key in a row, a shorter key as a whole, or an address (an @, or the %40 a
/// URL has for it): a proxy in front of the API can repeat the request, and an error's text ends in logs.
pub fn quotesRequest(text: []const u8, key: []const u8) bool {
    if (std.mem.indexOfScalar(u8, text, '@') != null or std.mem.indexOf(u8, text, "%40") != null) return true;
    const run: usize = @min(key.len, 12);
    var i: usize = 0;
    while (i + run <= key.len) : (i += 1) {
        if (std.mem.indexOf(u8, text, key[i .. i + run]) != null) return true;
    }
    return false;
}

/// Builds the failure of a non-2xx answer. A message or request id that quotes the key or an address is left out.
pub fn fromResponse(
    gpa: std.mem.Allocator,
    status: u16,
    body: []const u8,
    request_id_header: ?[]const u8,
    retry_after_header: ?[]const u8,
    now_unix_s: f64,
    key: []const u8,
) Diagnostics {
    var d: Diagnostics = .{ .kind = Kind.fromStatus(status), .status = status, .code = "unexpected_response" };
    var envelope_request_id: ?[]const u8 = null;
    var have_message = false;

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch null;
    defer if (parsed) |*p| p.deinit();
    if (parsed) |p| envelope: {
        if (p.value != .object) break :envelope;
        const err_value = p.value.object.get("error") orelse break :envelope;
        if (err_value != .object) break :envelope;
        if (err_value.object.get("request_id")) |rid| {
            if (rid == .string and !quotesRequest(rid.string, key)) envelope_request_id = rid.string;
        }
        const code_value = err_value.object.get("code") orelse break :envelope;
        if (code_value != .string) break :envelope;
        const entry = vocabulary.errorCode(code_value.string) orelse break :envelope;
        d.code = entry.code;
        if (err_value.object.get("message")) |m| {
            if (m == .string and !quotesRequest(m.string, key)) {
                d.setMessage(m.string);
                have_message = true;
            }
        }
        if (!have_message) {
            d.setMessage(entry.code);
            have_message = true;
        }
    }
    if (!have_message) {
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "Unexpected HTTP {d} from the API.", .{status}) catch unreachable;
        d.setMessage(text);
    }
    d.setRequestId(envelope_request_id orelse request_id_header);
    d.retry_after = if (retry_after_header) |v| parseRetryAfter(v, now_unix_s) else null;
    return d;
}

/// `Retry-After` in whole seconds: ASCII digits (saturating), or an HTTP date counted against
/// `now_unix_s` with a true ceiling (never negative); anything else is null. Never fails.
pub fn parseRetryAfter(raw: []const u8, now_unix_s: f64) ?u64 {
    const value = std.mem.trim(u8, raw, " ");
    if (value.len == 0) return null;
    var all_digits = true;
    for (value) |c| {
        if (c < '0' or c > '9') {
            all_digits = false;
            break;
        }
    }
    if (all_digits) {
        var n: u64 = 0;
        for (value) |c| {
            n = std.math.mul(u64, n, 10) catch return std.math.maxInt(u64);
            n = std.math.add(u64, n, c - '0') catch return std.math.maxInt(u64);
        }
        return n;
    }
    const when = parseHttpDate(value) orelse return null;
    const delta = @as(f64, @floatFromInt(when)) - now_unix_s;
    if (delta <= 0) return 0;
    return @intFromFloat(@ceil(delta));
}

const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const day_names = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const long_day_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

fn monthIndex(text: []const u8) ?u8 {
    for (month_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, text)) return @intCast(i + 1);
    }
    return null;
}

fn isDayName(text: []const u8, names: []const []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, text)) return true;
    }
    return false;
}

fn digits(text: []const u8, len: usize) ?u32 {
    if (text.len != len) return null;
    var n: u32 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

fn parseClock(text: []const u8) ?u32 {
    if (text.len != 8 or text[2] != ':' or text[5] != ':') return null;
    const h = digits(text[0..2], 2) orelse return null;
    const m = digits(text[3..5], 2) orelse return null;
    const s = digits(text[6..8], 2) orelse return null;
    if (h > 23 or m > 59 or s > 60) return null;
    return h * 3600 + m * 60 + s;
}

fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn epoch(year: i64, month: u8, day: u8, seconds: u32) ?i64 {
    if (day < 1 or day > 31) return null;
    return daysFromCivil(year, month, day) * 86400 + seconds;
}

/// IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`), RFC 850 (`Sunday, 06-Nov-94 08:49:37 GMT`) and asctime
/// (`Sun Nov  6 08:49:37 1994`); a missing zone counts as UTC.
pub fn parseHttpDate(text: []const u8) ?i64 {
    var parts: [6][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |part| {
        if (n == parts.len) return null;
        parts[n] = part;
        n += 1;
    }
    if (n >= 5 and parts[0].len == 4 and parts[0][3] == ',' and isDayName(parts[0][0..3], &day_names)) {
        // IMF-fixdate
        if (n == 6 and !std.mem.eql(u8, parts[5], "GMT")) return null;
        const day = digits(parts[1], 2) orelse return null;
        const month = monthIndex(parts[2]) orelse return null;
        const year = digits(parts[3], 4) orelse return null;
        const secs = parseClock(parts[4]) orelse return null;
        return epoch(year, month, @intCast(day), secs);
    }
    if (n >= 3 and parts[0].len > 1 and parts[0][parts[0].len - 1] == ',' and isDayName(parts[0][0 .. parts[0].len - 1], &long_day_names)) {
        // RFC 850
        if (n == 4 and !std.mem.eql(u8, parts[3], "GMT")) return null;
        if (n > 4) return null;
        const date = parts[1];
        if (date.len != 9 or date[2] != '-' or date[6] != '-') return null;
        const day = digits(date[0..2], 2) orelse return null;
        const month = monthIndex(date[3..6]) orelse return null;
        const yy = digits(date[7..9], 2) orelse return null;
        const year: i64 = if (yy < 70) 2000 + @as(i64, yy) else 1900 + @as(i64, yy);
        const secs = parseClock(parts[2]) orelse return null;
        return epoch(year, month, @intCast(day), secs);
    }
    if (n == 5 and isDayName(parts[0], &day_names)) {
        // asctime
        const month = monthIndex(parts[1]) orelse return null;
        const day = (if (parts[2].len == 1) digits(parts[2], 1) else digits(parts[2], 2)) orelse return null;
        const secs = parseClock(parts[3]) orelse return null;
        const year = digits(parts[4], 4) orelse return null;
        return epoch(year, month, @intCast(day), secs);
    }
    return null;
}

test "retry-after" {
    try std.testing.expectEqual(@as(?u64, 7), parseRetryAfter("7", 0));
    try std.testing.expectEqual(@as(?u64, 7), parseRetryAfter(" 7 ", 0));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseRetryAfter("99999999999999999999999", 0));
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfter("-1", 0));
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfter("1.5", 0));
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfter("", 0));
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfter("soon", 0));
    try std.testing.expectEqual(@as(?u64, null), parseRetryAfter("2026-11-21T10:00:00Z", 0));
    try std.testing.expectEqual(@as(?i64, 784111777), parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, 784111777), parseHttpDate("Sunday, 06-Nov-94 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, 784111777), parseHttpDate("Sun Nov  6 08:49:37 1994"));
    try std.testing.expectEqual(@as(?u64, 3), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111774));
    try std.testing.expectEqual(@as(?u64, 3), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111774.5));
    try std.testing.expectEqual(@as(?u64, 0), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111780));
}
