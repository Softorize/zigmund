# Changelog

All notable changes to Zigmund are documented here, organized by feature area.

---

## Unreleased: enterprise round 2

### Fixes
- HTTPS serving: fix a TLS reader aliasing panic under Zig 0.16 (TLS handshakes worked but requests crashed); add a real HTTPS round-trip test.
- Request deadlines are enforced: `timeoutMw` cancels the handler task and returns 504.
- `depends_on` prerequisites not listed on a route resolve on demand; framework-seeded names (`host`, `client_ip`, ...) no longer shadow user dependencies.
- HTTPS redirect only trusts the proxy-resolved scheme and validates/allowlists the Host.
- Duplicate `Host` and conflicting `Content-Length` headers are rejected (400).
- `dev` rebuilds with `zig build` before restarting and keeps the old server on build failures; fixed a nondeterministic change fingerprint that caused restart loops.
- OpenAPI/docs caches are retired rather than freed while readers may hold them; multipart bodies are parsed once with a part cap; compiled regexes are cached.

### Features
- Pydantic-style body validation (all errors, nested `loc`, `zigmund_forbid_extra`).
- OpenAPI nested/enum/nullable schemas for bodies and response models.
- TLS: ALPN, `ciphersuites`, renegotiation/compression disabled, server cipher preference.
- Concurrent, time-bounded readiness checks (`App.health_check_timeout_ms`).
- `idempotencyMw`, `etagMw`, `zigmund.loadConfig`, `zigmund.HttpClient`, `zigmund.JobQueue`, `zigmund.TtlCache`, `zigmund.pagination`.
- Socket-level load test (64 concurrent keep-alive connections) in `zig build perf`.

## Unreleased: enterprise hardening (Zig 0.16)

### Platform
- Migrate to Zig 0.16 `std.Io` (networking, files, clocks, synchronization, entropy) and the 0.16 build API; CI pinned to 0.16.0.
- New connection runtime: one concurrent task per connection, total header/body deadlines, pipelining, CL+TE smuggling rejection, back-off on fd exhaustion.
- SIGINT/SIGTERM graceful shutdown with readiness draining.
- `zigmund.cli.run(init, &app)`: the CLI (`serve`, `routes`, `openapi`, `dev`, ...) now drives your own app.
- All source-file unit tests now run in `zig build test` (they were previously not referenced by the test root).

### Security
- Request middleware can short-circuit (`req.respondEarly`); CSRF, rate limiting, trusted host, HTTPS redirect and CORS preflight now reject before the handler runs.
- Template auto-escaping is preserved through filters and `~`/`+` concatenation; `tojson` is HTML/script safe; `TemplatesIntegration.render` escapes values (use `.raw` for trusted HTML).
- Header/cookie CR-LF injection guards; cookies default to `SameSite=Lax`.
- Proxy headers are no longer trusted by default; right-most untrusted `X-Forwarded-For` hop with CIDR allowlists.
- Rate limiter keys on the client IP (not raw headers) with TTL/size-capped storage.
- CORS never reflects arbitrary origins with credentials.
- Sessions: bounded store with TTL sweep, atomic validation, `sessionRegenerate`/`sessionDestroy`.
- CSRF: constant-time compare, form-field tokens, no query-string tokens.
- JWT: `exp` required by default, float NumericDate support, 32-byte minimum HS256 key.
- WebSocket upgrades run request middleware; same-origin by default when no allowlist is configured.
- New `securityHeadersMw` (HSTS, nosniff, frame options, referrer policy, COOP/CORP, optional CSP) and `zigmund.password` (Argon2id).
- Static files refuse symlinks escaping the root; validation errors no longer echo raw bodies; request IDs are validated before being reflected.

### HTTP & features
- 405 with `Allow`, automatic HEAD and OPTIONS, percent-decoded path params, enum parameters (also documented in OpenAPI), `400` for malformed targets.
- Real chunked streaming (`Response.streaming`, `Response.fileStream`) and live SSE (`Response.eventStreamLive`, `writeSseEvent`); large static files are streamed.
- Prometheus `zigmund_http_request_duration_seconds` histogram, route-template labels, `<unmatched>` bucket and series cap.
- W3C trace context: server spans, `traceresponse` header, `traceparent_out` for downstream propagation.
- `.get()` / `.getOr()` accessors on parameter markers; Accept-Encoding q-values; background tasks keep running after one fails; TestClient responses no longer borrow freed request memory.

## Documentation

- Rewrite README ([#44](https://github.com/Softorize/zigmund/pull/44))

## Bug Fixes and Quality Improvements

- Fix IPv6 port-stripping bug and eliminate global state in middleware ([#43](https://github.com/Softorize/zigmund/pull/43))
- Fix remaining parity stubs ([#26](https://github.com/Softorize/zigmund/pull/26))
- Fix CI governance ripgrep issue ([#15](https://github.com/Softorize/zigmund/pull/15))
- Fix CI Linux regex opaque type issue ([#14](https://github.com/Softorize/zigmund/pull/14))
- Enable compression via czlib ([#13](https://github.com/Softorize/zigmund/pull/13))
- Fix CSRF test client memory leak ([#12](https://github.com/Softorize/zigmund/pull/12))
- Fix middleware memory leaks ([#10](https://github.com/Softorize/zigmund/pull/10))
- Fix Zig 0.15.2 API compatibility ([#9](https://github.com/Softorize/zigmund/pull/9))

## OpenAPI and Schema

- Add Swagger UI OAuth2 redirect, parameter examples, and schema defaults ([#42](https://github.com/Softorize/zigmund/pull/42))
- Separate input/output OpenAPI schemas ([#36](https://github.com/Softorize/zigmund/pull/36))
- OpenAPI generator cleanup ([#3](https://github.com/Softorize/zigmund/pull/3))

## Response Models

- Add computed response fields ([#41](https://github.com/Softorize/zigmund/pull/41))

## Request Handling

- Add discriminated union body parsing ([#40](https://github.com/Softorize/zigmund/pull/40))
- Add encoder content negotiation ([#35](https://github.com/Softorize/zigmund/pull/35))
- Add extra data type helpers ([#34](https://github.com/Softorize/zigmund/pull/34))
- Add nested model validation ([#33](https://github.com/Softorize/zigmund/pull/33))

## Middleware

- Add trusted host middleware ([#39](https://github.com/Softorize/zigmund/pull/39))
- Add HTTPS redirect middleware ([#37](https://github.com/Softorize/zigmund/pull/37))
- Add timeout middleware ([#30](https://github.com/Softorize/zigmund/pull/30))

## Streaming

- Add JSON Lines streaming support ([#38](https://github.com/Softorize/zigmund/pull/38))

## Observability

- Add correlation ID propagation ([#32](https://github.com/Softorize/zigmund/pull/32))
- Add health check endpoints ([#29](https://github.com/Softorize/zigmund/pull/29))

## API Design

- Add API versioning support ([#31](https://github.com/Softorize/zigmund/pull/31))
- Add RFC 7807 Problem Details error responses ([#28](https://github.com/Softorize/zigmund/pull/28))

## Security

- Add JWT HS256 signing ([#27](https://github.com/Softorize/zigmund/pull/27))

## Parity Examples

- Add reference parity examples ([#25](https://github.com/Softorize/zigmund/pull/25))
- Add how-to parity examples ([#24](https://github.com/Softorize/zigmund/pull/24))
- Add advanced parity examples, batch 2 ([#23](https://github.com/Softorize/zigmund/pull/23))
- Add advanced parity examples, batch 1 ([#22](https://github.com/Softorize/zigmund/pull/22))
- Add tutorial parity stubs ([#21](https://github.com/Softorize/zigmund/pull/21))
- Add tutorial security parity examples ([#20](https://github.com/Softorize/zigmund/pull/20))
- Add tutorial dependency parity examples ([#19](https://github.com/Softorize/zigmund/pull/19))
- Add tutorial body parity examples ([#18](https://github.com/Softorize/zigmund/pull/18))

## Refactoring

- Deduplicate parameter alias logic ([#17](https://github.com/Softorize/zigmund/pull/17))
- Decompose application god file into modules ([#11](https://github.com/Softorize/zigmund/pull/11))

## Enterprise and Hardening

- Add enterprise hardening baseline ([#16](https://github.com/Softorize/zigmund/pull/16))

## Audit and Stability

- Final tracker update ([#8](https://github.com/Softorize/zigmund/pull/8))
- Fix audit findings: items 13, 16, 18, 19, 30 ([#7](https://github.com/Softorize/zigmund/pull/7))
- Fix audit findings: app items 14, 23, 24, 37, 38 ([#6](https://github.com/Softorize/zigmund/pull/6))
- Fix audit findings: items 29, 11, 36, 15, 39, 40, 41, 42 ([#5](https://github.com/Softorize/zigmund/pull/5))
- Fix WebSocket audit items 7, 8, 12, 44 ([#4](https://github.com/Softorize/zigmund/pull/4))
- Fix audit findings, batch 1 ([#2](https://github.com/Softorize/zigmund/pull/2))
- P0 critical fixes from audit ([#1](https://github.com/Softorize/zigmund/pull/1))
