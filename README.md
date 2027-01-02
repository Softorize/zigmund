# Zigmund

**A high-performance, type-safe web framework for Zig -- inspired by FastAPI.**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17-f7a41d.svg)](https://ziglang.org)
[![FastAPI Parity: 118/118](https://img.shields.io/badge/FastAPI_Parity-118%2F118-brightgreen.svg)](#project-status)

Zigmund brings the developer experience of FastAPI to the Zig ecosystem: declarative parameter extraction, automatic OpenAPI generation, compile-time dependency injection, and a batteries-included middleware stack -- all with the performance and safety guarantees of native Zig.

---

## Feature Highlights

| Feature | Description |
|---|---|
| **Comptime Dependency Injection** | `Depends` and `Security` markers resolved at compile time -- no runtime reflection, no overhead |
| **Type-safe Parameters** | Extract `Query`, `Path`, `Header`, `Cookie`, `Body`, `Form`, and `File` parameters with full type validation |
| **Auto OpenAPI 3.1** | Schema generation from handler signatures with built-in Swagger UI and ReDoc endpoints |
| **WebSocket Support** | First-class WebSocket handlers with the same routing and middleware pipeline |
| **Built-in Middleware** | CORS, rate limiting, CSRF protection, gzip/zlib compression, sessions, and request timeouts |
| **Security** | API key (query/header/cookie), HTTP Basic/Bearer/Digest, OAuth2 (password, client credentials, implicit, authorization code), OpenID Connect, and JWT validation |
| **In-process TestClient** | Send requests directly to your app in tests -- no socket, no port, deterministic results |
| **Response Model Filtering** | Shape outgoing JSON to match a declared response model, stripping internal fields automatically |
| **Router Composition** | Mount sub-routers with prefix, tags, and shared dependencies -- build large APIs from small, testable pieces |
| **Concurrent `std.Io` Runtime** | One task per connection on Zig 0.17 `std.Io`, admission control, total header/body deadlines, graceful SIGTERM drain, native OpenSSL/TLS |
| **Streaming & SSE** | Real chunked streaming responses, live Server-Sent Events, and streamed static files with bounded memory |
| **Production Observability** | Prometheus histograms with bounded cardinality, W3C trace-context server spans, structured JSON access logs |
| **Secure by Default** | Early-reject CSRF/rate-limit/trusted-host middleware, security-headers middleware (HSTS, CSP, nosniff), header-injection guards, Argon2id password hashing |

---

## Quick Install

Add Zigmund as a dependency using the Zig package manager:

```bash
zig fetch --save=zigmund https://github.com/Softorize/zigmund/archive/refs/heads/main.tar.gz
```

Then wire it into your `build.zig`. The module links libc, OpenSSL and zlib itself, so the import is all you need:

```zig
const zigmund_dep = b.dependency("zigmund", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zigmund", zigmund_dep.module("zigmund"));
```

The OpenSSL and zlib development headers must be installed (`libssl-dev zlib1g-dev` on Debian/Ubuntu, `brew install openssl` on macOS). For a custom OpenSSL location pass `.@"openssl-prefix" = "/path"` in the `b.dependency` options.

Requires **Zig 0.17.0** or later.

---

## Hello World

```zig
const std = @import("std");
const zigmund = @import("zigmund");

fn hello(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .message = "Hello World" });
}

pub fn main(init: std.process.Init) !void {
    var app = try zigmund.App.init(init.gpa, .{
        .title = "My API",
        .version = "0.1.0",
    });
    defer app.deinit();

    try app.get("/", hello, .{});
    // `serve` (default), `routes`, `openapi`, `dev` ... against *your* app.
    try zigmund.cli.run(init, &app);
}
```

```bash
zig build run -- serve --port 8000
# => Listening on http://127.0.0.1:8000
# => GET /          -> 200 {"message":"Hello World"}
# => GET /docs      -> Swagger UI
# => GET /redoc     -> ReDoc
# => GET /openapi.json
```

---

## Feature Showcase

### Path Parameters

Extract typed path segments directly into handler arguments. Invalid types return a `422` automatically.

```zig
fn readItem(
    item_id: zigmund.Path(u32, .{ .alias = "item_id" }),
    allocator: std.mem.Allocator,
) !zigmund.Response {
    return zigmund.Response.json(allocator, .{ .item_id = item_id.value.? });
}
```

### Request Body with Validation

Declare a struct and Zigmund deserializes, validates, and injects it.

```zig
const Item = struct {
    name: []const u8,
    price: f64,
    in_stock: bool = true,
};

fn createItem(
    item: zigmund.Body(Item, .{}),
    allocator: std.mem.Allocator,
) !zigmund.Response {
    return zigmund.Response.json(allocator, .{
        .name = item.value.?.name,
        .price = item.value.?.price,
    });
}
```

### Dependency Injection

Share logic across handlers with zero boilerplate. Dependencies are resolved once per request and cached.

```zig
fn commonParams(req: *zigmund.Request) CommonQueryParams {
    return .{
        .q = req.queryParam("q"),
        .skip = if (req.queryParam("skip")) |s| std.fmt.parseInt(u32, s, 10) catch 0 else 0,
        .limit = if (req.queryParam("limit")) |l| std.fmt.parseInt(u32, l, 10) catch 100 else 100,
    };
}

fn readItems(
    commons: zigmund.Depends(commonParams, .{}),
    allocator: std.mem.Allocator,
) !zigmund.Response {
    const params = commons.value.?;
    return zigmund.Response.json(allocator, .{ .q = params.q, .skip = params.skip });
}
```

### WebSocket

Upgrade any route to a WebSocket with the same routing conventions.

```zig
fn chatHandler(
    conn: *zigmund.runtime.websocket.Connection,
    _: *zigmund.Request,
    _: std.mem.Allocator,
) anyerror!void {
    try conn.sendText("connected");
    while (true) {
        const msg = conn.receiveSmall() catch |err| switch (err) {
            error.ConnectionClosed => return,
            error.Timeout => continue,
            else => return err,
        };
        if (msg.opcode == .text) try conn.sendText(msg.data);
    }
}
```

---

## Performance

Zigmund is built for production workloads where latency matters:

- **Comptime handler analysis** -- parameter extraction, dependency graphs, and OpenAPI schemas are computed during compilation, not at request time.
- **Concurrent connections** -- every connection is its own `std.Io` task, so slow or idle keep-alive clients never block others; `max_connections` bounds total concurrency.
- **Bounded memory** -- streaming responses, streamed static files, capped metric series, session and rate-limit stores with TTL eviction.
- **Native Zig execution** -- no garbage collector, no interpreter overhead. Handlers compile to tight machine code.

---

## Documentation

The `docs/` directory is organized into sections:

| Section | Contents |
|---|---|
| **tutorial/** | Step-by-step guide from Hello World to a complete API |
| **zig-guide/** | Zig language primer for developers coming from Python/Go/Rust |
| **advanced/** | Middleware authoring, custom serialization, deployment patterns |
| **how-to/** | Focused recipes for common tasks |
| **reference/** | API reference for every exported type and function |

---

## CLI

Zigmund ships with a built-in CLI for development and introspection:

```bash
zig build run -- serve          # Start the production server
zig build run -- dev            # Rebuild (zig build) and restart when sources change
zig build run -- routes         # Print the route table
zig build run -- openapi        # Dump the OpenAPI 3.1 JSON to stdout
zig build run -- cloud          # Cloud deployment helpers
```

Additional build commands:

```bash
zig build test                  # Run the full test suite
zig build perf                  # Run performance benchmarks
zig build check                 # Compile without running (type-check)
```

---

## Project Status

Zigmund targets Zig 0.17 and covers 118/118 FastAPI documentation topics with runnable examples (the parity gate checks that every example exists and is not a stub), including:

- All parameter types (query, path, header, cookie, body, form, file)
- Dependency injection with cleanup and scoping
- Full OpenAPI 3.1 schema generation with Swagger UI and ReDoc
- Security schemes (API key, HTTP auth, OAuth2, OpenID Connect, JWT)
- Middleware pipeline (CORS, rate limiting, CSRF, compression, sessions, timeouts, HTTPS redirect, trusted hosts)
- WebSocket handlers with security
- Response model filtering and computed fields
- In-process test client with cookie persistence and WebSocket sessions
- Background tasks, content negotiation, API versioning, health checks
- Structured validation errors and RFC 9457 Problem Details

Scope notes: SQL and GraphQL integrations are adapters (bring your own driver/executor), HTTP/2 is terminated at your load balancer or reverse proxy (Zigmund speaks HTTP/1.1 with ALPN), and the job queue and caches are in-process (use an external broker/Redis for multi-instance fan-out).

---

## Enterprise Features

```zig
// Secure defaults in a few lines
try app.addMiddleware(zigmund.securityHeadersMw(alloc, .{ .content_security_policy = "default-src 'self'" }));
try app.addMiddleware(zigmund.trustedHostMw(alloc, .{ .allowed_hosts = &.{"api.example.com"} }));
try app.addMiddleware(zigmund.rateLimitMw(alloc, .{ .max_requests = 100, .window_seconds = 60 }));
try app.addMiddleware(zigmund.csrfMw(.{}));

// Passwords
const stored = try zigmund.password.hash(alloc, plaintext, .{});
try zigmund.password.verify(alloc, stored, attempt);

// Live Server-Sent Events (chunked, flushed per event)
return zigmund.Response.eventStreamLive(alloc, Ticker, ticker_ctx);
```

| Concern | What you get |
|---|---|
| Graceful shutdown | SIGINT/SIGTERM stop accepting, `/health/ready` returns 503, in-flight requests drain within `shutdown_grace_period_ms` |
| DoS hardening | Total header/body deadlines, `max_connections` admission (503 + Retry-After), smuggling guard (CL+TE rejected), bounded stores |
| Proxies | `Forwarded`/`X-Forwarded-*` ignored unless `trusted_proxy_headers`; right-most untrusted hop with `trusted_proxy_cidrs` |
| Metrics | `zigmund_http_request_duration_seconds` histogram, route-template labels, `<unmatched>` bucket, series cap |
| Tracing | W3C `traceparent` continued or started per request, server span id, `traceresponse` header, `traceparent_out` for downstream calls |
| HTTP semantics | 405 + `Allow`, automatic HEAD and OPTIONS, percent-decoded path params, enum parameters, duplicate-`Host`/`Content-Length` rejection |
| Validation | Pydantic-style 422s: every error at once with nested `loc` (`["body","lines",0,"qty"]`), unknown fields ignored or `zigmund_forbid_extra` |
| OpenAPI | Nested bodies, arrays of objects, enums and nullable (`anyOf [T, null]`) for request bodies and response models |
| Deadlines | `timeoutMw` runs handlers under a cancelable `std.Io` task and returns 504 on expiry; health checks run concurrently with per-check timeouts |
| Idempotency | `idempotencyMw`: `Idempotency-Key` replay, payload-mismatch 422, in-flight 409 |
| Caching | `etagMw` (automatic weak ETags + 304), `zigmund.TtlCache` |
| Config | `zigmund.loadConfig(T, arena, .{ .prefix = "APP_" })`: typed env binding, nested structs, lists, `*_FILE` secrets |
| Outbound calls | `zigmund.HttpClient`: deadlines, retries with backoff for idempotent methods, `traceparent`/`x-request-id` propagation |
| Background work | `zigmund.JobQueue`: worker pool, bounded queue, retries with backoff, drain on shutdown |
| Pagination | `zigmund.pagination.params/response`: validated limit/offset, envelope, RFC 8288 `Link`, `X-Total-Count` |
| TLS | OpenSSL with ALPN, TLS 1.3 ciphersuites, renegotiation and compression disabled, mTLS |
| SSO / identity providers | `zigmund.jwt`: RS256/PS256/ES256/ES384/EdDSA verification, JWKS caching with key-rotation refresh, OIDC discovery, `JwtBearer` mapping `scope`/`scp` and `roles` claims |
| Authorization | `zigmund.authz.policy(fn)`, `requireAnyRole`, `allOf`/`anyOf`: 403 + `http_forbidden` audit event |
| Multi-replica state | `zigmund.KvStore` with `zigmund.redis.RedisStore`: shared rate limits and idempotency keys across instances |
| Resilience | `HttpClient` circuit breaker (`error.CircuitOpen`) and bulkhead (`max_concurrent`) |
| OpenTelemetry | `zigmund.otlp.Exporter`: batched OTLP/HTTP trace export with parent links and HTTP semantic conventions |
| Logs | `zigmund.log.request(req)`: JSON lines with request/trace/span ids, level filter, secret-field redaction |
| Runtime metrics | Connections, in-flight requests, process start time, peak RSS (and open fds on Linux) on `/metrics`; `zigmund.info.handler` for `/info` |
| API lifecycle | `.deprecation = .{ .since_unix, .sunset_unix, .link }`: RFC 9745 `Deprecation`, RFC 8594 `Sunset`, OpenAPI `deprecated` |
| Keyset pagination | `zigmund.pagination.cursorParams/cursorResponse` with HMAC-signed opaque cursors and key rotation |
| Key rotation | `VerifiedHS256Bearer.previous_secrets`, cursor `previous_signing_keys` |
| Scheduling | `zigmund.Scheduler`: intervals and 5-field cron (UTC); with a shared store only one replica runs each tick |
| Scaffolding | `zigmund new <name>`: service with health, metrics, `/info`, config, test, Dockerfile and CI |

---

## License

MIT -- see [LICENSE](LICENSE) for details.

Copyright (c) 2026 Softorize.
