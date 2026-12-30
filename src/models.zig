//! Models in the API's field order. Field names are the API's; nullable fields are optionals and
//! re-encode as `null`. Status, reason, action, provider, job status and error code are plain strings, so a value
//! newer than this SDK decodes as its raw string; `vocabulary.zig` names the known ones.

const std = @import("std");

/// A decoded answer and the memory it lives in: call `deinit` once done with `value`.
pub fn Owned(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            const gpa = self.arena.child_allocator;
            self.arena.deinit();
            gpa.destroy(self.arena);
        }
    };
}

pub const ValidationResult = struct {
    email: []const u8,
    status: []const u8,
    reason: []const u8,
    action: []const u8,
    account: ?[]const u8,
    domain: ?[]const u8,
    did_you_mean: ?[]const u8,
    free_email: ?bool,
    role_account: ?bool,
    disposable: ?bool,
    catch_all_domain: ?bool,
    mx_found: ?bool,
    mx_record: ?[]const u8,
    smtp_provider: ?[]const u8,
    domain_age_days: ?i64,
    processed_at: []const u8,
    credits_used: i64,
    request_id: []const u8,
};

pub const CreditLot = struct {
    remaining: i64,
    expires_at: []const u8,
};

pub const Credits = struct {
    balance: i64,
    debt: i64,
    pending: i64,
    lots: []const CreditLot,
};

pub const StatusCounts = struct {
    valid: i64,
    invalid: i64,
    catch_all: i64,
    unknown: i64,
    disposable: i64,
};

pub const UsageTotals = struct {
    credits_used: i64,
    by_status: StatusCounts,
};

pub const UsageDay = struct {
    date: []const u8,
    credits_used: i64,
    by_status: StatusCounts,
};

pub const UsageByKey = struct {
    key_id: []const u8,
    name: ?[]const u8,
    last4: ?[]const u8,
    credits_used: i64,
};

/// `items` of a usage answer: days when `group_by` is `day`, keys when it is `key`, the raw JSON otherwise.
pub const UsageItems = union(enum) {
    day: []const UsageDay,
    key: []const UsageByKey,
    other: std.json.Value,

    pub fn jsonStringify(self: UsageItems, jws: anytype) !void {
        switch (self) {
            .day => |days| try jws.write(days),
            .key => |keys| try jws.write(keys),
            .other => |value| try jws.write(value),
        }
    }
};

pub const UsageResponse = struct {
    from: []const u8,
    to: []const u8,
    group_by: []const u8,
    totals: UsageTotals,
    items: UsageItems,
};

/// `counts` of a bulk job: the keys the API sent, in its order (a status newer than this SDK included).
pub const PartialStatusCounts = std.json.ArrayHashMap(i64);

pub const BulkJob = struct {
    id: []const u8,
    status: []const u8,
    filename: ?[]const u8,
    total_rows: ?i64,
    unique_emails: ?i64,
    duplicates: ?i64,
    syntax_invalid: ?i64,
    local_answered: ?i64,
    processed: i64,
    credits_reserved: i64,
    credits_charged: i64,
    counts: PartialStatusCounts,
    error_code: ?[]const u8,
    webhook_endpoint_id: ?[]const u8,
    created_at: []const u8,
    started_at: ?[]const u8,
    finished_at: ?[]const u8,
    expires_at: []const u8,

    /// The number of rows counted for a status (0 when absent).
    pub fn count(job: *const BulkJob, status: []const u8) i64 {
        return job.counts.map.get(status) orelse 0;
    }
};

pub const Components = struct {
    website: []const u8,
    api: []const u8,
    bulk: []const u8,
    sign_in: []const u8,
    payments: []const u8,
    support: []const u8,
};

pub const ServiceStatus = struct {
    status: []const u8,
    components: Components,
    updated_at: []const u8,
};

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

pub const DecodeError = error{ OutOfMemory, NotJson };

fn newArena(gpa: std.mem.Allocator) error{OutOfMemory}!*std.heap.ArenaAllocator {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    return arena;
}

/// Decodes an API answer into `T` (`UsageResponse` picks its items by `group_by`).
pub fn decode(comptime T: type, gpa: std.mem.Allocator, body: []const u8) DecodeError!Owned(T) {
    const arena = try newArena(gpa);
    errdefer {
        arena.deinit();
        gpa.destroy(arena);
    }
    const a = arena.allocator();
    const value: T = if (T == UsageResponse) try decodeUsage(a, body) else std.json.parseFromSliceLeaky(T, a, body, parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    return .{ .arena = arena, .value = value };
}

const RawUsage = struct {
    from: []const u8,
    to: []const u8,
    group_by: []const u8,
    totals: UsageTotals,
    items: std.json.Value,
};

fn decodeUsage(a: std.mem.Allocator, body: []const u8) DecodeError!UsageResponse {
    const raw = std.json.parseFromSliceLeaky(RawUsage, a, body, parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    const items: UsageItems = if (std.mem.eql(u8, raw.group_by, "day"))
        .{ .day = std.json.parseFromValueLeaky([]const UsageDay, a, raw.items, parse_options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotJson,
        } }
    else if (std.mem.eql(u8, raw.group_by, "key"))
        .{ .key = std.json.parseFromValueLeaky([]const UsageByKey, a, raw.items, parse_options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotJson,
        } }
    else
        .{ .other = raw.items };
    return .{ .from = raw.from, .to = raw.to, .group_by = raw.group_by, .totals = raw.totals, .items = items };
}

/// Encodes a model back to the API's JSON (compact, `null` kept). The caller frees the result.
pub fn encode(gpa: std.mem.Allocator, value: anytype) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{});
}
