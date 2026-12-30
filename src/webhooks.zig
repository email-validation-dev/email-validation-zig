//! Webhook verification, Standard Webhooks scheme: HMAC-SHA256 over `<id>.<timestamp>.<raw body>`,
//! compared in constant time (`std.crypto.timing_safe.eql`).

const std = @import("std");
const vocabulary = @import("vocabulary.zig");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// Why a delivery was refused; `message()` gives the fixed text.
pub const WebhookFailure = enum {
    missing_headers,
    invalid_timestamp,
    timestamp_out_of_tolerance,
    missing_secret,
    invalid_secret,
    body_not_json,
    no_signature_matched,

    pub fn message(failure: WebhookFailure) []const u8 {
        return switch (failure) {
            .missing_headers => "Missing webhook headers.",
            .invalid_timestamp => "Invalid webhook timestamp.",
            .timestamp_out_of_tolerance => "Webhook timestamp is outside the allowed tolerance.",
            .missing_secret => "Missing webhook secret.",
            .invalid_secret => "The webhook secret is not valid (expected whsec_ followed by base64).",
            .body_not_json => "The webhook body is not JSON.",
            .no_signature_matched => "No webhook signature matched.",
        };
    }
};

pub const VerifyError = error{ WebhookVerification, OutOfMemory };

pub const Header = std.http.Header;

/// A header name with all its values.
pub const HeaderValues = struct { name: []const u8, values: []const []const u8 };

/// The request headers of a delivery, in any of these forms. Names match case-insensitively; all values of a name
/// (repeated pairs, list items, names differing only in case) are joined with one space.
pub const WebhookHeaders = union(enum) {
    /// Name/value pairs (a map, or pairs with repeated names).
    pairs: []const Header,
    /// Name → list of values.
    lists: []const HeaderValues,
    /// A string map of name → value.
    map: *const std.StringHashMapUnmanaged([]const u8),
    /// The head of a request read by `std.http.Server` (`request.iterateHeaders()`).
    iterator: std.http.HeaderIterator,
};

pub const VerifyOptions = struct {
    /// How far the timestamp may be from `now`; the check passes at exactly the tolerance.
    tolerance: std.Io.Duration = vocabulary.default_webhook_tolerance,
    /// Now, in Unix seconds; null reads the real clock of `io`.
    now: ?i64 = null,
    /// Filled with the reason when verification fails.
    failure: ?*WebhookFailure = null,
};

/// A verified delivery: `type`, `timestamp` and `data` of the body (null when absent), and the whole body as JSON.
/// Any JSON object verifies, whatever its fields. Call `deinit` once done.
pub const WebhookEvent = struct {
    arena: *std.heap.ArenaAllocator,
    type: ?[]const u8,
    timestamp: ?[]const u8,
    data: ?std.json.Value,
    body: std.json.Value,

    pub fn deinit(self: WebhookEvent) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self.arena);
    }
};

const Joined = struct {
    buf: std.ArrayList(u8) = .empty,
    found: bool = false,

    fn add(j: *Joined, gpa: std.mem.Allocator, value: []const u8) !void {
        if (j.found) try j.buf.append(gpa, ' ');
        try j.buf.appendSlice(gpa, value);
        j.found = true;
    }
};

fn collect(gpa: std.mem.Allocator, headers: WebhookHeaders, name: []const u8, out: *Joined) !void {
    switch (headers) {
        .pairs => |pairs| for (pairs) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) try out.add(gpa, h.value);
        },
        .lists => |lists| for (lists) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            for (h.values) |v| try out.add(gpa, v);
        },
        .map => |map| {
            var it = map.iterator();
            while (it.next()) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) try out.add(gpa, entry.value_ptr.*);
            }
        },
        .iterator => |iterator| {
            var it = iterator;
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, name)) try out.add(gpa, h.value);
            }
        },
    }
}

fn isStrictBase64(text: []const u8) bool {
    if (text.len == 0 or text.len % 4 != 0) return false;
    var padding: usize = 0;
    for (text, 0..) |c, i| {
        const alpha = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '+' or c == '/';
        if (c == '=') {
            if (i < text.len - 2) return false;
            padding += 1;
        } else if (!alpha or padding > 0) {
            return false;
        }
    }
    return true;
}

/// Decodes strict standard base64 (RFC 4648 §4: alphabet only, `=` padding to a multiple of 4).
fn decodeStrict(gpa: std.mem.Allocator, text: []const u8) !?[]u8 {
    if (!isStrictBase64(text)) return null;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(text) catch return null;
    const out = try gpa.alloc(u8, size);
    decoder.decode(out, text) catch {
        gpa.free(out);
        return null;
    };
    return out;
}

fn fail(options: VerifyOptions, failure: WebhookFailure) VerifyError {
    if (options.failure) |f| f.* = failure;
    return error.WebhookVerification;
}

fn expectedSignature(key: []const u8, msg_id: []const u8, timestamp: []const u8, payload: []const u8) [HmacSha256.mac_length]u8 {
    var mac: [HmacSha256.mac_length]u8 = undefined;
    var h = HmacSha256.init(key);
    h.update(msg_id);
    h.update(".");
    h.update(timestamp);
    h.update(".");
    h.update(payload);
    h.final(&mac);
    return mac;
}

/// Verifies a delivery and returns its event. `payload` is the raw request body, exactly as received.
pub fn verifyWebhook(
    gpa: std.mem.Allocator,
    io: std.Io,
    payload: []const u8,
    headers: WebhookHeaders,
    secret: []const u8,
    options: VerifyOptions,
) VerifyError!WebhookEvent {
    var id: Joined = .{};
    defer id.buf.deinit(gpa);
    var ts: Joined = .{};
    defer ts.buf.deinit(gpa);
    var sig: Joined = .{};
    defer sig.buf.deinit(gpa);
    try collect(gpa, headers, "webhook-id", &id);
    try collect(gpa, headers, "webhook-timestamp", &ts);
    try collect(gpa, headers, "webhook-signature", &sig);
    if (id.buf.items.len == 0 or ts.buf.items.len == 0 or sig.buf.items.len == 0) return fail(options, .missing_headers);

    const timestamp_text = ts.buf.items;
    if (timestamp_text.len > 12) return fail(options, .invalid_timestamp);
    var timestamp: i64 = 0;
    for (timestamp_text) |c| {
        if (c < '0' or c > '9') return fail(options, .invalid_timestamp);
        timestamp = timestamp * 10 + (c - '0');
    }

    const now = options.now orelse std.Io.Clock.real.now(io).toSeconds();
    const tolerance_s = options.tolerance.toSeconds();
    const diff = if (now > timestamp) now - timestamp else timestamp - now;
    if (diff > tolerance_s) return fail(options, .timestamp_out_of_tolerance);

    if (secret.len == 0) return fail(options, .missing_secret);
    const secret_text = if (std.mem.startsWith(u8, secret, "whsec_")) secret["whsec_".len..] else secret;
    const key = (try decodeStrict(gpa, secret_text)) orelse return fail(options, .invalid_secret);
    defer gpa.free(key);
    if (key.len == 0) return fail(options, .invalid_secret);

    const expected = expectedSignature(key, id.buf.items, timestamp_text, payload);
    var matched = false;
    var entries = std.mem.tokenizeScalar(u8, sig.buf.items, ' ');
    while (entries.next()) |raw_entry| {
        const entry = if (std.mem.endsWith(u8, raw_entry, ",")) raw_entry[0 .. raw_entry.len - 1] else raw_entry;
        const comma = std.mem.indexOfScalar(u8, entry, ',') orelse continue;
        if (!std.mem.eql(u8, entry[0..comma], "v1")) continue;
        const decoded = (try decodeStrict(gpa, entry[comma + 1 ..])) orelse continue;
        defer gpa.free(decoded);
        if (decoded.len != expected.len) continue;
        if (std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, decoded[0..HmacSha256.mac_length].*, expected)) {
            matched = true;
            break;
        }
    }
    if (!matched) return fail(options, .no_signature_matched);

    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    errdefer {
        arena.deinit();
        gpa.destroy(arena);
    }
    const body = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), payload, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(options, .body_not_json),
    };
    if (body != .object) return fail(options, .body_not_json);
    const type_value = body.object.get("type");
    const ts_value = body.object.get("timestamp");
    return .{
        .arena = arena,
        .type = if (type_value) |v| (if (v == .string) v.string else null) else null,
        .timestamp = if (ts_value) |v| (if (v == .string) v.string else null) else null,
        .data = body.object.get("data"),
        .body = body,
    };
}

/// Signs a payload as the API does: `v1,<base64>`. For local tests of a webhook handler. The caller frees it.
pub fn signWebhook(
    gpa: std.mem.Allocator,
    msg_id: []const u8,
    timestamp_s: i64,
    payload: []const u8,
    secret: []const u8,
) error{ OutOfMemory, InvalidSecret }![]u8 {
    const secret_text = if (std.mem.startsWith(u8, secret, "whsec_")) secret["whsec_".len..] else secret;
    const key = (try decodeStrict(gpa, secret_text)) orelse return error.InvalidSecret;
    defer gpa.free(key);
    if (key.len == 0) return error.InvalidSecret;
    var ts_buf: [24]u8 = undefined;
    const ts = std.fmt.bufPrint(&ts_buf, "{d}", .{timestamp_s}) catch unreachable;
    const mac = expectedSignature(key, msg_id, ts, payload);
    const encoder = std.base64.standard.Encoder;
    const out = try gpa.alloc(u8, 3 + encoder.calcSize(mac.len));
    @memcpy(out[0..3], "v1,");
    _ = encoder.encode(out[3..], &mac);
    return out;
}

test "published Standard Webhooks vector" {
    const gpa = std.testing.allocator;
    const sig = try signWebhook(gpa, "msg_p5jXN8AQM9LWM0D4loKWxJek", 1614265330, "{\"test\": 2432232314}", "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw");
    defer gpa.free(sig);
    try std.testing.expectEqualStrings("v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=", sig);
}
