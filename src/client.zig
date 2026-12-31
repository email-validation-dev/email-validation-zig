//! The client: options, the attempt bounds, the retry loop and the account operations
//!. Bulk operations live in `bulk.zig`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const vocabulary = @import("vocabulary.zig");
const errors = @import("errors.zig");
const models = @import("models.zig");
const transport_mod = @import("transport.zig");
const bulk_mod = @import("bulk.zig");

const Diagnostics = errors.Diagnostics;
const CallError = errors.CallError;
const Kind = errors.Kind;
const Transport = transport_mod.Transport;
const Request = transport_mod.Request;
const Response = transport_mod.Response;
const Header = transport_mod.Header;
const Method = transport_mod.Method;
const Progress = transport_mod.Progress;
const nowNs = transport_mod.nowNs;

/// The SDK version, sent in the User-Agent.
pub const sdk_version = "1.0.1";
pub const user_agent = "email-validation-zig/" ++ sdk_version ++ " (zig " ++ builtin.zig_version_string ++ ")";

/// Waits between attempts and polls. Tests inject one that records the waits instead of sleeping.
pub const Sleeper = struct {
    context: ?*anyopaque = null,
    sleepFn: *const fn (context: ?*anyopaque, io: Io, duration: Io.Duration) Io.Cancelable!void,
};

/// The clocks the client reads: real time for `Retry-After` dates (Unix seconds) and a monotonic clock for
/// `bulk.wait` deadlines (seconds). Tests inject fixed ones.
pub const Clock = struct {
    context: ?*anyopaque = null,
    realFn: *const fn (context: ?*anyopaque, io: Io) f64,
    monotonicFn: *const fn (context: ?*anyopaque, io: Io) f64,
};

pub const Options = struct {
    /// Your API key (required): non-empty, no spaces or control characters.
    api_key: []const u8,
    /// `https://` (plain `http://` only to localhost, 127.0.0.1 or [::1]); `eu_base_url` for EU data residency.
    base_url: []const u8 = vocabulary.default_base_url,
    /// Per attempt: a hard bound for JSON calls, an idle bound for transfers (uploads and results). Must be > 0.
    timeout: Io.Duration = .fromSeconds(30),
    /// Retries after the first attempt.
    max_retries: u32 = 2,
    /// The longest single wait the client accepts before giving up (negative counts as 0).
    max_retry_wait: Io.Duration = .fromSeconds(10),
    /// Replaces the built-in `std.http.Client` transport (tests, proxies). Never closed by the client.
    transport: ?Transport = null,
    sleeper: ?Sleeper = null,
    clock: ?Clock = null,

    /// Never shows the key.
    pub fn format(o: *const Options, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("Options(base_url={s}, api_key=[redacted], max_retries={d})", .{ o.base_url, o.max_retries });
    }
};

/// Options every call takes.
pub const CallOptions = struct {
    /// Replaces the client's `timeout` for the attempts of this one call (must be > 0).
    request_timeout: ?Io.Duration = null,
    /// Filled with the details when the call fails.
    diagnostics: ?*Diagnostics = null,
};

pub const ValidateOptions = struct {
    /// The sign-up IP, for the abuse signals.
    ip_address: ?[]const u8 = null,
    /// Seconds the service may spend on the check (5–15; server default 10). Keep the client timeout above it.
    timeout: ?u32 = null,
    /// Skip a reused result (up to 12 months old) and check again.
    fresh: ?bool = null,
    request_timeout: ?Io.Duration = null,
    diagnostics: ?*Diagnostics = null,
};

pub const UsageGroupBy = enum { day, key };

pub const UsageOptions = struct {
    /// `YYYY-MM-DD` (UTC).
    from: ?[]const u8 = null,
    to: ?[]const u8 = null,
    group_by: ?UsageGroupBy = null,
    request_timeout: ?Io.Duration = null,
    diagnostics: ?*Diagnostics = null,
};

pub const QueryParam = struct { name: []const u8, value: []const u8 };

/// A fully read answer (JSON operations, and error answers of transfers).
pub const Reply = struct {
    arena: std.heap.ArenaAllocator,
    status: u16,
    headers: []const Header,
    body: []const u8,

    pub fn header(r: *const Reply, name: []const u8) ?[]const u8 {
        for (r.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn deinit(r: *Reply) void {
        r.arena.deinit();
    }
};

/// Bytes that `{any}` cannot print: it skips `format` and prints a slice byte by byte, but a many-item pointer only as
/// its address. The client keeps its `Authorization` value (`Bearer <key>`) this way and no other copy of the key.
const Secret = struct {
    ptr: [*]u8,
    len: usize,

    fn bytes(s: Secret) []u8 {
        return s.ptr[0..s.len];
    }
};

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: Io,
    authorization: Secret,
    base_url: []u8,
    timeout: Io.Duration,
    max_retries: u32,
    max_retry_wait: Io.Duration,
    transport: Transport,
    owned_transport: ?*transport_mod.HttpTransport,
    sleeper: ?Sleeper,
    clock: ?Clock,

    pub const InitError = error{ InvalidArgument, OutOfMemory };

    /// Builds a client. Construct it once and share it between threads; call `deinit` at the end.
    pub fn init(gpa: std.mem.Allocator, io: Io, options: Options) InitError!Client {
        if (!validApiKey(options.api_key)) return error.InvalidArgument;
        if (!validBaseUrl(options.base_url)) return error.InvalidArgument;
        if (options.timeout.nanoseconds <= 0) return error.InvalidArgument;
        const trimmed = std.mem.trimEnd(u8, options.base_url, "/");

        const authorization = try std.fmt.allocPrint(gpa, "Bearer {s}", .{options.api_key});
        errdefer {
            std.crypto.secureZero(u8, authorization);
            gpa.free(authorization);
        }
        const base_url = try gpa.dupe(u8, trimmed);
        errdefer gpa.free(base_url);

        var owned: ?*transport_mod.HttpTransport = null;
        const t: Transport = options.transport orelse blk: {
            const http = try gpa.create(transport_mod.HttpTransport);
            http.* = .init(gpa, io);
            owned = http;
            break :blk http.transport();
        };
        return .{
            .gpa = gpa,
            .io = io,
            .authorization = .{ .ptr = authorization.ptr, .len = authorization.len },
            .base_url = base_url,
            .timeout = options.timeout,
            .max_retries = options.max_retries,
            .max_retry_wait = if (options.max_retry_wait.nanoseconds < 0) .zero else options.max_retry_wait,
            .transport = t,
            .owned_transport = owned,
            .sleeper = options.sleeper,
            .clock = options.clock,
        };
    }

    /// Frees the client and its own transport (never a transport passed in `Options.transport`).
    pub fn deinit(c: *Client) void {
        if (c.owned_transport) |t| {
            t.deinit();
            c.gpa.destroy(t);
        }
        std.crypto.secureZero(u8, c.authorization.bytes());
        c.gpa.free(c.authorization.bytes());
        c.gpa.free(c.base_url);
        c.* = undefined;
    }

    /// Never shows the key.
    pub fn format(c: *const Client, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("Client(base_url={s}, api_key=[redacted], max_retries={d})", .{ c.base_url, c.max_retries });
    }

    /// Bulk jobs: create, start, wait, results, download, cancel.
    pub fn bulk(c: *Client) bulk_mod.Bulk {
        return .{ .client = c };
    }

    /// Checks one address (always a POST: the address never goes into a URL).
    pub fn validate(c: *Client, email: []const u8, options: ValidateOptions) CallError!models.Owned(models.ValidationResult) {
        var out: Io.Writer.Allocating = .init(c.gpa);
        defer out.deinit();
        var s: std.json.Stringify = .{ .writer = &out.writer };
        writeValidateBody(&s, email, options) catch return error.OutOfMemory;
        var reply = try c.executeJson(.{
            .method = .POST,
            .path = "/v1/validate",
            .json_body = out.written(),
        }, .{ .request_timeout = options.request_timeout, .diagnostics = options.diagnostics });
        defer reply.deinit();
        return c.decodeReply(models.ValidationResult, &reply, options.diagnostics);
    }

    /// The credit balance and its lots.
    pub fn credits(c: *Client, options: CallOptions) CallError!models.Owned(models.Credits) {
        var reply = try c.executeJson(.{ .method = .GET, .path = "/v1/credits" }, options);
        defer reply.deinit();
        return c.decodeReply(models.Credits, &reply, options.diagnostics);
    }

    /// Usage by day (default) or by key.
    pub fn usage(c: *Client, options: UsageOptions) CallError!models.Owned(models.UsageResponse) {
        var params: [3]QueryParam = undefined;
        var n: usize = 0;
        if (options.from) |v| {
            params[n] = .{ .name = "from", .value = v };
            n += 1;
        }
        if (options.to) |v| {
            params[n] = .{ .name = "to", .value = v };
            n += 1;
        }
        if (options.group_by) |v| {
            params[n] = .{ .name = "group_by", .value = @tagName(v) };
            n += 1;
        }
        var reply = try c.executeJson(.{ .method = .GET, .path = "/v1/usage", .query = params[0..n] }, .{
            .request_timeout = options.request_timeout,
            .diagnostics = options.diagnostics,
        });
        defer reply.deinit();
        return c.decodeReply(models.UsageResponse, &reply, options.diagnostics);
    }

    /// The service status (website, API, bulk, sign-in, payments, support).
    pub fn status(c: *Client, options: CallOptions) CallError!models.Owned(models.ServiceStatus) {
        var reply = try c.executeJson(.{ .method = .GET, .path = "/v1/status" }, options);
        defer reply.deinit();
        return c.decodeReply(models.ServiceStatus, &reply, options.diagnostics);
    }

    // ---- internals shared with bulk.zig ----

    pub const Call = struct {
        method: Method,
        path: []const u8,
        query: []const QueryParam = &.{},
        json_body: ?[]const u8 = null,
        /// A raw upload (bulk.create with a file): a transfer.
        raw_body: ?[]const u8 = null,
        content_type: ?[]const u8 = null,
        accept: []const u8 = "application/json",
        range: ?[]const u8 = null,
        /// Set by bulk.create only: the service makes one job per key.
        idempotency_key: ?[]const u8 = null,

        /// Whether the call may be sent again after no answer.
        fn resendable(call: Call) bool {
            return call.method == .GET or call.idempotency_key != null;
        }
    };

    pub fn fail(c: *Client, diagnostics: ?*Diagnostics, d: Diagnostics) errors.Error {
        _ = c;
        if (diagnostics) |out| out.* = d;
        return errors.kindError(d.kind);
    }

    pub fn failArgument(diagnostics: ?*Diagnostics, text: []const u8) error{InvalidArgument} {
        if (diagnostics) |out| out.* = errors.clientFailure(.invalid_request, 0, "invalid_request", text);
        return error.InvalidArgument;
    }

    pub fn aborted(diagnostics: ?*Diagnostics) error{Canceled} {
        if (diagnostics) |out| out.* = errors.clientFailure(.connection, 0, "aborted", errors.msg_aborted);
        return error.Canceled;
    }

    pub fn decodeReply(c: *Client, comptime T: type, reply: *const Reply, diagnostics: ?*Diagnostics) CallError!models.Owned(T) {
        return models.decode(T, c.gpa, reply.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotJson => {
                var d = errors.clientFailure(.email_validation, reply.status, "unexpected_response", errors.msg_not_json);
                d.setRequestId(c.requestId(reply));
                return c.fail(diagnostics, d);
            },
        };
    }

    pub fn effectiveTimeout(c: *const Client, request_timeout: ?Io.Duration, diagnostics: ?*Diagnostics) error{InvalidArgument}!Io.Duration {
        const t = request_timeout orelse return c.timeout;
        if (t.nanoseconds <= 0) return failArgument(diagnostics, "request_timeout must be greater than zero.");
        return t;
    }

    pub fn realNow(c: *const Client) f64 {
        if (c.clock) |clk| return clk.realFn(clk.context, c.io);
        const t = Io.Clock.real.now(c.io);
        return @as(f64, @floatFromInt(t.nanoseconds)) / std.time.ns_per_s;
    }

    pub fn monotonicNow(c: *const Client) f64 {
        if (c.clock) |clk| return clk.monotonicFn(clk.context, c.io);
        return @as(f64, @floatFromInt(nowNs(c.io))) / std.time.ns_per_s;
    }

    pub fn pause(c: *Client, duration: Io.Duration) Io.Cancelable!void {
        if (c.sleeper) |s| return s.sleepFn(s.context, c.io, duration);
        return c.io.sleep(duration, .awake);
    }

    pub fn backoff(c: *Client, attempt: u32) Io.Duration {
        const exp: f64 = std.math.pow(f64, 2, @floatFromInt(@min(attempt, 16)));
        const base = @min(8.0, 0.5 * exp);
        var bytes: [8]u8 = undefined;
        c.io.random(&bytes);
        const r = @as(f64, @floatFromInt(std.mem.readInt(u64, &bytes, .little) >> 11)) / @as(f64, @floatFromInt(@as(u64, 1) << 53));
        return secondsToDuration(base / 2 + r * base / 2);
    }

    pub fn buildUrl(c: *Client, path: []const u8, query: []const QueryParam) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(c.gpa);
        try out.appendSlice(c.gpa, c.base_url);
        try out.appendSlice(c.gpa, path);
        for (query, 0..) |q, i| {
            try out.append(c.gpa, if (i == 0) '?' else '&');
            try out.appendSlice(c.gpa, q.name);
            try out.append(c.gpa, '=');
            for (q.value) |ch| {
                const unreserved = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~';
                if (unreserved) {
                    try out.append(c.gpa, ch);
                } else {
                    var buf: [3]u8 = undefined;
                    _ = std.fmt.bufPrint(&buf, "%{X:0>2}", .{ch}) catch unreachable;
                    try out.appendSlice(c.gpa, &buf);
                }
            }
        }
        return out.toOwnedSlice(c.gpa);
    }

    pub fn apiKey(c: *const Client) []const u8 {
        return c.authorization.bytes()["Bearer ".len..];
    }

    /// The `X-Request-Id` of an answer (a `*const Reply` or `*const Response`), or null when it quotes the key or an
    /// address.
    pub fn requestId(c: *const Client, answer: anytype) ?[]const u8 {
        const id = answer.header("x-request-id") orelse return null;
        return if (errors.quotesRequest(id, c.apiKey())) null else id;
    }

    fn headersFor(c: *Client, call: Call, buf: *[6]Header) []const Header {
        var n: usize = 0;
        buf[n] = .{ .name = "authorization", .value = c.authorization.bytes() };
        n += 1;
        buf[n] = .{ .name = "accept", .value = call.accept };
        n += 1;
        buf[n] = .{ .name = "user-agent", .value = user_agent };
        n += 1;
        if (call.json_body != null) {
            buf[n] = .{ .name = "content-type", .value = "application/json" };
            n += 1;
        } else if (call.raw_body != null) {
            buf[n] = .{ .name = "content-type", .value = call.content_type orelse "text/csv" };
            n += 1;
        }
        if (call.range) |r| {
            buf[n] = .{ .name = "range", .value = r };
            n += 1;
        }
        if (call.idempotency_key) |key| {
            buf[n] = .{ .name = "idempotency-key", .value = key };
            n += 1;
        }
        return buf[0..n];
    }

    /// The drain allowance for an upload of `size` bytes: `min(size, 4 MiB) / 128 KiB/s`.
    fn drainAllowance(size: usize) Io.Duration {
        const capped: i96 = @min(size, 4 * 1024 * 1024);
        return .{ .nanoseconds = @divTrunc(capped * std.time.ns_per_s, 128 * 1024) };
    }

    const AttemptFailure = error{ Timeout, ConnectionFailed, Canceled, OutOfMemory };

    /// One JSON attempt: send, then read the whole answer, all within `limit` (+ the drain allowance for a body).
    fn attemptJson(c: *Client, request: *const Request, limit: Io.Duration) AttemptFailure!Reply {
        var task: JsonTask = .{ .client = c, .request = request };
        var bound_ns: i96 = limit.nanoseconds;
        if (request.body) |b| bound_ns += drainAllowance(b.len).nanoseconds;
        const deadline = nowNs(c.io) + clampNs(bound_ns);
        return runBounded(c.io, &task, JsonTask.run, .{ .deadline_ns = deadline }, freeReply);
    }

    /// One transfer attempt up to the answer's head, idle-bounded by `limit` (+ the drain allowance while uploading).
    pub fn attemptTransfer(c: *Client, request: *Request, limit: Io.Duration) AttemptFailure!Response {
        var progress: Progress = .init(c.io);
        request.progress = if (request.body != null) &progress else null;
        defer request.progress = null;
        var task: HeadTask = .{ .client = c, .request = request };
        var bound_ns: i96 = limit.nanoseconds;
        if (request.body) |b| bound_ns += drainAllowance(b.len).nanoseconds;
        return runBounded(c.io, &task, HeadTask.run, .{ .idle = .{ .progress = &progress, .limit_ns = clampNs(bound_ns) } }, closeResponse);
    }

    /// One read of an answer body, bounded by `limit` (the timer runs only while this read waits).
    pub fn boundedRead(c: *Client, body: transport_mod.Body, buffer: []u8, limit: Io.Duration) transport_mod.ReadError!usize {
        var task: ReadTask = .{ .io = c.io, .body = body, .buffer = buffer };
        const deadline = nowNs(c.io) + clampNs(limit.nanoseconds);
        return runBounded(c.io, &task, ReadTask.run, .{ .deadline_ns = deadline }, null);
    }

    /// Reads a whole answer body, each read idle-bounded by `limit`.
    pub fn readAllBounded(c: *Client, allocator: std.mem.Allocator, body: transport_mod.Body, limit: Io.Duration) (transport_mod.ReadError || error{OutOfMemory})![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try c.boundedRead(body, &buf, limit);
            if (n == 0) break;
            try out.appendSlice(allocator, buf[0..n]);
        }
        return out.toOwnedSlice(allocator);
    }

    fn connectionFailure(err: anyerror) Diagnostics {
        return switch (err) {
            error.Timeout => errors.clientFailure(.connection, 0, "timeout", errors.msg_timeout),
            else => errors.clientFailure(.connection, 0, "connection_error", errors.msg_unreachable),
        };
    }

    /// Runs a JSON operation with the retry rules and returns its 2xx answer.
    pub fn executeJson(c: *Client, call: Call, options: CallOptions) CallError!Reply {
        const limit = try c.effectiveTimeout(options.request_timeout, options.diagnostics);
        const url = try c.buildUrl(call.path, call.query);
        defer c.gpa.free(url);
        var header_buf: [6]Header = undefined;
        const request: Request = .{
            .method = call.method,
            .url = url,
            .headers = c.headersFor(call, &header_buf),
            .body = call.json_body,
        };
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var reply = c.attemptJson(&request, limit) catch |err| switch (err) {
                error.Canceled => return aborted(options.diagnostics),
                error.OutOfMemory => return error.OutOfMemory,
                error.Timeout, error.ConnectionFailed => {
                    if (call.resendable() and attempt < c.max_retries) {
                        c.pause(c.backoff(attempt)) catch return aborted(options.diagnostics);
                        continue;
                    }
                    return c.fail(options.diagnostics, connectionFailure(err));
                },
            };
            if (reply.status >= 200 and reply.status < 300) return reply;
            defer reply.deinit();
            const d = errors.fromResponse(c.gpa, reply.status, reply.body, c.requestId(&reply), reply.header("retry-after"), c.realNow(), c.apiKey());
            if (try c.shouldRetry(call, d, attempt, options.diagnostics)) continue;
            return c.fail(options.diagnostics, d);
        }
    }

    /// Whether an error answer is retried (and waits for it): our 429/503 (any other's only when a repeat costs
    /// nothing), and for a call with an Idempotency-Key a 409 with Retry-After (the first upload with this key is still
    /// being stored).
    pub fn shouldRetry(c: *Client, call: Call, d: Diagnostics, attempt: u32, diagnostics: ?*Diagnostics) error{Canceled}!bool {
        const arriving = call.idempotency_key != null and d.status == 409 and d.retry_after != null;
        // a 429 or 503 of a proxy or gateway does not say whether the API got the request: like no answer
        const ours = !std.mem.eql(u8, d.code, "unexpected_response") and std.mem.startsWith(u8, d.requestId() orelse "", "req_");
        const busy = (d.status == 429 or d.status == 503) and (ours or call.resendable());
        if (!arriving and !busy) return false;
        if (std.mem.eql(u8, d.code, "key_daily_cap")) return false;
        if (attempt >= c.max_retries) return false;
        const wait: Io.Duration = if (d.retry_after) |s|
            (if (s > std.math.maxInt(i32)) Io.Duration{ .nanoseconds = std.math.maxInt(i96) } else .fromSeconds(@intCast(s)))
        else
            c.backoff(attempt);
        if (wait.nanoseconds > c.max_retry_wait.nanoseconds) return false;
        c.pause(wait) catch return aborted(diagnostics);
        return true;
    }

    /// The failure for a 2xx that is not CSV (a proxy's web page must never be taken for the results file), else null.
    fn notCsv(c: *const Client, response: Response) ?Diagnostics {
        var parts = std.mem.splitScalar(u8, response.header("content-type") orelse "", ';');
        const media_type = std.mem.trim(u8, parts.first(), " \t");
        if (std.ascii.eqlIgnoreCase(media_type, "text/csv")) return null;
        // any other header text is a stranger's and is not quoted
        var said: []const u8 = if (media_type.len == 0) "no content type" else "another type";
        for ([_][]const u8{ "text/html", "text/plain", "application/json" }) |named| {
            if (std.ascii.eqlIgnoreCase(media_type, named)) said = named;
        }
        var buf: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "The API answered with something other than CSV (HTTP {d}, {s}).", .{ response.status, said }) catch unreachable;
        var d = errors.clientFailure(.email_validation, response.status, "unexpected_response", text);
        d.setRequestId(c.requestId(&response));
        return d;
    }

    /// Runs a transfer with the retry rules and returns the open 2xx answer (its body unread). Error answers are
    /// read, idle-bounded, to build the error. `attempt` counts on from its value.
    pub fn executeTransfer(c: *Client, call: Call, limit: Io.Duration, diagnostics: ?*Diagnostics, pass_status: ?u16, attempt: *u32) CallError!Response {
        const url = try c.buildUrl(call.path, call.query);
        defer c.gpa.free(url);
        var header_buf: [6]Header = undefined;
        var request: Request = .{
            .method = call.method,
            .url = url,
            .headers = c.headersFor(call, &header_buf),
            .body = call.raw_body,
        };
        while (true) : (attempt.* += 1) {
            const response = c.attemptTransfer(&request, limit) catch |err| switch (err) {
                error.Canceled => return aborted(diagnostics),
                error.OutOfMemory => return error.OutOfMemory,
                error.Timeout, error.ConnectionFailed => {
                    if (call.resendable() and attempt.* < c.max_retries) {
                        c.pause(c.backoff(attempt.*)) catch return aborted(diagnostics);
                        continue;
                    }
                    return c.fail(diagnostics, connectionFailure(err));
                },
            };
            if (response.status >= 200 and response.status < 300) {
                if (std.mem.eql(u8, call.accept, "text/csv")) {
                    if (c.notCsv(response)) |d| {
                        response.body.close(c.io); // unread
                        return c.fail(diagnostics, d);
                    }
                }
                return response;
            }
            if (pass_status) |p| {
                if (response.status == p) return response;
            }
            const d = blk: {
                defer response.body.close(c.io);
                const body = c.readAllBounded(c.gpa, response.body, limit) catch |err| switch (err) {
                    error.Canceled => return aborted(diagnostics),
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Timeout, error.ConnectionFailed => {
                        if (call.resendable() and attempt.* < c.max_retries) {
                            c.pause(c.backoff(attempt.*)) catch return aborted(diagnostics);
                            continue;
                        }
                        return c.fail(diagnostics, connectionFailure(err));
                    },
                };
                defer c.gpa.free(body);
                break :blk errors.fromResponse(c.gpa, response.status, body, c.requestId(&response), response.header("retry-after"), c.realNow(), c.apiKey());
            };
            if (try c.shouldRetry(call, d, attempt.*, diagnostics)) continue;
            return c.fail(diagnostics, d);
        }
    }
};

fn writeValidateBody(s: *std.json.Stringify, email: []const u8, options: ValidateOptions) !void {
    try s.beginObject();
    try s.objectField("email");
    try s.write(email);
    if (options.ip_address) |v| {
        try s.objectField("ip_address");
        try s.write(v);
    }
    if (options.timeout) |v| {
        try s.objectField("timeout");
        try s.write(v);
    }
    if (options.fresh) |v| {
        try s.objectField("fresh");
        try s.write(v);
    }
    try s.endObject();
}

pub fn secondsToDuration(seconds: f64) Io.Duration {
    if (!(seconds > 0)) return .zero;
    if (seconds > 1e9) return .{ .nanoseconds = std.math.maxInt(i64) };
    return .{ .nanoseconds = @intFromFloat(seconds * std.time.ns_per_s) };
}

fn clampNs(ns: i96) i64 {
    return @intCast(std.math.clamp(ns, 0, std.math.maxInt(i64) / 2));
}

// ---- the attempt bounds ----

const Bound = union(enum) {
    /// A hard deadline on the awake clock (nanoseconds).
    deadline_ns: i64,
    /// Idle: fails once `progress` has not moved for `limit_ns`.
    idle: struct { progress: *Progress, limit_ns: i64 },
};

/// Runs `run(task)` as a concurrent task and waits for it within `bound`. On expiry the task is cancelled through
/// `io` and the result is `error.Timeout` (unless the task finished meanwhile: a complete answer is kept). When the
/// caller's own task is cancelled, the inner task is cancelled too and `error.Canceled` returned. Without a
/// concurrency-capable `Io` the task runs inline, unbounded.
fn runBounded(
    io: Io,
    task: anytype,
    comptime run: anytype,
    bound: Bound,
    comptime cleanup: anytype,
) @typeInfo(@TypeOf(run)).@"fn".return_type.? {
    var future = io.concurrent(run, .{task}) catch return run(task);
    while (true) {
        const now = nowNs(io);
        const deadline = switch (bound) {
            .deadline_ns => |d| d,
            .idle => |b| b.progress.last_ns.load(.acquire) +| b.limit_ns,
        };
        if (now >= deadline) break;
        task.done.waitTimeout(io, .{ .duration = .{ .raw = .fromNanoseconds(deadline - now), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => {
                const result = future.cancel(io);
                if (@TypeOf(cleanup) != @TypeOf(null)) {
                    if (result) |value| cleanup(io, value) else |_| {}
                }
                return error.Canceled;
            },
        };
        return future.await(io);
    }
    const result = future.cancel(io);
    // a task that finished as the timer fired keeps its answer; any failure after it is the timeout
    if (result) |value| return value else |_| return error.Timeout;
}

const JsonTask = struct {
    client: *Client,
    request: *const Request,
    done: Io.Event = .unset,

    fn run(task: *JsonTask) Client.AttemptFailure!Reply {
        const c = task.client;
        defer task.done.set(c.io);
        const response = try c.transport.send(c.io, task.request);
        defer response.body.close(c.io);
        var reply: Reply = .{ .arena = .init(c.gpa), .status = response.status, .headers = &.{}, .body = &.{} };
        errdefer reply.arena.deinit();
        const a = reply.arena.allocator();
        const headers = try a.alloc(Header, response.headers.len);
        for (response.headers, headers) |src, *dst| {
            dst.* = .{ .name = try a.dupe(u8, src.name), .value = try a.dupe(u8, src.value) };
        }
        reply.headers = headers;
        var body: std.ArrayList(u8) = .empty;
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            const n = try response.body.read(c.io, &buf);
            if (n == 0) break;
            try body.appendSlice(a, buf[0..n]);
        }
        reply.body = body.items;
        return reply;
    }
};

const HeadTask = struct {
    client: *Client,
    request: *const Request,
    done: Io.Event = .unset,

    fn run(task: *HeadTask) Client.AttemptFailure!Response {
        const c = task.client;
        defer task.done.set(c.io);
        return c.transport.send(c.io, task.request);
    }
};

const ReadTask = struct {
    io: Io,
    body: transport_mod.Body,
    buffer: []u8,
    done: Io.Event = .unset,

    fn run(task: *ReadTask) transport_mod.ReadError!usize {
        defer task.done.set(task.io);
        return task.body.read(task.io, task.buffer);
    }
};

fn closeResponse(io: Io, response: Response) void {
    response.body.close(io);
}

fn freeReply(io: Io, reply: Reply) void {
    _ = io;
    var r = reply;
    r.deinit();
}

// ---- option checks ----

fn validApiKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |ch| {
        if (ch < '!' or ch > '~') return false; // visible ASCII, as every key is
    }
    return true;
}

fn hexValue(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// `base_url`: https://, or http:// to exactly localhost / 127.0.0.1 / [::1]; and it must name a host.
pub fn validBaseUrl(url: []const u8) bool {
    for (url) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
    }
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, url, "https://")) {
        rest = url["https://".len..];
    } else if (std.mem.startsWith(u8, url, "http://")) {
        rest = url["http://".len..];
        const hosts = [_][]const u8{ "localhost", "127.0.0.1", "[::1]" };
        var ok = false;
        for (hosts) |h| {
            if (!std.mem.startsWith(u8, rest, h)) continue;
            var tail = rest[h.len..];
            if (tail.len > 0 and tail[0] == ':') {
                tail = tail[1..];
                while (tail.len > 0 and tail[0] >= '0' and tail[0] <= '9') tail = tail[1..];
            }
            if (tail.len == 0 or tail[0] == '/') ok = true;
        }
        if (!ok) return false;
    } else {
        return false;
    }
    const end = std.mem.indexOfAny(u8, rest, "/\\?#") orelse rest.len;
    var host = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    if (host.len > 0 and host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        host = host[1..close];
    } else if (std.mem.indexOfScalar(u8, host, ':')) |colon| {
        host = host[0..colon];
    }
    var named = false;
    var i: usize = 0;
    while (i < host.len) : (i += 1) {
        var ch = host[i];
        if (ch == '%') {
            if (i + 2 >= host.len) return false;
            const hi = hexValue(host[i + 1]) orelse return false;
            const lo = hexValue(host[i + 2]) orelse return false;
            ch = hi * 16 + lo;
            i += 2;
        }
        if (ch <= 0x20 or ch == 0x7f) return false;
        if (ch != '.' and ch != ':') named = true;
    }
    return named;
}

test "base url checks" {
    try std.testing.expect(validBaseUrl("https://api.test"));
    try std.testing.expect(validBaseUrl("http://localhost"));
    try std.testing.expect(validBaseUrl("https://[2001:db8::1]:8443"));
    try std.testing.expect(!validBaseUrl("https://%2E/v1"));
    try std.testing.expect(!validBaseUrl("https://%/v1"));
    try std.testing.expect(!validBaseUrl("https://%2"));
    try std.testing.expect(!validBaseUrl("http://localhost@api.test"));
}
