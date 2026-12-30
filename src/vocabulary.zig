//! The closed lists of the API. The SDK's tests compare every list with the API's shared vocabulary fixture, so a
//! new value fails the suite until it is listed here.

const std = @import("std");

/// The API every client talks to unless `Options.base_url` says otherwise.
pub const default_base_url = "https://api.email-validation.org";
/// The same API with EU data residency (addresses are validated and stored in the EU).
pub const eu_base_url = "https://api-eu.email-validation.org";
/// `<reason>@sandbox.email-validation.org` answers that reason, free of charge.
pub const sandbox_domain = "sandbox.email-validation.org";
/// How far a webhook timestamp may be from now (300 s).
pub const default_webhook_tolerance: std.Io.Duration = .fromSeconds(300);

/// The five public statuses.
pub const statuses = [_][]const u8{ "valid", "invalid", "catch_all", "unknown", "disposable" };

/// Named status values (a status is a string, so a new one never fails decoding).
pub const Status = struct {
    pub const valid = "valid";
    pub const invalid = "invalid";
    pub const catch_all = "catch_all";
    pub const unknown = "unknown";
    pub const disposable = "disposable";
};

/// Named action values.
pub const Action = struct {
    pub const send = "send";
    pub const send_with_caution = "send_with_caution";
    pub const remove = "remove";
    pub const retry_later = "retry_later";
};

pub const actions = [_][]const u8{ "send", "send_with_caution", "remove", "retry_later" };

pub const StatusReasons = struct { status: []const u8, reasons: []const []const u8 };

/// The reasons of each status, in the API's order (`unknown` last).
pub const reasons_by_status = [_]StatusReasons{
    .{ .status = "valid", .reasons = &.{ "accepted", "alias", "normalized", "low_engagement", "high_engagement", "trusted_catch_all", "ai_agent", "role_account", "abuse_linked", "suppressed", "trap_pattern", "spamtrap", "complainer" } },
    .{ .status = "invalid", .reasons = &.{ "no_mailbox", "no_inbound_mail", "invalid_syntax", "likely_typo", "no_dns", "mailbox_full", "unroutable", "unspecified" } },
    .{ .status = "catch_all", .reasons = &.{ "catch_all", "role_catch_all", "forwarding_domain" } },
    .{ .status = "disposable", .reasons = &.{"disposable"} },
    .{ .status = "unknown", .reasons = &.{ "server_unavailable", "temporary_error", "greylisted", "anti_spam_block", "timeout", "internal_error" } },
};

/// Every reason, in the API's order.
pub const reasons = blk: {
    var n: usize = 0;
    for (reasons_by_status) |group| n += group.reasons.len;
    var out: [n][]const u8 = undefined;
    var i: usize = 0;
    for (reasons_by_status) |group| {
        for (group.reasons) |reason| {
            out[i] = reason;
            i += 1;
        }
    }
    const final = out;
    break :blk final;
};

pub const ReasonInfo = struct { reason: []const u8, status: []const u8, action: []const u8 };

/// The status and the fixed action of every reason.
pub const reason_info = [_]ReasonInfo{
    .{ .reason = "accepted", .status = "valid", .action = "send" },
    .{ .reason = "alias", .status = "valid", .action = "send" },
    .{ .reason = "normalized", .status = "valid", .action = "send" },
    .{ .reason = "low_engagement", .status = "valid", .action = "send_with_caution" },
    .{ .reason = "high_engagement", .status = "valid", .action = "send" },
    .{ .reason = "trusted_catch_all", .status = "valid", .action = "send" },
    .{ .reason = "ai_agent", .status = "valid", .action = "send_with_caution" },
    .{ .reason = "role_account", .status = "valid", .action = "send_with_caution" },
    .{ .reason = "abuse_linked", .status = "valid", .action = "remove" },
    .{ .reason = "suppressed", .status = "valid", .action = "remove" },
    .{ .reason = "trap_pattern", .status = "valid", .action = "remove" },
    .{ .reason = "spamtrap", .status = "valid", .action = "remove" },
    .{ .reason = "complainer", .status = "valid", .action = "remove" },
    .{ .reason = "no_mailbox", .status = "invalid", .action = "remove" },
    .{ .reason = "no_inbound_mail", .status = "invalid", .action = "remove" },
    .{ .reason = "invalid_syntax", .status = "invalid", .action = "remove" },
    .{ .reason = "likely_typo", .status = "invalid", .action = "remove" },
    .{ .reason = "no_dns", .status = "invalid", .action = "remove" },
    .{ .reason = "mailbox_full", .status = "invalid", .action = "remove" },
    .{ .reason = "unroutable", .status = "invalid", .action = "remove" },
    .{ .reason = "unspecified", .status = "invalid", .action = "remove" },
    .{ .reason = "catch_all", .status = "catch_all", .action = "send_with_caution" },
    .{ .reason = "role_catch_all", .status = "catch_all", .action = "send_with_caution" },
    .{ .reason = "forwarding_domain", .status = "catch_all", .action = "send_with_caution" },
    .{ .reason = "disposable", .status = "disposable", .action = "remove" },
    .{ .reason = "server_unavailable", .status = "unknown", .action = "retry_later" },
    .{ .reason = "temporary_error", .status = "unknown", .action = "retry_later" },
    .{ .reason = "greylisted", .status = "unknown", .action = "retry_later" },
    .{ .reason = "anti_spam_block", .status = "unknown", .action = "retry_later" },
    .{ .reason = "timeout", .status = "unknown", .action = "retry_later" },
    .{ .reason = "internal_error", .status = "unknown", .action = "retry_later" },
};

pub const smtp_providers = [_][]const u8{ "google", "microsoft", "yahoo", "apple", "zoho", "proton", "fastmail", "gmx", "yandex", "mailru", "amazon", "mimecast", "proofpoint", "barracuda", "other" };

pub const bulk_job_statuses = [_][]const u8{ "analyzing", "ready", "queued", "running", "cancelling", "finalizing", "completed", "failed", "cancelled", "expired" };
pub const terminal_bulk_job_statuses = [_][]const u8{ "completed", "failed", "cancelled", "expired" };

pub const BulkJobErrorCode = struct { code: []const u8, job_status: []const u8 };

/// Why a job `failed`, or why it waits in `ready`.
pub const bulk_job_error_codes = [_]BulkJobErrorCode{
    .{ .code = "invalid_csv", .job_status = "failed" },
    .{ .code = "too_many_rows", .job_status = "failed" },
    .{ .code = "empty_file", .job_status = "failed" },
    .{ .code = "email_column_not_found", .job_status = "failed" },
    .{ .code = "upload_missing", .job_status = "failed" },
    .{ .code = "pipeline_mismatch", .job_status = "failed" },
    .{ .code = "missing_results", .job_status = "failed" },
    .{ .code = "internal_error", .job_status = "failed" },
    .{ .code = "insufficient_credits", .job_status = "ready" },
    .{ .code = "upstream_capacity", .job_status = "ready" },
    .{ .code = "account_suspended", .job_status = "ready" },
    .{ .code = "billing_hold", .job_status = "ready" },
    .{ .code = "invalid_key", .job_status = "ready" },
    .{ .code = "forbidden_scope", .job_status = "ready" },
    .{ .code = "key_daily_cap", .job_status = "ready" },
    .{ .code = "upload_expired", .job_status = "ready" },
};

/// The error kinds, one per Zig error in `Error`.
pub const Kind = enum {
    email_validation,
    invalid_request,
    authentication,
    insufficient_credits,
    permission_denied,
    not_found,
    conflict,
    rate_limit,
    service_unavailable,
    server,
    connection,

    /// The canonical kind name used by the shared fixtures, e.g. `RateLimitError`.
    pub fn canonicalName(kind: Kind) []const u8 {
        return switch (kind) {
            .email_validation => "EmailValidationError",
            .invalid_request => "InvalidRequestError",
            .authentication => "AuthenticationError",
            .insufficient_credits => "InsufficientCreditsError",
            .permission_denied => "PermissionDeniedError",
            .not_found => "NotFoundError",
            .conflict => "ConflictError",
            .rate_limit => "RateLimitError",
            .service_unavailable => "ServiceUnavailableError",
            .server => "ServerError",
            .connection => "ConnectionError",
        };
    }

    /// The kind of a non-2xx HTTP status.
    pub fn fromStatus(status: u16) Kind {
        return switch (status) {
            401 => .authentication,
            402 => .insufficient_credits,
            403 => .permission_denied,
            404 => .not_found,
            409 => .conflict,
            429 => .rate_limit,
            503 => .service_unavailable,
            400, 405...408, 410...428, 430...499 => .invalid_request,
            else => .server,
        };
    }
};

pub const ErrorCode = struct { code: []const u8, http_status: u16, kind: Kind, auto_retry: bool };

/// The API's error codes, in order, with the HTTP status, the kind and whether the client retries by itself.
pub const error_codes = [_]ErrorCode{
    .{ .code = "invalid_request", .http_status = 400, .kind = .invalid_request, .auto_retry = false },
    .{ .code = "unauthorized", .http_status = 401, .kind = .authentication, .auto_retry = false },
    .{ .code = "insufficient_credits", .http_status = 402, .kind = .insufficient_credits, .auto_retry = false },
    .{ .code = "forbidden", .http_status = 403, .kind = .permission_denied, .auto_retry = false },
    .{ .code = "forbidden_origin", .http_status = 403, .kind = .permission_denied, .auto_retry = false },
    .{ .code = "not_found", .http_status = 404, .kind = .not_found, .auto_retry = false },
    .{ .code = "conflict", .http_status = 409, .kind = .conflict, .auto_retry = false },
    .{ .code = "length_required", .http_status = 411, .kind = .invalid_request, .auto_retry = false },
    .{ .code = "payload_too_large", .http_status = 413, .kind = .invalid_request, .auto_retry = false },
    .{ .code = "rate_limited", .http_status = 429, .kind = .rate_limit, .auto_retry = true },
    .{ .code = "abuse_throttled", .http_status = 429, .kind = .rate_limit, .auto_retry = true },
    .{ .code = "key_daily_cap", .http_status = 429, .kind = .rate_limit, .auto_retry = false },
    .{ .code = "internal_error", .http_status = 500, .kind = .server, .auto_retry = false },
    .{ .code = "service_unavailable", .http_status = 503, .kind = .service_unavailable, .auto_retry = true },
    .{ .code = "upstream_capacity", .http_status = 503, .kind = .service_unavailable, .auto_retry = true },
};

/// Codes the client sets itself.
pub const client_error_codes = [_][]const u8{ "connection_error", "timeout", "unexpected_response", "aborted" };

pub const webhook_events = [_][]const u8{ "bulk.completed", "bulk.failed", "credits.low", "credits.expiring", "webhook.test" };

/// The values `ResultsOptions.filter` takes: `all` or one of the five statuses.
pub const bulk_results_filters = [_][]const u8{ "all", "valid", "invalid", "catch_all", "unknown", "disposable" };

pub fn contains(list: []const []const u8, value: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, value)) return true;
    }
    return false;
}

/// Whether `value` is one of the five statuses.
pub fn isStatus(value: []const u8) bool {
    return contains(&statuses, value);
}

/// Whether `value` is a known reason.
pub fn isReason(value: []const u8) bool {
    return contains(&reasons, value);
}

/// Whether `value` is a terminal bulk job status.
pub fn isTerminalBulkJobStatus(value: []const u8) bool {
    return contains(&terminal_bulk_job_statuses, value);
}

/// The fixed action of a known reason, or null.
pub fn actionOf(reason: []const u8) ?[]const u8 {
    for (reason_info) |info| {
        if (std.mem.eql(u8, info.reason, reason)) return info.action;
    }
    return null;
}

/// Writes `<reason>@sandbox.email-validation.org` into `buf`.
pub fn sandboxAddress(buf: []u8, reason: []const u8) error{NoSpaceLeft}![]u8 {
    return std.fmt.bufPrint(buf, "{s}@" ++ sandbox_domain, .{reason});
}

/// The error code entry of an API code, or null.
pub fn errorCode(code: []const u8) ?ErrorCode {
    for (error_codes) |entry| {
        if (std.mem.eql(u8, entry.code, code)) return entry;
    }
    return null;
}

test "kind from status" {
    try std.testing.expectEqual(Kind.invalid_request, Kind.fromStatus(400));
    try std.testing.expectEqual(Kind.invalid_request, Kind.fromStatus(411));
    try std.testing.expectEqual(Kind.invalid_request, Kind.fromStatus(416));
    try std.testing.expectEqual(Kind.server, Kind.fromStatus(302));
    try std.testing.expectEqual(Kind.server, Kind.fromStatus(502));
    try std.testing.expectEqual(Kind.rate_limit, Kind.fromStatus(429));
    try std.testing.expectEqual(@as(usize, 31), reasons.len);
}
