//! Bulk jobs: create from a list, file content, a file path or a reader; start; wait; results whole,
//! as a stream or by range; download to a file with resume; cancel.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const vocabulary = @import("vocabulary.zig");
const errors = @import("errors.zig");
const models = @import("models.zig");
const transport_mod = @import("transport.zig");
const client_mod = @import("client.zig");

const Client = client_mod.Client;
const CallOptions = client_mod.CallOptions;
const QueryParam = client_mod.QueryParam;
const Diagnostics = errors.Diagnostics;
const CallError = errors.CallError;
const BulkJob = models.BulkJob;
const Owned = models.Owned;

pub const ContentType = enum {
    text_csv,
    text_plain,

    pub fn mime(ct: ContentType) []const u8 {
        return switch (ct) {
            .text_csv => "text/csv",
            .text_plain => "text/plain",
        };
    }
};

/// The address column: its 1-based position (1–512) or its header name.
pub const Column = union(enum) {
    index: u32,
    name: []const u8,
};

/// What `create` uploads: exactly one of these.
pub const BulkInput = union(enum) {
    /// Addresses, sent as JSON `{"emails":[…]}` (up to 100,000).
    emails: []const []const u8,
    /// File content (CSV or one address per line), sent as is. Text is content, never a path.
    data: []const u8,
    /// The path of a file to upload (read once, sent with its length).
    file_path: []const u8,
    /// A reader, read to its end once, then sent from that buffer.
    reader: *Io.Reader,
};

pub const CreateOptions = struct {
    /// For a file upload: `text/csv` (default) or `text/plain`.
    content_type: ContentType = .text_csv,
    column: ?Column = null,
    has_header: ?bool = null,
    /// Start right away (server default true). With false the job waits in `ready` until `start`.
    start: ?bool = null,
    webhook_endpoint_id: ?[]const u8 = null,
    /// Your own `Idempotency-Key` for this list, 1 to 255 visible ASCII characters without spaces: use the same key for
    /// the same list, such as the SHA-256 of the file, and a second run of your program gets the first job instead of a
    /// second one. null sends a new random key, which protects only this call's own retries.
    idempotency_key: ?[]const u8 = null,
    request_timeout: ?Io.Duration = null,
    diagnostics: ?*Diagnostics = null,
};

/// Which rows a results download holds: all, one status, or a non-empty list of statuses.
pub const Filter = union(enum) {
    all,
    status: []const u8,
    statuses: []const []const u8,
};

pub const Columns = enum { original, email_only };

pub const ResultsOptions = struct {
    filter: ?Filter = null,
    columns: ?Columns = null,
    /// Prefix cells that a spreadsheet would run as formulas (server default true).
    escape_formulas: ?bool = null,
    /// A byte range such as `bytes=0-1048575` (answered 206, or refused for shapes that cannot be cut).
    range: ?[]const u8 = null,
    request_timeout: ?Io.Duration = null,
    diagnostics: ?*Diagnostics = null,
};

/// Called with each polled job.
pub const ProgressCallback = struct {
    context: ?*anyopaque = null,
    callFn: *const fn (context: ?*anyopaque, job: *const BulkJob) void,
};

pub const WaitOptions = struct {
    /// Between polls (default 5 s, at least 1 s).
    interval: ?Io.Duration = null,
    /// Give up after this long (default: never).
    timeout: ?Io.Duration = null,
    on_progress: ?ProgressCallback = null,
    request_timeout: ?Io.Duration = null,
    diagnostics: ?*Diagnostics = null,
};

pub const DownloadOptions = struct {
    filter: ?Filter = null,
    columns: ?Columns = null,
    escape_formulas: ?bool = null,
    /// Continue this job's partial file `<path>.<job_id>.<shape>.part` (never the file at `path`).
    @"resume": bool = true,
    request_timeout: ?Io.Duration = null,
    diagnostics: ?*Diagnostics = null,
};

/// `download` also fails with the file errors: `NotAFile` (a directory, FIFO or device at `path`, or a symbolic link
/// or other non-file at the partial file's name), `FileNotFound` (a symbolic link at `path` that does not resolve),
/// `PartialFileReplaced` (the partial file was replaced during the download) and `FileSystem` (any other read, write
/// or rename failure).
pub const DownloadError = CallError || error{ NotAFile, FileNotFound, FileSystem, PartialFileReplaced };

/// Checks a job id against `^job_[0-9A-Za-z]{22}$` (the whole string).
pub fn validJobId(id: []const u8) bool {
    if (id.len != 26 or !std.mem.startsWith(u8, id, "job_")) return false;
    for (id[4..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) return false;
    }
    return true;
}

fn checkJobId(id: []const u8, diagnostics: ?*Diagnostics) errors.Error!void {
    if (validJobId(id)) return;
    if (diagnostics) |out| out.* = errors.clientFailure(.invalid_request, 0, "invalid_request", errors.msg_bad_job_id);
    return error.InvalidRequest;
}

const FilterText = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn text(f: *const FilterText) []const u8 {
        return f.buf[0..f.len];
    }
};

/// Checks a filter and writes it joined with `sep`.
fn filterText(filter: Filter, sep: u8, out: *FilterText, diagnostics: ?*Diagnostics) error{InvalidArgument}!void {
    switch (filter) {
        .all => {
            @memcpy(out.buf[0..3], "all");
            out.len = 3;
        },
        .status => |s| {
            if (std.mem.eql(u8, s, "all")) {
                @memcpy(out.buf[0..3], "all");
                out.len = 3;
                return;
            }
            if (!vocabulary.isStatus(s)) return Client.failArgument(diagnostics, "filter must be .all or one of the five statuses.");
            @memcpy(out.buf[0..s.len], s);
            out.len = s.len;
        },
        .statuses => |list| {
            if (list.len == 0) return Client.failArgument(diagnostics, "filter must not be an empty list.");
            if (list.len > 5) return Client.failArgument(diagnostics, "filter lists each status at most once.");
            out.len = 0;
            for (list, 0..) |s, i| {
                if (!vocabulary.isStatus(s)) return Client.failArgument(diagnostics, "filter lists only the five statuses.");
                if (i > 0) {
                    out.buf[out.len] = sep;
                    out.len += 1;
                }
                @memcpy(out.buf[out.len .. out.len + s.len], s);
                out.len += s.len;
            }
        },
    }
}

/// The caller's `Idempotency-Key`, checked (a line break would add a header), or a new random one written to `buf`.
fn listKey(c: *Client, given: ?[]const u8, buf: *[32]u8, diagnostics: ?*Diagnostics) CallError![]const u8 {
    if (given) |key| {
        var valid = key.len >= 1 and key.len <= 255;
        for (key) |ch| valid = valid and ch >= '!' and ch <= '~';
        if (valid) return key;
        return Client.failArgument(diagnostics, "idempotency_key must be 1 to 255 visible ASCII characters without spaces.");
    }
    var bytes: [16]u8 = undefined;
    c.io.randomSecure(&bytes) catch |err| switch (err) {
        error.Canceled => return Client.aborted(diagnostics),
        error.EntropyUnavailable => return Client.failArgument(diagnostics, "no secure random source for a key: set idempotency_key."),
    };
    buf.* = std.fmt.bytesToHex(bytes, .lower);
    return buf;
}

pub const Bulk = struct {
    client: *Client,

    /// Creates a job (HTTP 202). It sends an `Idempotency-Key`, the same on every attempt of the call, so a list sent
    /// again after a lost answer makes no second job. When it still ends in a `timeout`, `connection_error` or
    /// cancellation the job may exist anyway: call it again with the same `idempotency_key` of your own or, without
    /// one, look under Bulk lists in the dashboard first.
    pub fn create(b: Bulk, input: BulkInput, options: CreateOptions) CallError!Owned(BulkJob) {
        const c = b.client;
        var key_buf: [32]u8 = undefined;
        const key = try listKey(c, options.idempotency_key, &key_buf, options.diagnostics);
        var params: [4]QueryParam = undefined;
        var n: usize = 0;
        var column_buf: [12]u8 = undefined;
        if (options.column) |col| {
            params[n] = .{ .name = "column", .value = switch (col) {
                .index => |i| std.fmt.bufPrint(&column_buf, "{d}", .{i}) catch unreachable,
                .name => |name| name,
            } };
            n += 1;
        }
        if (options.has_header) |v| {
            params[n] = .{ .name = "has_header", .value = if (v) "true" else "false" };
            n += 1;
        }
        if (options.start) |v| {
            params[n] = .{ .name = "start", .value = if (v) "true" else "false" };
            n += 1;
        }
        if (options.webhook_endpoint_id) |v| {
            params[n] = .{ .name = "webhook_endpoint_id", .value = v };
            n += 1;
        }
        const call_options: CallOptions = .{ .request_timeout = options.request_timeout, .diagnostics = options.diagnostics };

        switch (input) {
            .emails => |emails| {
                var out: Io.Writer.Allocating = .init(c.gpa);
                defer out.deinit();
                var s: std.json.Stringify = .{ .writer = &out.writer };
                (blk: {
                    s.beginObject() catch |e| break :blk e;
                    s.objectField("emails") catch |e| break :blk e;
                    s.write(emails) catch |e| break :blk e;
                    s.endObject() catch |e| break :blk e;
                }) catch return error.OutOfMemory;
                var reply = try c.executeJson(.{
                    .method = .POST,
                    .path = "/v1/bulk",
                    .query = params[0..n],
                    .json_body = out.written(),
                    .idempotency_key = key,
                }, call_options);
                defer reply.deinit();
                return c.decodeReply(BulkJob, &reply, options.diagnostics);
            },
            .data => |data| return b.upload(data, params[0..n], key, options),
            .file_path => |path| {
                const data = Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .unlimited) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return Client.aborted(options.diagnostics),
                    else => return Client.failArgument(options.diagnostics, "file_path could not be read."),
                };
                defer c.gpa.free(data);
                return b.upload(data, params[0..n], key, options);
            },
            .reader => |reader| {
                const data = reader.allocRemaining(c.gpa, .unlimited) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return Client.failArgument(options.diagnostics, "the reader failed before the upload."),
                };
                defer c.gpa.free(data);
                return b.upload(data, params[0..n], key, options);
            },
        }
    }

    fn upload(b: Bulk, data: []const u8, params: []const QueryParam, key: []const u8, options: CreateOptions) CallError!Owned(BulkJob) {
        const c = b.client;
        const limit = try c.effectiveTimeout(options.request_timeout, options.diagnostics);
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const response = try c.executeTransfer(.{
                .method = .POST,
                .path = "/v1/bulk",
                .query = params,
                .raw_body = data,
                .content_type = options.content_type.mime(),
                .idempotency_key = key,
            }, limit, options.diagnostics, null, &attempt);
            defer response.body.close(c.io);
            const body = c.readAllBounded(c.gpa, response.body, limit) catch |err| {
                // an answer cut part-way is no answer: the same key gets the same job
                if ((err == error.Timeout or err == error.ConnectionFailed) and attempt < c.max_retries) {
                    c.pause(c.backoff(attempt)) catch return Client.aborted(options.diagnostics);
                    continue;
                }
                return readFailure(c, err, options.diagnostics);
            };
            defer c.gpa.free(body);
            return models.decode(BulkJob, c.gpa, body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotJson => {
                    var d = errors.clientFailure(.email_validation, response.status, "unexpected_response", errors.msg_not_json);
                    d.setRequestId(c.requestId(&response));
                    return c.fail(options.diagnostics, d);
                },
            };
        }
    }

    fn jobCall(b: Bulk, method: transport_mod.Method, job_id: []const u8, suffix: []const u8, options: CallOptions) CallError!Owned(BulkJob) {
        const c = b.client;
        try checkJobId(job_id, options.diagnostics);
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/v1/bulk/{s}{s}", .{ job_id, suffix }) catch unreachable;
        var reply = try c.executeJson(.{ .method = method, .path = path }, options);
        defer reply.deinit();
        return c.decodeReply(BulkJob, &reply, options.diagnostics);
    }

    pub fn get(b: Bulk, job_id: []const u8, options: CallOptions) CallError!Owned(BulkJob) {
        return b.jobCall(.GET, job_id, "", options);
    }

    /// Starts a job created with `start = false`.
    pub fn start(b: Bulk, job_id: []const u8, options: CallOptions) CallError!Owned(BulkJob) {
        return b.jobCall(.POST, job_id, "/start", options);
    }

    pub fn cancel(b: Bulk, job_id: []const u8, options: CallOptions) CallError!Owned(BulkJob) {
        return b.jobCall(.DELETE, job_id, "", options);
    }

    /// Polls until the job ends (or waits in `ready` with an `error_code`). Call `start` first for a job created
    /// with `start = false`. Check `status` before downloading.
    pub fn wait(b: Bulk, job_id: []const u8, options: WaitOptions) CallError!Owned(BulkJob) {
        const c = b.client;
        try checkJobId(job_id, options.diagnostics);
        const one_s: Io.Duration = .fromSeconds(1);
        const interval: Io.Duration = blk: {
            const i = options.interval orelse break :blk .fromSeconds(5);
            break :blk if (i.nanoseconds < one_s.nanoseconds) one_s else i;
        };
        const interval_s = @as(f64, @floatFromInt(interval.nanoseconds)) / std.time.ns_per_s;
        const deadline: ?f64 = if (options.timeout) |t| c.monotonicNow() + @as(f64, @floatFromInt(t.nanoseconds)) / std.time.ns_per_s else null;
        const poll: CallOptions = .{ .request_timeout = options.request_timeout, .diagnostics = options.diagnostics };
        while (true) {
            const job = try b.get(job_id, poll);
            if (options.on_progress) |cb| cb.callFn(cb.context, &job.value);
            if (vocabulary.isTerminalBulkJobStatus(job.value.status)) return job;
            if (std.mem.eql(u8, job.value.status, "ready")) {
                if (job.value.error_code) |code| {
                    if (code.len > 0) return job;
                }
            }
            if (deadline) |d| {
                if (c.monotonicNow() + interval_s > d) {
                    var text_buf: [160]u8 = undefined;
                    // the status only when it is one of ours: the answer could quote the key
                    const known = vocabulary.contains(&vocabulary.bulk_job_statuses, job.value.status);
                    const status_text = if (known) job.value.status else "in an unknown state";
                    const text = std.fmt.bufPrint(&text_buf, "Bulk job {s} is still {s}.", .{ job_id, status_text }) catch unreachable;
                    job.deinit();
                    return c.fail(options.diagnostics, errors.clientFailure(.connection, 0, "timeout", text));
                }
            }
            job.deinit();
            c.pause(interval) catch return Client.aborted(options.diagnostics);
        }
    }

    fn resultsQuery(options: anytype, params: *[3]QueryParam, filter_text: *FilterText) error{InvalidArgument}![]const QueryParam {
        var n: usize = 0;
        if (options.filter) |f| {
            try filterText(f, ',', filter_text, options.diagnostics);
            params[n] = .{ .name = "filter", .value = filter_text.text() };
            n += 1;
        }
        if (options.columns) |col| {
            params[n] = .{ .name = "columns", .value = @tagName(col) };
            n += 1;
        }
        if (options.escape_formulas) |v| {
            params[n] = .{ .name = "escape_formulas", .value = if (v) "true" else "false" };
            n += 1;
        }
        return params[0..n];
    }

    /// Opens the results download (2xx answer, body unread); a range answered without 206 is refused unread.
    fn openResults(b: Bulk, job_id: []const u8, options: ResultsOptions, limit: Io.Duration) CallError!transport_mod.Response {
        const c = b.client;
        try checkJobId(job_id, options.diagnostics);
        var params: [3]QueryParam = undefined;
        var ft: FilterText = .{};
        const query = try resultsQuery(options, &params, &ft);
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/v1/bulk/{s}/results", .{job_id}) catch unreachable;
        var attempt: u32 = 0;
        const response = try c.executeTransfer(.{
            .method = .GET,
            .path = path,
            .query = query,
            .accept = "text/csv",
            .range = options.range,
        }, limit, options.diagnostics, null, &attempt);
        if (options.range != null and response.status != 206) {
            // the refused answer can be the whole file: close it without reading
            var d = errors.clientFailure(.invalid_request, response.status, "invalid_request", errors.msg_range_refused);
            d.setRequestId(c.requestId(&response));
            response.body.close(c.io);
            return c.fail(options.diagnostics, d);
        }
        return response;
    }

    /// The results CSV, byte for byte (never decoded). Free it with `allocator`.
    pub fn results(b: Bulk, allocator: std.mem.Allocator, job_id: []const u8, options: ResultsOptions) CallError![]u8 {
        const c = b.client;
        const limit = try c.effectiveTimeout(options.request_timeout, options.diagnostics);
        const response = try b.openResults(job_id, options, limit);
        defer response.body.close(c.io);
        return c.readAllBounded(allocator, response.body, limit) catch |err| return readFailure(c, err, options.diagnostics);
    }

    /// The results CSV as a stream: each `read` waits at most the timeout for data. Call `close` when done.
    pub fn resultsStream(b: Bulk, job_id: []const u8, options: ResultsOptions) CallError!ResultsStream {
        const c = b.client;
        const limit = try c.effectiveTimeout(options.request_timeout, options.diagnostics);
        const response = try b.openResults(job_id, options, limit);
        return .{ .client = c, .response = response, .limit = limit, .diagnostics = options.diagnostics };
    }

    /// Downloads the results into `path` and returns its length. The bytes go to
    /// `<path>.<job_id>.<filter>-<columns>-<escaping>.part` first, which a later call continues (when the shape can
    /// be fetched in parts); the part file is moved onto `path` once complete. Run one download per destination at a
    /// time.
    pub fn download(b: Bulk, job_id: []const u8, path: []const u8, options: DownloadOptions) DownloadError!u64 {
        const c = b.client;
        const io = c.io;
        const gpa = c.gpa;
        try checkJobId(job_id, options.diagnostics);
        const limit = try c.effectiveTimeout(options.request_timeout, options.diagnostics);
        var ft: FilterText = .{};
        if (options.filter) |f| try filterText(f, '+', &ft, options.diagnostics) else {
            @memcpy(ft.buf[0..3], "all");
            ft.len = 3;
        }
        const filter_key = ft.text();
        const columns = options.columns orelse .original;
        const escaped = options.escape_formulas orelse true;
        // of the single statuses the API serves only valid, invalid and unknown in parts: catch_all and disposable share
        // one stored file, so either alone is answered with the whole file, built on the fly
        const ranged = for ([_][]const u8{ "valid", "invalid", "unknown" }) |s| {
            if (std.mem.eql(u8, filter_key, s)) break true;
        } else false;
        const resumable = columns == .original and (std.mem.eql(u8, filter_key, "all") or (!escaped and ranged));

        // settle the destination before any request
        const cwd = Io.Dir.cwd();
        var dest_owned: ?[:0]u8 = null;
        defer if (dest_owned) |d| gpa.free(d);
        var dest: []const u8 = path;
        var mode: ?Io.File.Permissions = null;
        if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) {
                const resolved = cwd.realPathFileAlloc(io, path, gpa) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.FileNotFound,
                };
                dest_owned = resolved;
                dest = resolved;
                const target = cwd.statFile(io, dest, .{}) catch return error.FileNotFound;
                if (target.kind != .file) return error.NotAFile;
                mode = target.permissions;
            } else if (st.kind != .file) {
                return error.NotAFile;
            } else {
                mode = st.permissions;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.FileSystem,
        }

        const shape = try std.fmt.allocPrint(gpa, "{s}-{s}-{s}", .{ filter_key, @tagName(columns), if (escaped) "escaped" else "raw" });
        defer gpa.free(shape);
        const part = try std.fmt.allocPrint(gpa, "{s}.{s}.{s}.part", .{ dest, job_id, shape });
        defer gpa.free(part);

        // before any request: a link or other non-file at the partial file's name is refused (and left there)
        const found = try statName(io, part);
        if (found) |st| {
            if (!st.regular) return error.NotAFile;
        }
        var size: u64 = 0;
        if (found) |st| {
            if (options.@"resume" and resumable and st.size > 0 and partContinuable(st, effectiveUid())) size = st.size;
        }
        // best effort: a partial file of a shape that cannot be resumed is of no use
        errdefer if (!resumable) cwd.deleteFile(io, part) catch {};
        var part_file: ?PartFile = null;
        defer if (part_file) |*f| f.close(io);

        const results_options: ResultsOptions = .{
            .filter = options.filter,
            .columns = options.columns,
            .escape_formulas = options.escape_formulas,
            .request_timeout = options.request_timeout,
            .diagnostics = options.diagnostics,
        };
        var complete = false;
        if (size > 0) {
            var range_buf: [40]u8 = undefined;
            const range = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{size}) catch unreachable;
            var params: [3]QueryParam = undefined;
            var ft2: FilterText = .{};
            const query = try resultsQuery(results_options, &params, &ft2);
            var path_buf: [64]u8 = undefined;
            const req_path = std.fmt.bufPrint(&path_buf, "/v1/bulk/{s}/results", .{job_id}) catch unreachable;
            var attempt: u32 = 0;
            const response = try c.executeTransfer(.{
                .method = .GET,
                .path = req_path,
                .query = query,
                .accept = "text/csv",
                .range = range,
            }, limit, options.diagnostics, 416, &attempt);
            defer response.body.close(io);
            if (response.status == 206) {
                const total = contentRangeTotal(response.header("content-range"), size) orelse
                    return partialMismatch(c, response, options.diagnostics);
                // the very file checked before the request (never a link put there meanwhile)
                part_file = try continuePart(io, part, found.?);
                try writeBody(c, response, &part_file.?, size, limit, options.diagnostics);
                if ((try part_file.?.check(io)).size != total) return partialMismatch(c, response, options.diagnostics);
                complete = true;
            } else if (response.status == 416) {
                var expected_buf: [40]u8 = undefined;
                const expected = std.fmt.bufPrint(&expected_buf, "bytes */{d}", .{size}) catch unreachable;
                const cr = response.header("content-range");
                if (cr != null and std.mem.eql(u8, cr.?, expected)) {
                    // already complete: still the very file checked
                    part_file = try continuePart(io, part, found.?);
                    complete = true;
                } else {
                    cwd.deleteFile(io, part) catch {};
                    const body = c.readAllBounded(gpa, response.body, limit) catch &.{};
                    defer if (body.len > 0) gpa.free(body);
                    const d = errors.fromResponse(gpa, response.status, body, c.requestId(&response), response.header("retry-after"), c.realNow(), c.apiKey());
                    return c.fail(options.diagnostics, d);
                }
            } else {
                // the whole file answered to the range: written into a new partial file
                part_file = try createPart(io, part);
                try writeBody(c, response, &part_file.?, 0, limit, options.diagnostics);
                complete = true;
            }
        }
        if (!complete) {
            const response = try b.openResults(job_id, results_options, limit);
            defer response.body.close(io);
            part_file = try createPart(io, part);
            try writeBody(c, response, &part_file.?, 0, limit, options.diagnostics);
        }

        const pf = &part_file.?;
        try finishPart(io, pf, part, dest, (try pf.check(io)).size, mode);
        const st = cwd.statFile(io, dest, .{}) catch return error.FileSystem;
        return st.size;
    }
};

fn partialMismatch(c: *Client, response: transport_mod.Response, diagnostics: ?*Diagnostics) errors.Error {
    var d = errors.clientFailure(.email_validation, response.status, "unexpected_response", errors.msg_partial_mismatch);
    d.setRequestId(c.requestId(&response));
    return c.fail(diagnostics, d);
}

/// `bytes <start>-<last>/<total>` with `start` equal to the part's size, `last >= start`, `total > last`.
fn contentRangeTotal(header: ?[]const u8, start: u64) ?u64 {
    const value = header orelse return null;
    if (!std.mem.startsWith(u8, value, "bytes ")) return null;
    const rest = value["bytes ".len..];
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash < dash) return null;
    const first = parseDigits(rest[0..dash]) orelse return null;
    const last = parseDigits(rest[dash + 1 .. slash]) orelse return null;
    const total = parseDigits(rest[slash + 1 ..]) orelse return null;
    if (first != start or last < first or total <= last) return null;
    return total;
}

fn parseDigits(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var n: u64 = 0;
    for (text) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = std.math.mul(u64, n, 10) catch return null;
        n = std.math.add(u64, n, ch - '0') catch return null;
    }
    return n;
}

/// Streams a body into the open partial file at `offset`.
fn writeBody(c: *Client, response: transport_mod.Response, part: *PartFile, offset: u64, limit: Io.Duration, diagnostics: ?*Diagnostics) DownloadError!void {
    var position = offset;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = c.boundedRead(response.body, &buf, limit) catch |err| return readFailure(c, err, diagnostics);
        if (n == 0) break;
        part.file.writePositionalAll(c.io, buf[0..n], position) catch return error.FileSystem;
        position += n;
    }
}

// ---- the partial file: never opened through a link ----
//
// `download`'s own partial file, `<path>.<job id>.<shape>.part`, is checked without following a link before any
// request: a symbolic link, directory, FIFO or anything else but a regular file at its name is refused (and left
// there), and nothing it points to is read or written. Only a partial file this user owns with one name (one hard
// link) is continued; any other regular file there is replaced (its name removed: a link itself, never what it
// points to). A new partial file is created by the call alone (`O_CREAT | O_EXCL`, which never follows a link) with
// mode 0600; a continued one is opened with `O_NOFOLLOW` (and `O_NONBLOCK`, so a FIFO put there cannot block the
// open) and set to 0600 through its descriptor. Every later step checks it is still that same file (device and
// inode, one name, length): the open file before any byte is written, after the body and before the move, and its
// name once more just before the move. The checks read the C library's `fstatat` / `fstat` (`statx` on Linux), which
// report the owner and the device the `std.Io` stat leaves out. On Windows the partial file is opened through
// `std.Io` without following a link and compared by file index and link count only: no owner check, default
// permissions.

const is_windows = builtin.os.tag == .windows;
const is_linux = builtin.os.tag == .linux;

/// What the checks compare: the kind, the identity (device and inode), the name count, the owner and the length.
const PartStat = struct {
    regular: bool,
    dev: u64 = 0,
    ino: u128,
    nlink: u64,
    uid: u32 = 0,
    /// the permission bits with setuid, setgid and sticky (0 on Windows)
    mode: u32 = 0,
    size: u64,

    /// `other` is this very file, a regular file with one name.
    fn same(id: PartStat, other: PartStat) bool {
        return other.regular and other.nlink == 1 and other.dev == id.dev and other.ino == id.ino;
    }
};

/// Whether a partial file found before the request may be continued: a regular file with one name, owned by `euid`
/// (no owner check on Windows).
fn partContinuable(st: PartStat, euid: u32) bool {
    return st.regular and st.nlink == 1 and (is_windows or st.uid == euid);
}

fn effectiveUid() u32 {
    if (is_windows) return 0;
    if (is_linux) return std.os.linux.geteuid();
    return @intCast(std.c.geteuid());
}

const statx_mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .INO = true, .SIZE = true };

fn fromStatx(stx: *const std.os.linux.Statx) PartStat {
    return .{
        .regular = stx.mode & 0o170000 == 0o100000,
        .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor,
        .ino = stx.ino,
        .nlink = stx.nlink,
        .uid = stx.uid,
        .mode = stx.mode & 0o7777,
        .size = stx.size,
    };
}

fn fromCStat(st: *const std.c.Stat) PartStat {
    const mode: u32 = @intCast(st.mode);
    return .{
        .regular = mode & 0o170000 == 0o100000,
        .dev = if (@typeInfo(@TypeOf(st.dev)).int.signedness == .signed) @bitCast(@as(i64, st.dev)) else @as(u64, st.dev),
        .ino = @intCast(st.ino),
        .nlink = @intCast(st.nlink),
        .uid = @intCast(st.uid),
        .mode = mode & 0o7777,
        .size = @intCast(st.size),
    };
}

fn fromIoStat(st: Io.File.Stat) PartStat {
    return .{ .regular = st.kind == .file, .ino = @intCast(st.inode), .nlink = @intCast(st.nlink), .size = st.size };
}

/// The file at `path` itself, a link never followed (null when nothing is there).
fn statName(io: Io, path: []const u8) error{FileSystem}!?PartStat {
    if (is_windows) {
        const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return error.FileSystem,
        };
        return fromIoStat(st);
    }
    const z = std.posix.toPosixPath(path) catch return error.FileSystem;
    if (is_linux) {
        const linux = std.os.linux;
        var stx: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, &z, linux.AT.SYMLINK_NOFOLLOW, statx_mask, &stx);
        return switch (linux.errno(rc)) {
            .SUCCESS => fromStatx(&stx),
            .NOENT => null,
            else => error.FileSystem,
        };
    }
    var st: std.c.Stat = undefined;
    const rc = std.c.fstatat(std.c.AT.FDCWD, &z, &st, std.c.AT.SYMLINK_NOFOLLOW);
    return switch (std.posix.errno(rc)) {
        .SUCCESS => fromCStat(&st),
        .NOENT => null,
        else => error.FileSystem,
    };
}

/// The open file.
fn statOpen(io: Io, file: Io.File) error{FileSystem}!PartStat {
    if (is_windows) return fromIoStat(file.stat(io) catch return error.FileSystem);
    if (is_linux) {
        const linux = std.os.linux;
        var stx: linux.Statx = undefined;
        const rc = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, statx_mask, &stx);
        if (linux.errno(rc) != .SUCCESS) return error.FileSystem;
        return fromStatx(&stx);
    }
    var st: std.c.Stat = undefined;
    if (std.posix.errno(std.c.fstat(file.handle, &st)) != .SUCCESS) return error.FileSystem;
    return fromCStat(&st);
}

/// The open partial file and the identity it must keep.
const PartFile = struct {
    file: Io.File,
    id: PartStat,
    open: bool = true,

    fn close(p: *PartFile, io: Io) void {
        if (!p.open) return;
        p.open = false;
        p.file.close(io);
    }

    /// The open file, still the same one (with one name).
    fn check(p: *PartFile, io: Io) error{PartialFileReplaced}!PartStat {
        const st = statOpen(io, p.file) catch return error.PartialFileReplaced;
        if (!p.id.same(st)) return error.PartialFileReplaced;
        return st;
    }

    /// The open file's permission bits set to `mode`, through its descriptor (never by name; not on Windows).
    fn tighten(p: *PartFile, io: Io, st: PartStat, mode: u32) error{FileSystem}!void {
        if (is_windows) return;
        if (st.mode == mode) return;
        p.file.setPermissions(io, .fromMode(@intCast(mode))) catch return error.FileSystem;
    }
};

/// The partial file `found` before the request, opened to continue it: only the very file checked (same device and
/// inode, one name, same length), never through a link, set to 0600.
fn continuePart(io: Io, part: []const u8, found: PartStat) DownloadError!PartFile {
    const file: Io.File = if (is_windows)
        Io.Dir.cwd().openFile(io, part, .{ .mode = .write_only, .follow_symlinks = false, .allow_directory = false }) catch
            return error.PartialFileReplaced
    else
        .{
            .handle = std.posix.openat(std.posix.AT.FDCWD, part, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch
                return error.PartialFileReplaced,
            .flags = .{ .nonblocking = false },
        };
    var p: PartFile = .{ .file = file, .id = found };
    errdefer p.close(io);
    const st = try p.check(io);
    if (st.size != found.size) return error.PartialFileReplaced;
    // a partial file left by an older version: readable by its owner only from now on
    try p.tighten(io, st, 0o600);
    return p;
}

/// A new partial file of this call's own, readable by its owner only: whatever sits at its name is removed first (a
/// link itself, never what it points to), and the exclusive create fails rather than open a name that came back.
fn createPart(io: Io, part: []const u8) DownloadError!PartFile {
    const cwd = Io.Dir.cwd();
    cwd.deleteFile(io, part) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return error.FileSystem,
    };
    const file = cwd.createFile(io, part, .{ .exclusive = true, .truncate = false, .permissions = if (is_windows) .default_file else .fromMode(0o600) }) catch
        return error.FileSystem;
    var p: PartFile = .{ .file = file, .id = undefined };
    errdefer p.close(io);
    const st = statOpen(io, file) catch return error.PartialFileReplaced;
    if (!st.regular or st.nlink != 1 or st.size != 0) return error.PartialFileReplaced;
    p.id = st;
    try p.tighten(io, st, 0o600);
    return p;
}

/// After the body: still the file this call wrote or checked, `length` bytes long. It gets the permission bits of
/// the file at `dest` (`mode`, from before the request; never a setuid, setgid or sticky bit; a new file there stays
/// 0600), is closed, checked by name once more and moved onto `dest`.
fn finishPart(io: Io, p: *PartFile, part: []const u8, dest: []const u8, length: u64, mode: ?Io.File.Permissions) DownloadError!void {
    const st = try p.check(io);
    if (st.size != length) return error.PartialFileReplaced;
    if (!is_windows) {
        if (mode) |m| try p.tighten(io, st, @as(u32, @intCast(m.toMode())) & 0o777);
    }
    p.close(io);
    const again = (statName(io, part) catch return error.PartialFileReplaced) orelse return error.PartialFileReplaced;
    if (!p.id.same(again) or again.size != length) return error.PartialFileReplaced;
    const cwd = Io.Dir.cwd();
    cwd.rename(part, cwd, dest, io) catch return error.FileSystem;
}

test "a partial file of another user is not continued" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "p.part", .data = "abc" });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/p.part", .{tmp.sub_path});
    const st = (try statName(io, path)).?;
    try std.testing.expect(partContinuable(st, effectiveUid()));
    if (!is_windows) try std.testing.expect(!partContinuable(st, effectiveUid() +% 1));
}

fn readFailure(c: *Client, err: anyerror, diagnostics: ?*Diagnostics) CallError {
    return switch (err) {
        error.Canceled => Client.aborted(diagnostics),
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => c.fail(diagnostics, errors.clientFailure(.connection, 0, "timeout", errors.msg_timeout)),
        else => c.fail(diagnostics, errors.clientFailure(.connection, 0, "connection_error", errors.msg_unreachable)),
    };
}

/// The results CSV as a pull stream. Every failure is in the error family (`error.Connection` with `timeout`,
/// `connection_error`), or `error.Canceled` when the caller cancels.
pub const ResultsStream = struct {
    client: *Client,
    response: transport_mod.Response,
    limit: Io.Duration,
    diagnostics: ?*Diagnostics,
    closed: bool = false,

    /// Reads into `buffer`; 0 means the end of the file.
    pub fn read(s: *ResultsStream, buffer: []u8) CallError!usize {
        if (s.closed) return 0;
        return s.client.boundedRead(s.response.body, buffer, s.limit) catch |err| return readFailure(s.client, err, s.diagnostics);
    }

    pub fn close(s: *ResultsStream) void {
        if (s.closed) return;
        s.closed = true;
        s.response.body.close(s.client.io);
    }
};
