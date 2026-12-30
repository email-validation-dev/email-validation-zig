# email-validation.org Zig SDK

Official Zig client for the [email-validation.org](https://email-validation.org) API: validate single addresses, read
credits, usage and service status, run bulk jobs (upload, wait, results, download with resume) and verify webhook
signatures. Standard library only (`std.http.Client`, `std.json`, `std.crypto`); no dependencies. Needs Zig 0.17;
tested on Zig 0.17.1 (macOS, arm64).

Documentation: https://email-validation.org/docs/

## Install

Add it to your `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/email-validation-dev/email-validation-zig#v1.0.0
```

Then import the module in `build.zig`:

```text
const ev = b.dependency("email_validation", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("email_validation", ev.module("email_validation"));
```

## Quick start

```zig
const std = @import("std");
const ev = @import("email_validation");

pub fn main(init: std.process.Init) !void {
    const key = init.environ_map.get("EV_API_KEY") orelse return error.MissingApiKey;
    var client = try ev.Client.init(init.gpa, init.io, .{ .api_key = key });
    defer client.deinit();

    const result = try client.validate("accepted@sandbox.email-validation.org", .{});
    defer result.deinit();
    std.debug.print("{s} {s} {s}\n", .{ result.value.status, result.value.reason, result.value.action });
}
```

Every result has one of five statuses: `valid`, `invalid`, `catch_all`, `unknown` and `disposable`. Addresses at
`sandbox.email-validation.org` answer the reason before the `@` and cost nothing.

The client takes an allocator and an `std.Io`. Every result is an `ev.Owned(T)`: read `.value`, then call `deinit`.

## Client options

```zig
fn configure(gpa: std.mem.Allocator, io: std.Io, key: []const u8) !ev.Client {
    return ev.Client.init(gpa, io, .{
        .api_key = key,
        .base_url = ev.eu_base_url, // EU data residency; default ev.default_base_url
        .timeout = .fromSeconds(30), // per attempt
        .max_retries = 2,
        .max_retry_wait = .fromSeconds(10),
    });
}
```

- `api_key` (required): visible ASCII characters only (no whitespace). A bad key, base URL or timeout is `error.InvalidArgument`.
- `base_url`: `https://` only (plain `http://` only to `localhost`, `127.0.0.1` or `[::1]`). `ev.eu_base_url` is
  the same API with data validated and stored in the EU.
- `timeout` (30 s): for JSON calls it bounds the whole attempt; for transfers (file uploads, results, downloads) it
  is an idle timeout, so a slow transfer that keeps moving is never cut.
- `request_timeout`: a field of every call's options that replaces `timeout` for that one call.
- `max_retries` (2) and `max_retry_wait` (10 s): see "Retries, timeouts and cancellation".
- `transport`: your own HTTP stack (see "Bring your own HTTP client").

## Validate an address

```zig
fn validate(client: *ev.Client) !void {
    var diag: ev.Diagnostics = .{};
    const result = try client.validate("accepted@sandbox.email-validation.org", .{
        .timeout = 10, // seconds the service may spend (5 to 15)
        .fresh = false, // true skips a result reused from an earlier check
        .diagnostics = &diag,
    });
    defer result.deinit();
    if (std.mem.eql(u8, result.value.action, ev.Action.remove)) std.debug.print("drop it\n", .{});
    if (result.value.did_you_mean) |suggestion| std.debug.print("did you mean {s}?\n", .{suggestion});
}
```

The address always travels in a POST body, never in a URL. A status, reason or provider newer than this SDK arrives
as its raw string.

## Credits, usage and status

```zig
fn account(client: *ev.Client) !void {
    const credits = try client.credits(.{});
    defer credits.deinit();
    std.debug.print("balance {d}\n", .{credits.value.balance});

    const usage = try client.usage(.{ .from = "2026-11-01", .to = "2026-11-30", .group_by = .key });
    defer usage.deinit();
    switch (usage.value.items) {
        .key => |keys| for (keys) |k| std.debug.print("{s}: {d}\n", .{ k.key_id, k.credits_used }),
        .day, .other => {},
    }

    const status = try client.status(.{});
    defer status.deinit();
    std.debug.print("api {s}\n", .{status.value.components.api});
}
```

## Bulk jobs

```zig
fn reviewList(client: *ev.Client) !void {
    const bulk = client.bulk();
    // a list (JSON), or .{ .data = csv_text }, .{ .file_path = "list.csv" }, .{ .reader = &reader }
    const created = try bulk.create(.{ .emails = &.{
        "accepted@sandbox.email-validation.org",
        "no_mailbox@sandbox.email-validation.org",
    } }, .{ .start = false });
    defer created.deinit();
    const id = created.value.id;

    // start = false: the job is analyzed first, and a start before it is ready answers 409. Poll until it is ready.
    var draft = try bulk.get(id, .{});
    defer draft.deinit();
    var polls: u32 = 0; // 120 polls 5 s apart: a 10-minute deadline
    while (std.mem.eql(u8, draft.value.status, "analyzing") and polls < 120) : (polls += 1) {
        try client.io.sleep(.fromSeconds(5), .awake);
        const next = try bulk.get(id, .{});
        draft.deinit();
        draft = next;
    }
    // still analyzing at the deadline, or failed
    if (!std.mem.eql(u8, draft.value.status, "ready")) return error.NotReady;

    std.debug.print("{s}: {?d} addresses to check\n", .{ id, draft.value.unique_emails });
}
```

Stop here and look at the number: nothing has started, and nothing is charged yet. Starting a list of your own spends
credits, at most one for each address counted. To start it, use the id printed above:

```zig
fn startList(gpa: std.mem.Allocator, client: *ev.Client) !void {
    const bulk = client.bulk();
    const id = "job_3Fv8QpL2xM7nC1rT9kW4yB"; // the id printed above
    const started = try bulk.start(id, .{});
    started.deinit();
    const job = try bulk.wait(id, .{ .interval = .fromSeconds(5), .timeout = .fromSeconds(600) });
    defer job.deinit();
    if (!std.mem.eql(u8, job.value.status, "completed")) return;

    const csv = try bulk.results(gpa, id, .{ .filter = .{ .statuses = &.{ "valid", "catch_all" } } });
    defer gpa.free(csv);

    var stream = try bulk.resultsStream(id, .{});
    defer stream.close();
    var buf: [64 * 1024]u8 = undefined;
    while (try stream.read(&buf) != 0) {}

    const part = try bulk.results(gpa, id, .{ .range = "bytes=0-1048575" });
    defer gpa.free(part);

    _ = try bulk.download(id, "results.csv", .{});
}
```

- `create` takes exactly one input: a list of addresses (sent as JSON), file content (`.data`, sent as is), a file
  path, or a reader (read once, then sent with its length). `.content_type` is `.text_csv` (default) or `.text_plain`.
- `wait` polls every `interval` (default 5 s, at least 1 s) until the job ends, or until it waits in `ready` with an
  `error_code`; past `timeout` it fails with `error.Connection` (code `timeout`). Check `status` before downloading.
- `results` returns the CSV byte for byte; `resultsStream` reads it piece by piece. A `range` is answered `206` only
  for filter `all` (or `valid`, `invalid` or `unknown` alone with `escape_formulas = false`) and the original
  columns; for any other shape the API sends the whole file, which the SDK refuses (`error.InvalidRequest`) without
  reading it.
- `download` writes into `<path>.<job_id>.<shape>.part` (the shape names the filter, the columns and the formula
  escaping), then moves it onto `path`. With `resume` (default true) a later call continues only that partial file,
  never the file at `path`. A file at `path` is replaced only when the download is complete, keeps its permission
  bits, and a symbolic link at `path` is followed; a directory, FIFO or device at `path` is `error.NotAFile` before
  any request. If a call fails because the partial download does not match the result file, call again with
  `.resume = false`. The partial file is never opened through a link: a symbolic link or other non-file at its name
  is `error.NotAFile` before any request, and only your own partial file with one name is continued (any other is
  replaced). A new partial file is readable only by its owner (`0600`), and so is a new file at `path`; one replaced
  during the download is `error.PartialFileReplaced`. On Windows there is no owner check and files get default
  permissions. Leftover `*.part` files beside `path` can be deleted. Run one download per path at a time.

## Handle errors

```zig
fn handle(client: *ev.Client) !void {
    var diag: ev.Diagnostics = .{};
    const result = client.validate("accepted@sandbox.email-validation.org", .{ .diagnostics = &diag }) catch |err| switch (err) {
        error.InsufficientCredits => return std.debug.print("buy credits\n", .{}),
        error.RateLimit => {
            if (std.mem.eql(u8, diag.code, "key_daily_cap"))
                return std.debug.print("the key's daily cap is used: wait until 00:00 UTC or raise it\n", .{});
            if (diag.retry_after) |seconds| return std.debug.print("retry in {d} s\n", .{seconds});
            return std.debug.print("no Retry-After: wait a few seconds, then retry\n", .{});
        },
        error.Connection => return std.debug.print("{s}\n", .{diag.code}), // connection_error or timeout
        else => {
            std.debug.print("{f}\n", .{diag}); // kind, status, code, request id, message
            return err;
        },
    };
    defer result.deinit();
}
```

Every call fails with one error per kind: `EmailValidation` (a 2xx answer that is not JSON), `InvalidRequest`,
`Authentication`, `InsufficientCredits`, `PermissionDenied`, `NotFound`, `Conflict`, `RateLimit`,
`ServiceUnavailable`, `Server` and `Connection`, plus `InvalidArgument` (refused before any request), `OutOfMemory`
and `Canceled`. Pass `.diagnostics = &diag` to get `kind`, `status` (0 when no answer arrived), `code`, `message()`,
`requestId()` and `retry_after`. Branch on the error or on `diag.code`, never on the message.

## Retries, timeouts and cancellation

- A `429` or `503` answer of the API (never charged) is retried for every method, up to `max_retries` times, after the
  `Retry-After` wait (seconds or an HTTP date) or a short backoff (0.25 to 8 s with jitter). A wait longer than
  `max_retry_wait` is not taken: the error is returned. `key_daily_cap` is never retried (it resets the next day).
- A `429` or `503` of something in between (a proxy, a gateway) does not say whether the API got the request: after it
  only a read, and a list with its `Idempotency-Key`, are sent again. A check sent twice could be charged twice.
  Starting a list again yourself is safe: a list that has begun is returned as it is and charged once, so do not cancel
  it because of such an answer.
- Results are taken only from an answer that says `text/csv`. A web page in its place (a company proxy, the sign-in page
  of a hotel network) is an error that names the status and the type, and an older results file stays as it was. If you
  put an HTTP client of your own into the SDK, it has to pass the answer's `Content-Type` on: without it, results are
  refused.
- A network failure or timeout is retried only for GET and `bulk.create`. A validation, bulk start or cancel that got
  no answer may already have been charged or applied, so it is never sent again.
- `bulk.create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list whose answer was lost is
  sent again and still makes one job, charged once. That key is random and ends with the call. **If your program may
  run twice** (a cron job, a queue, a restart), pass your own `idempotency_key`, the same for the same list, such as
  the SHA-256 of the file: within 24 hours the API answers with the first job, also when that one failed or was
  canceled. The API does not compare the content: another list of the same size under the same key gets the first job.
  The same key with another size, type or option is `error.Conflict`. A conflict with a `Retry-After` means the first
  upload is still being stored: look for its job before you send the list without that key.
- When a `bulk.create` still ends in a `timeout`, a `connection_error` or a cancellation, the job may exist anyway.
  Call it again with the same key of your own. Without one, look under Bulk lists in the dashboard (`/app/bulk/`, where
  an API job is an "Untitled list" with its upload time) before creating it again. A webhook cannot tell you:
  `bulk.completed` and `bulk.failed` go only to the endpoint passed as `webhook_endpoint_id`, and only when the job
  ends.
- `timeout` bounds each attempt: JSON calls as a whole, transfers by idleness (an upload also gets a drain allowance
  of up to 4 MiB at 128 KiB/s, while the last bytes leave the send buffer). The validate `timeout` (5 to 15 s) is the
  time the service may spend; keep the client timeout a few seconds above it.
- Cancellation is Zig's own: run a call in a task (`io.concurrent` or `io.async`) and cancel its future. The call stops
  at once with `error.Canceled` (diagnostics code `aborted`), during a request or a wait, and is never retried. Each
  attempt runs as a concurrent task of your `Io` so that it can be bounded; with an `Io` that has no concurrency the
  attempt runs inline and only your transport's own limits apply (the built-in transport has none, so use an `Io`
  with concurrency, such as the one `std.process.Init` gives `main`).

## Verify webhooks

```zig
fn onDelivery(gpa: std.mem.Allocator, io: std.Io, body: []const u8, headers: []const ev.Header, secret: []const u8) !void {
    var why: ev.WebhookFailure = undefined;
    const event = ev.verifyWebhook(gpa, io, body, .{ .pairs = headers }, secret, .{ .failure = &why }) catch |err| switch (err) {
        error.WebhookVerification => return std.debug.print("refused: {s}\n", .{why.message()}),
        else => return err,
    };
    defer event.deinit();
    std.debug.print("{s}\n", .{event.type orelse "?"});
}
```

Pass the raw body exactly as received. Headers can be name/value pairs (`.pairs`), name to values lists (`.lists`), a
string map (`.map`) or the head of a request read by `std.http.Server` (`.iterator`); names match in any case. The
timestamp must be within `tolerance` (default `ev.default_webhook_tolerance`, 300 s) of now. Retries reuse the
`webhook-id` header: deduplicate on it, answer with a 2xx quickly, and expect `webhook.test` events from "Send test"
in the dashboard. `ev.signWebhook` signs a payload for your own tests.

## Constants

`ev.statuses`, `ev.reasons`, `ev.reasons_by_status`, `ev.reason_info`, `ev.actions`, `ev.smtp_providers`,
`ev.bulk_job_statuses`, `ev.terminal_bulk_job_statuses`, `ev.bulk_job_error_codes`, `ev.error_codes`,
`ev.webhook_events`, `ev.default_base_url`, `ev.eu_base_url`, `ev.sandbox_domain`, `ev.default_webhook_tolerance`,
`ev.sdk_version`, the named values `ev.Status` and `ev.Action`, and `ev.isStatus`, `ev.isReason`, `ev.actionOf` and
`ev.sandboxAddress`.

## Bring your own HTTP client

```zig
const MyTransport = struct {
    fn send(context: *anyopaque, io: std.Io, request: *const ev.Request) ev.SendError!ev.Response {
        _ = context;
        _ = io;
        _ = request;
        return error.ConnectionFailed; // send request.method to request.url with request.headers and request.body
    }
};

fn custom(gpa: std.mem.Allocator, io: std.Io, key: []const u8, state: *anyopaque) !ev.Client {
    return ev.Client.init(gpa, io, .{
        .api_key = key,
        .transport = .{ .context = state, .sendFn = MyTransport.send },
    });
}
```

A transport performs one attempt: it returns the status, the headers and a body reader (`ev.Body`), or
`error.Timeout`, `error.ConnectionFailed` or `error.Canceled`. Use `io` for its waits, so the client can cancel an
attempt that runs over its bound. It must send every non-GET request on a fresh connection that is never reused,
never retry by itself, never follow redirects, and close a connection whose answer it did not read to the end. Report
upload progress with `request.progress.?.report()` as the body goes out. The built-in `ev.HttpTransport` is
`std.http.Client` with a fresh connection per request and redirects returned, not followed.

## Privacy

The key is sent only in the `Authorization` header, never in a URL. Printing the client (with `{f}` or `{any}`), its
options, a request or diagnostics with `{f}` never shows the key, a request body or a checked address. The SDK writes nothing to stdout or stderr and
has no telemetry.

## Licence

MIT, see `LICENSE`.
