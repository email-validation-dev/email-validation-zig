//! The official Zig SDK of the email-validation.org API: validate addresses, read credits, usage and status, run
//! bulk jobs and verify webhooks. Standard library only. Docs: https://email-validation.org/docs/
//!
//! ```
//! var client = try ev.Client.init(gpa, io, .{ .api_key = key });
//! defer client.deinit();
//! const result = try client.validate("accepted@sandbox.email-validation.org", .{});
//! defer result.deinit();
//! ```

const std = @import("std");

const client = @import("client.zig");
const bulk = @import("bulk.zig");
const errors = @import("errors.zig");
const models = @import("models.zig");
const transport = @import("transport.zig");
const vocabulary = @import("vocabulary.zig");
const webhooks = @import("webhooks.zig");

pub const sdk_version = client.sdk_version;
pub const user_agent = client.user_agent;

pub const Client = client.Client;
pub const Options = client.Options;
pub const CallOptions = client.CallOptions;
pub const ValidateOptions = client.ValidateOptions;
pub const UsageOptions = client.UsageOptions;
pub const UsageGroupBy = client.UsageGroupBy;
pub const Sleeper = client.Sleeper;
pub const Clock = client.Clock;

pub const Bulk = bulk.Bulk;
pub const BulkInput = bulk.BulkInput;
pub const ContentType = bulk.ContentType;
pub const Column = bulk.Column;
pub const CreateOptions = bulk.CreateOptions;
pub const Filter = bulk.Filter;
pub const Columns = bulk.Columns;
pub const ResultsOptions = bulk.ResultsOptions;
pub const ResultsStream = bulk.ResultsStream;
pub const WaitOptions = bulk.WaitOptions;
pub const ProgressCallback = bulk.ProgressCallback;
pub const DownloadOptions = bulk.DownloadOptions;
pub const DownloadError = bulk.DownloadError;
pub const validJobId = bulk.validJobId;

pub const Error = errors.Error;
pub const CallError = errors.CallError;
pub const Diagnostics = errors.Diagnostics;
pub const Kind = errors.Kind;
pub const parseRetryAfter = errors.parseRetryAfter;

pub const Owned = models.Owned;
pub const ValidationResult = models.ValidationResult;
pub const Credits = models.Credits;
pub const CreditLot = models.CreditLot;
pub const UsageResponse = models.UsageResponse;
pub const UsageItems = models.UsageItems;
pub const UsageDay = models.UsageDay;
pub const UsageByKey = models.UsageByKey;
pub const UsageTotals = models.UsageTotals;
pub const StatusCounts = models.StatusCounts;
pub const PartialStatusCounts = models.PartialStatusCounts;
pub const BulkJob = models.BulkJob;
pub const ServiceStatus = models.ServiceStatus;
pub const Components = models.Components;
pub const decode = models.decode;
pub const encode = models.encode;

pub const Transport = transport.Transport;
pub const HttpTransport = transport.HttpTransport;
pub const Request = transport.Request;
pub const Response = transport.Response;
pub const Body = transport.Body;
pub const Header = transport.Header;
pub const Method = transport.Method;
pub const Progress = transport.Progress;
pub const SendError = transport.SendError;
pub const ReadError = transport.ReadError;

pub const verifyWebhook = webhooks.verifyWebhook;
pub const signWebhook = webhooks.signWebhook;
pub const WebhookEvent = webhooks.WebhookEvent;
pub const WebhookFailure = webhooks.WebhookFailure;
pub const WebhookHeaders = webhooks.WebhookHeaders;
pub const HeaderValues = webhooks.HeaderValues;
pub const VerifyOptions = webhooks.VerifyOptions;

pub const default_base_url = vocabulary.default_base_url;
pub const eu_base_url = vocabulary.eu_base_url;
pub const sandbox_domain = vocabulary.sandbox_domain;
pub const default_webhook_tolerance = vocabulary.default_webhook_tolerance;
pub const statuses = vocabulary.statuses;
pub const reasons = vocabulary.reasons;
pub const reasons_by_status = vocabulary.reasons_by_status;
pub const reason_info = vocabulary.reason_info;
pub const actions = vocabulary.actions;
pub const smtp_providers = vocabulary.smtp_providers;
pub const bulk_job_statuses = vocabulary.bulk_job_statuses;
pub const terminal_bulk_job_statuses = vocabulary.terminal_bulk_job_statuses;
pub const bulk_job_error_codes = vocabulary.bulk_job_error_codes;
pub const error_codes = vocabulary.error_codes;
pub const client_error_codes = vocabulary.client_error_codes;
pub const webhook_events = vocabulary.webhook_events;
pub const bulk_results_filters = vocabulary.bulk_results_filters;
pub const Status = vocabulary.Status;
pub const Action = vocabulary.Action;
pub const isStatus = vocabulary.isStatus;
pub const isReason = vocabulary.isReason;
pub const isTerminalBulkJobStatus = vocabulary.isTerminalBulkJobStatus;
pub const actionOf = vocabulary.actionOf;
pub const sandboxAddress = vocabulary.sandboxAddress;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Client);
    std.testing.refAllDecls(Bulk);
    std.testing.refAllDecls(ResultsStream);
    std.testing.refAllDecls(HttpTransport);
    _ = client;
    _ = bulk;
    _ = errors;
    _ = models;
    _ = transport;
    _ = vocabulary;
    _ = webhooks;
}
