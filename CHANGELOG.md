# Changelog

All notable changes to the Zig SDK (the package `email_validation`). The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the SDK uses [Semantic Versioning](https://semver.org/):
a new vocabulary value, option or operation is a minor release; a removed or renamed public symbol is a major one.
The SDK targets API v1 (`/v1/…`).

## [1.0.1] - 2026-12-31

### Security

- Security fixes. Please update to 1.0.1.

## [1.0.0] - 2026-12-30

First release, with the same behavior as the other official SDKs for retries, timeouts, errors, bulk transfers and
webhooks. Standard library only; needs Zig 0.17 (tested on 0.17.1).

### Added

- `ev.Client` with `validate`, `credits`, `usage` and `status`, built from an allocator, an `std.Io` and `ev.Options`.
- `client.bulk()` with `create` (a list as JSON, file content, a file path or a reader), `get`, `start`, `cancel`,
  `wait`, `results` (the whole body, or one part with `range`), `resultsStream` and `download`.
- `bulk.download` writes into a partial file beside the path, named after the job and the shape of the request (its
  filter, columns and formula escaping), and moves it onto the path when complete. Resume continues only that job's
  own partial file of the same shape.
- A file at the path is never read or appended to, is replaced only when the download is complete, and is left as it
  was if the call fails. It keeps its permission bits, a symbolic link at the path is followed (its target is
  replaced), and a directory, FIFO or device at the path is `error.NotAFile` before any request.
- Models with the API's field names and order (`ValidationResult`, `Credits`, `UsageResponse`, `BulkJob`,
  `ServiceStatus`), each returned as `ev.Owned(T)`. Unknown values are kept as raw strings, and unknown statuses in
  `counts` are kept and encoded again.
- One Zig error per kind (`InvalidRequest`, `Authentication`, `InsufficientCredits`, `PermissionDenied`, `NotFound`,
  `Conflict`, `RateLimit`, `ServiceUnavailable`, `Server`, `Connection`, `EmailValidation`), with the details in
  `ev.Diagnostics`: kind, status, code, message, request id and `Retry-After`.
- Retries of our `429` and `503` answers for every method, and of network failures for GET and `bulk.create` only, with
  `Retry-After` and a jittered backoff, up to `max_retries` and `max_retry_wait`.
- `bulk.create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list sent again after a lost
  answer makes one job and is charged once. It is also retried after a `409` with `Retry-After` (the first upload is
  still being stored). `idempotency_key` sets your own key, for a program that may run twice.
- Timeouts per attempt: a hard bound for JSON calls and an idle bound for transfers, with the drain allowance for
  uploads; `request_timeout` for one call. Cancelling the task a call runs in gives `error.Canceled`.
- The client keeps the key only inside its `Authorization` value, which printing the client with `{f}` or `{any}`
  never shows.
- `ev.verifyWebhook` and `ev.signWebhook` (Standard Webhooks, HMAC-SHA256 compared in constant time) with header pairs,
  lists, a string map or an `std.http.Server` request head.
- The built-in transport on `std.http.Client`: a fresh connection for every request, so nothing is ever resent,
  redirects returned and not followed, and no compression. A body that ends before its `Content-Length` fails with
  `connection_error`, never as a complete answer or file. A transport of your own plugs in through `ev.Transport`.
