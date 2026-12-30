//! The transport seam: a request in, a status, headers and a body reader out, or a transport error
//! (`Timeout`, `ConnectionFailed`, `Canceled`). The client bounds every attempt itself, so a transport only
//! has to use `io` for its waits (then a timed-out or cancelled attempt is cancelled through `io`).
//!
//! A transport of your own must send every non-GET request on a fresh connection that is never reused, never retry
//! by itself, never follow redirects, and close a connection whose answer it did not read to the end.

const std = @import("std");
const Io = std.Io;

pub const Method = enum {
    GET,
    POST,
    DELETE,
};

pub const Header = std.http.Header;

/// Upload progress, reported by the transport while it sends a body (the client's idle timer reads it).
pub const Progress = struct {
    io: Io,
    last_ns: std.atomic.Value(i64),

    pub fn init(io: Io) Progress {
        return .{ .io = io, .last_ns = .init(nowNs(io)) };
    }

    /// Call after every piece of the body handed to the network.
    pub fn report(p: *Progress) void {
        p.last_ns.store(nowNs(p.io), .release);
    }
};

pub fn nowNs(io: Io) i64 {
    const t = Io.Clock.awake.now(io);
    return @intCast(t.nanoseconds);
}

/// One HTTP request. Printing it never shows its headers (the key) or its body (addresses).
pub const Request = struct {
    method: Method,
    url: []const u8,
    headers: []const Header,
    /// Sent with `Content-Length`; null = no body.
    body: ?[]const u8 = null,
    /// Non-null while a body is sent: call `report` as it goes out.
    progress: ?*Progress = null,

    pub fn format(r: *const Request, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("Request({s} {s}, {d} headers hidden, body {s})", .{
            @tagName(r.method),
            r.url,
            r.headers.len,
            if (r.body == null) "none" else "hidden",
        });
    }
};

pub const SendError = error{ Timeout, ConnectionFailed, Canceled, OutOfMemory };
pub const ReadError = error{ Timeout, ConnectionFailed, Canceled };

/// The body of an answer. `read` returns 0 at the end; `close` releases the connection without reading the rest.
pub const Body = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (context: *anyopaque, io: Io, buffer: []u8) ReadError!usize,
        close: *const fn (context: *anyopaque, io: Io) void,
    };

    pub fn read(b: Body, io: Io, buffer: []u8) ReadError!usize {
        return b.vtable.read(b.context, io, buffer);
    }

    pub fn close(b: Body, io: Io) void {
        b.vtable.close(b.context, io);
    }
};

/// An answer. `headers` stay valid until `body.close`.
pub const Response = struct {
    status: u16,
    headers: []const Header,
    body: Body,

    /// The first value of a header, by case-insensitive name.
    pub fn header(r: *const Response, name: []const u8) ?[]const u8 {
        for (r.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

/// A transport: `send` performs one request (one attempt).
pub const Transport = struct {
    context: *anyopaque,
    sendFn: *const fn (context: *anyopaque, io: Io, request: *const Request) SendError!Response,

    pub fn send(t: Transport, io: Io, request: *const Request) SendError!Response {
        return t.sendFn(t.context, io, request);
    }
};

/// The built-in transport: `std.http.Client` with a fresh connection for every request (`keep_alive = false`, so a
/// connection is never reused and nothing is resent), redirects returned as answers (never followed), no compression,
/// TLS verified against the system's certificates. A body that ends before its `Content-Length` is `ConnectionFailed`.
pub const HttpTransport = struct {
    gpa: std.mem.Allocator,
    client: std.http.Client,

    pub fn init(gpa: std.mem.Allocator, io: Io) HttpTransport {
        return .{ .gpa = gpa, .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(t: *HttpTransport) void {
        t.client.deinit();
    }

    pub fn transport(t: *HttpTransport) Transport {
        return .{ .context = t, .sendFn = send };
    }

    const Exchange = struct {
        gpa: std.mem.Allocator,
        request: std.http.Client.Request,
        response: std.http.Client.Response,
        reader: *Io.Reader,
        headers: std.ArrayList(Header),
        strings: std.heap.ArenaAllocator,
        transfer_buffer: [16 * 1024]u8,
        /// The answer's `Content-Length` (null when chunked or unsized) and the body bytes handed out so far:
        /// `std.http` ends a sized body at the connection's end as if it were complete, so a short one is
        /// recognised here.
        content_length: ?u64,
        received: u64,
    };

    const body_vtable: Body.VTable = .{ .read = readBody, .close = closeBody };

    fn mapError(err: anyerror) SendError {
        return switch (err) {
            error.Canceled => error.Canceled,
            error.OutOfMemory => error.OutOfMemory,
            error.Timeout => error.Timeout,
            else => error.ConnectionFailed,
        };
    }

    fn send(context: *anyopaque, io: Io, req: *const Request) SendError!Response {
        _ = io;
        const t: *HttpTransport = @ptrCast(@alignCast(context));
        const gpa = t.gpa;
        const uri = std.Uri.parse(req.url) catch return error.ConnectionFailed;

        const ex = try gpa.create(Exchange);
        ex.gpa = gpa;
        ex.headers = .empty;
        ex.strings = .init(gpa);
        ex.content_length = null;
        ex.received = 0;
        var request_open = false;
        errdefer {
            if (request_open) ex.request.deinit();
            ex.headers.deinit(gpa);
            ex.strings.deinit();
            gpa.destroy(ex);
        }

        var std_headers: std.http.Client.Request.Headers = .{
            .accept_encoding = .omit,
            .user_agent = .omit,
            .content_type = .omit,
            .authorization = .omit,
        };
        var extra: [16]Header = undefined;
        var n_extra: usize = 0;
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                std_headers.authorization = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                std_headers.user_agent = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                std_headers.content_type = .{ .override = h.value };
            } else if (n_extra < extra.len) {
                extra[n_extra] = h;
                n_extra += 1;
            }
        }
        const method: std.http.Method = switch (req.method) {
            .GET => .GET,
            .POST => .POST,
            .DELETE => .DELETE,
        };

        ex.request = t.client.request(method, uri, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = std_headers,
            .extra_headers = extra[0..n_extra],
        }) catch |err| return mapError(err);
        request_open = true;
        ex.request.connection.?.closing = true; // a connection serves one request

        if (req.body) |body| {
            ex.request.transfer_encoding = .{ .content_length = body.len };
            var bw = ex.request.sendBodyUnflushed(&.{}) catch |err| return mapError(err);
            var offset: usize = 0;
            while (offset < body.len) {
                const end = @min(body.len, offset + 64 * 1024);
                bw.writer.writeAll(body[offset..end]) catch |err| return failure(ex, err);
                ex.request.connection.?.flush() catch |err| return failure(ex, err);
                offset = end;
                if (req.progress) |p| p.report();
            }
            bw.end() catch |err| return failure(ex, err);
            ex.request.connection.?.flush() catch |err| return failure(ex, err);
        } else if (req.method != .GET) {
            // a bodyless POST or DELETE still says its length
            ex.request.transfer_encoding = .{ .content_length = 0 };
            var bw = ex.request.sendBodyUnflushed(&.{}) catch |err| return mapError(err);
            bw.end() catch |err| return failure(ex, err);
            ex.request.connection.?.flush() catch |err| return failure(ex, err);
        } else {
            ex.request.sendBodiless() catch |err| return failure(ex, err);
        }

        ex.response = ex.request.receiveHead(&.{}) catch |err| return failure(ex, err);
        const sa = ex.strings.allocator();
        var it = ex.response.head.iterateHeaders();
        while (it.next()) |h| {
            try ex.headers.append(gpa, .{ .name = try sa.dupe(u8, h.name), .value = try sa.dupe(u8, h.value) });
        }
        const status: u16 = @backingInt(ex.response.head.status);
        // a chunked body ends with its last chunk (a cut one fails in std.http); only a sized body needs counting
        if (ex.response.head.transfer_encoding == .none) ex.content_length = ex.response.head.content_length;
        ex.reader = ex.response.reader(&ex.transfer_buffer);
        return .{
            .status = status,
            .headers = ex.headers.items,
            .body = .{ .context = ex, .vtable = &body_vtable },
        };
    }

    /// The error behind a failed write or read (the connection keeps it), as a transport error.
    fn failure(ex: *Exchange, err: anyerror) SendError {
        const c = ex.request.connection orelse return mapError(err);
        return switch (err) {
            error.ReadFailed => mapError(c.getReadError() orelse error.ConnectionFailed),
            error.WriteFailed => mapError(c.stream_writer.err orelse error.ConnectionFailed),
            else => mapError(err),
        };
    }

    fn readBody(context: *anyopaque, io: Io, buffer: []u8) ReadError!usize {
        _ = io;
        const ex: *Exchange = @ptrCast(@alignCast(context));
        const r = ex.reader;
        // hand over what has arrived (a full-buffer read would wait for the whole body)
        if (r.bufferedLen() == 0) r.fillMore() catch |err| switch (err) {
            // the end before the `Content-Length` bytes is a cut connection, never the end of the body
            error.EndOfStream => {
                const len = ex.content_length orelse return 0;
                return if (ex.received < len) error.ConnectionFailed else 0;
            },
            error.ReadFailed => return readFailure(ex),
        };
        const available = r.buffered();
        const n = @min(available.len, buffer.len);
        @memcpy(buffer[0..n], available[0..n]);
        r.toss(n);
        ex.received += n;
        return n;
    }

    fn readFailure(ex: *Exchange) ReadError {
        {
            // ReadFailed: a body framing error, or the connection's own read error
            if (ex.response.bodyErr() != null) return error.ConnectionFailed;
            const c = ex.request.connection orelse return error.ConnectionFailed;
            const err = c.getReadError() orelse return error.ConnectionFailed;
            return switch (err) {
                error.Canceled => error.Canceled,
                else => error.ConnectionFailed,
            };
        }
    }

    fn closeBody(context: *anyopaque, io: Io) void {
        _ = io;
        const ex: *Exchange = @ptrCast(@alignCast(context));
        const gpa = ex.gpa;
        // keep_alive is off, so the connection is marked closing: deinit closes it without reading the rest
        if (ex.request.connection) |c| c.closing = true;
        ex.request.deinit();
        ex.headers.deinit(gpa);
        ex.strings.deinit();
        gpa.destroy(ex);
    }
};
