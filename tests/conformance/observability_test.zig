const std = @import("std");
const zigmund = @import("zigmund");

var telemetry_event_count: usize = 0;
var telemetry_last_status: ?std.http.Status = null;
var telemetry_last_latency_us: u64 = 0;
var telemetry_last_path: ?[]u8 = null;
var telemetry_last_request_id: ?[]u8 = null;
var telemetry_last_trace_id: ?[]u8 = null;

fn expectHexId(value: []const u8, len: usize) !void {
    try std.testing.expectEqual(len, value.len);
    for (value) |c| try std.testing.expect(std.ascii.isHex(c));
}
var telemetry_last_span_id: ?[]u8 = null;
var trace_event_count: usize = 0;
var trace_last_trace_context: ?[]u8 = null;
var trace_last_tracestate: ?[]u8 = null;
var trace_last_baggage: ?[]u8 = null;
var trace_last_request_id: ?[]u8 = null;
var trace_last_trace_id: ?[]u8 = null;
var trace_last_span_id: ?[]u8 = null;
var access_log_event_count: usize = 0;
var access_log_last_trace_context: ?[]u8 = null;
var access_log_last_tracestate: ?[]u8 = null;
var access_log_last_baggage: ?[]u8 = null;
var access_log_last_trace_id: ?[]u8 = null;
var access_log_last_span_id: ?[]u8 = null;
var access_log_last_user_agent: ?[]u8 = null;
var access_log_last_scheme: ?[]u8 = null;
var access_log_last_host: ?[]u8 = null;
var metrics_event_count: usize = 0;
var metrics_last_name: ?[]u8 = null;
var metrics_last_path: ?[]u8 = null;
var metrics_last_value: f64 = 0;
var audit_event_count: usize = 0;
var audit_last_category: ?[]u8 = null;
var audit_last_action: ?[]u8 = null;
var audit_last_method: ?[]u8 = null;
var audit_last_path: ?[]u8 = null;
var audit_last_detail: ?[]u8 = null;

fn resetTelemetryState(allocator: std.mem.Allocator) void {
    telemetry_event_count = 0;
    telemetry_last_status = null;
    telemetry_last_latency_us = 0;

    if (telemetry_last_path) |path| allocator.free(path);
    telemetry_last_path = null;

    if (telemetry_last_request_id) |request_id| allocator.free(request_id);
    telemetry_last_request_id = null;
    if (telemetry_last_trace_id) |trace_id| allocator.free(trace_id);
    telemetry_last_trace_id = null;
    if (telemetry_last_span_id) |span_id| allocator.free(span_id);
    telemetry_last_span_id = null;

    trace_event_count = 0;
    if (trace_last_trace_context) |trace_context| allocator.free(trace_context);
    trace_last_trace_context = null;
    if (trace_last_tracestate) |tracestate| allocator.free(tracestate);
    trace_last_tracestate = null;
    if (trace_last_baggage) |baggage| allocator.free(baggage);
    trace_last_baggage = null;
    if (trace_last_request_id) |request_id| allocator.free(request_id);
    trace_last_request_id = null;
    if (trace_last_trace_id) |trace_id| allocator.free(trace_id);
    trace_last_trace_id = null;
    if (trace_last_span_id) |span_id| allocator.free(span_id);
    trace_last_span_id = null;

    access_log_event_count = 0;
    if (access_log_last_trace_context) |trace_context| allocator.free(trace_context);
    access_log_last_trace_context = null;
    if (access_log_last_tracestate) |tracestate| allocator.free(tracestate);
    access_log_last_tracestate = null;
    if (access_log_last_baggage) |baggage| allocator.free(baggage);
    access_log_last_baggage = null;
    if (access_log_last_trace_id) |trace_id| allocator.free(trace_id);
    access_log_last_trace_id = null;
    if (access_log_last_span_id) |span_id| allocator.free(span_id);
    access_log_last_span_id = null;
    if (access_log_last_user_agent) |user_agent| allocator.free(user_agent);
    access_log_last_user_agent = null;
    if (access_log_last_scheme) |scheme| allocator.free(scheme);
    access_log_last_scheme = null;
    if (access_log_last_host) |host| allocator.free(host);
    access_log_last_host = null;

    metrics_event_count = 0;
    if (metrics_last_name) |name| allocator.free(name);
    metrics_last_name = null;
    if (metrics_last_path) |path| allocator.free(path);
    metrics_last_path = null;
    metrics_last_value = 0;

    audit_event_count = 0;
    if (audit_last_category) |category| allocator.free(category);
    audit_last_category = null;
    if (audit_last_action) |action| allocator.free(action);
    audit_last_action = null;
    if (audit_last_method) |method| allocator.free(method);
    audit_last_method = null;
    if (audit_last_path) |path| allocator.free(path);
    audit_last_path = null;
    if (audit_last_detail) |detail| allocator.free(detail);
    audit_last_detail = null;
}

fn telemetrySink(event: zigmund.App.TelemetryEvent, allocator: std.mem.Allocator) !void {
    if (telemetry_last_path) |path| allocator.free(path);
    if (telemetry_last_request_id) |request_id| allocator.free(request_id);
    if (telemetry_last_trace_id) |trace_id| allocator.free(trace_id);
    if (telemetry_last_span_id) |span_id| allocator.free(span_id);

    telemetry_last_path = try allocator.dupe(u8, event.path);
    telemetry_last_request_id = try allocator.dupe(u8, event.request_id);
    telemetry_last_trace_id = try allocator.dupe(u8, event.trace_id);
    telemetry_last_span_id = try allocator.dupe(u8, event.span_id);
    telemetry_last_status = event.status;
    telemetry_last_latency_us = event.latency_us;
    telemetry_event_count += 1;
}

fn traceSink(event: zigmund.App.TraceEvent, allocator: std.mem.Allocator) !void {
    if (trace_last_trace_context) |trace_context| allocator.free(trace_context);
    if (trace_last_tracestate) |tracestate| allocator.free(tracestate);
    if (trace_last_baggage) |baggage| allocator.free(baggage);
    if (trace_last_request_id) |request_id| allocator.free(request_id);
    if (trace_last_trace_id) |trace_id| allocator.free(trace_id);
    if (trace_last_span_id) |span_id| allocator.free(span_id);

    trace_last_trace_context = try allocator.dupe(u8, event.trace_context);
    trace_last_tracestate = try allocator.dupe(u8, event.tracestate);
    trace_last_baggage = try allocator.dupe(u8, event.baggage);
    trace_last_request_id = try allocator.dupe(u8, event.request_id);
    trace_last_trace_id = try allocator.dupe(u8, event.trace_id);
    trace_last_span_id = try allocator.dupe(u8, event.span_id);
    trace_event_count += 1;
}

fn accessLogSink(event: zigmund.App.AccessLogEvent, allocator: std.mem.Allocator) !void {
    if (access_log_last_trace_context) |trace_context| allocator.free(trace_context);
    if (access_log_last_tracestate) |tracestate| allocator.free(tracestate);
    if (access_log_last_baggage) |baggage| allocator.free(baggage);
    if (access_log_last_trace_id) |trace_id| allocator.free(trace_id);
    if (access_log_last_span_id) |span_id| allocator.free(span_id);
    if (access_log_last_user_agent) |user_agent| allocator.free(user_agent);
    if (access_log_last_scheme) |scheme| allocator.free(scheme);
    if (access_log_last_host) |host| allocator.free(host);

    access_log_last_trace_context = try allocator.dupe(u8, event.trace_context);
    access_log_last_tracestate = try allocator.dupe(u8, event.tracestate);
    access_log_last_baggage = try allocator.dupe(u8, event.baggage);
    access_log_last_trace_id = try allocator.dupe(u8, event.trace_id);
    access_log_last_span_id = try allocator.dupe(u8, event.span_id);
    access_log_last_user_agent = try allocator.dupe(u8, event.user_agent);
    access_log_last_scheme = try allocator.dupe(u8, event.scheme);
    access_log_last_host = try allocator.dupe(u8, event.host);
    access_log_event_count += 1;
}

fn metricsSink(event: zigmund.App.MetricsEvent, allocator: std.mem.Allocator) !void {
    if (metrics_last_name) |name| allocator.free(name);
    if (metrics_last_path) |path| allocator.free(path);
    metrics_last_name = try allocator.dupe(u8, event.name);
    metrics_last_path = try allocator.dupe(u8, event.path);
    metrics_last_value = event.value;
    metrics_event_count += 1;
}

fn auditSink(event: zigmund.App.AuditEvent, allocator: std.mem.Allocator) !void {
    if (audit_last_category) |category| allocator.free(category);
    if (audit_last_action) |action| allocator.free(action);
    if (audit_last_method) |method| allocator.free(method);
    if (audit_last_path) |path| allocator.free(path);
    if (audit_last_detail) |detail| allocator.free(detail);

    audit_last_category = try allocator.dupe(u8, event.category);
    audit_last_action = try allocator.dupe(u8, event.action);
    audit_last_method = try allocator.dupe(u8, event.method);
    audit_last_path = try allocator.dupe(u8, event.path);
    audit_last_detail = try allocator.dupe(u8, event.detail);
    audit_event_count += 1;
}

fn observabilityHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    return zigmund.Response.json(allocator, .{
        .request_id = req.dependency("request_id") orelse "",
        .trace_context = req.dependency("trace_context") orelse "",
        .tracestate = req.dependency("tracestate") orelse "",
        .baggage = req.dependency("baggage") orelse "",
        .trace_id = req.dependency("trace_id") orelse "",
        .span_id = req.dependency("span_id") orelse "",
    });
}

fn secureHandler(req: *zigmund.Request, allocator: std.mem.Allocator) !zigmund.Response {
    _ = req;
    return zigmund.Response.json(allocator, .{ .ok = true });
}

fn authDependency(req: *zigmund.Request, allocator: std.mem.Allocator) !?[]const u8 {
    _ = allocator;

    const bearer = zigmund.HTTPBearer{};
    const creds = (try bearer.resolve(req)) orelse return null;
    try zigmund.security.setGrantedScopesRaw(req, req.header("x-scopes") orelse "");
    return creds.credentials;
}

test "request id trace context telemetry access logs and metrics are propagated" {
    resetTelemetryState(std.testing.allocator);
    defer resetTelemetryState(std.testing.allocator);

    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "observability",
        .version = "0.0.1",
    });
    defer app.deinit();

    app.setTelemetrySink(telemetrySink);
    app.setTraceSink(traceSink);
    app.setAccessLogSink(accessLogSink);
    app.setMetricsSink(metricsSink);
    try app.setTraceContextHeader("x-trace-id");
    try app.get("/observe", observabilityHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);

    var generated = try client.get("/observe");
    defer generated.deinit(std.testing.allocator);

    try std.testing.expectEqual(.ok, generated.status);
    const generated_request_id = generated.header("x-request-id") orelse return error.TestUnexpectedResult;
    try std.testing.expect(generated_request_id.len != 0);
    try std.testing.expect(std.mem.indexOf(u8, generated.body, generated_request_id) != null);

    try std.testing.expectEqual(@as(usize, 1), telemetry_event_count);
    try std.testing.expectEqual(.ok, telemetry_last_status.?);
    try std.testing.expectEqualStrings("/observe", telemetry_last_path.?);
    try std.testing.expectEqualStrings(generated_request_id, telemetry_last_request_id.?);
    try std.testing.expect(telemetry_last_latency_us >= 0);
    try std.testing.expectEqual(@as(usize, 1), trace_event_count);
    try std.testing.expectEqualStrings("", trace_last_trace_context.?);
    try std.testing.expectEqualStrings("", trace_last_tracestate.?);
    try std.testing.expectEqualStrings("", trace_last_baggage.?);
    try std.testing.expectEqualStrings(generated_request_id, trace_last_request_id.?);
    try expectHexId(trace_last_trace_id.?, 32);
    try expectHexId(trace_last_span_id.?, 16);
    try std.testing.expectEqual(@as(usize, 1), access_log_event_count);
    try std.testing.expectEqualStrings("", access_log_last_trace_context.?);
    try std.testing.expectEqualStrings("", access_log_last_tracestate.?);
    try std.testing.expectEqualStrings("", access_log_last_baggage.?);
    try expectHexId(access_log_last_trace_id.?, 32);
    try expectHexId(access_log_last_span_id.?, 16);
    try std.testing.expectEqualStrings("", access_log_last_scheme.?);
    try std.testing.expectEqualStrings("", access_log_last_host.?);
    try expectHexId(telemetry_last_trace_id.?, 32);
    try expectHexId(telemetry_last_span_id.?, 16);
    try std.testing.expectEqual(@as(usize, 2), metrics_event_count);
    try std.testing.expect(std.mem.eql(u8, metrics_last_name.?, "zigmund_http_request_latency_us"));
    try std.testing.expectEqualStrings("/observe", metrics_last_path.?);
    try std.testing.expect(metrics_last_value >= 0);

    const headers = [_]std.http.Header{
        .{ .name = "x-request-id", .value = "external-request-id-1" },
        .{ .name = "x-trace-id", .value = "trace-123" },
        .{ .name = "user-agent", .value = "zigmund-test" },
        .{ .name = "host", .value = "api.internal.test" },
    };
    var forwarded = try client.requestWithHeaders(.GET, "/observe", "", &headers);
    defer forwarded.deinit(std.testing.allocator);

    try std.testing.expectEqual(.ok, forwarded.status);
    try std.testing.expectEqualStrings("external-request-id-1", forwarded.header("x-request-id").?);
    try std.testing.expect(std.mem.indexOf(u8, forwarded.body, "\"request_id\":\"external-request-id-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded.body, "\"trace_context\":\"trace-123\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded.body, "\"baggage\":\"\"") != null);
    try std.testing.expectEqual(@as(usize, 2), telemetry_event_count);
    try std.testing.expectEqualStrings("external-request-id-1", telemetry_last_request_id.?);
    try expectHexId(telemetry_last_trace_id.?, 32);
    try expectHexId(telemetry_last_span_id.?, 16);
    try std.testing.expectEqual(@as(usize, 2), trace_event_count);
    try std.testing.expectEqualStrings("trace-123", trace_last_trace_context.?);
    try std.testing.expectEqualStrings("", trace_last_tracestate.?);
    try std.testing.expectEqualStrings("", trace_last_baggage.?);
    try std.testing.expectEqualStrings("external-request-id-1", trace_last_request_id.?);
    try expectHexId(trace_last_trace_id.?, 32);
    try expectHexId(trace_last_span_id.?, 16);
    try std.testing.expectEqual(@as(usize, 2), access_log_event_count);
    try std.testing.expectEqualStrings("trace-123", access_log_last_trace_context.?);
    try std.testing.expectEqualStrings("", access_log_last_tracestate.?);
    try std.testing.expectEqualStrings("", access_log_last_baggage.?);
    try expectHexId(access_log_last_trace_id.?, 32);
    try expectHexId(access_log_last_span_id.?, 16);
    try std.testing.expectEqualStrings("zigmund-test", access_log_last_user_agent.?);
    try std.testing.expectEqualStrings("", access_log_last_scheme.?);
    try std.testing.expectEqualStrings("api.internal.test", access_log_last_host.?);
    try std.testing.expectEqual(@as(usize, 4), metrics_event_count);
    try std.testing.expectEqualStrings("/observe", metrics_last_path.?);
}

test "request id propagation can be disabled via app config" {
    resetTelemetryState(std.testing.allocator);
    defer resetTelemetryState(std.testing.allocator);

    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "observability-request-id-disabled",
        .version = "0.0.1",
        .request_id_enabled = false,
    });
    defer app.deinit();

    app.setTelemetrySink(telemetrySink);
    try app.get("/observe", observabilityHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    var res = try client.get("/observe");
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqual(.ok, res.status);
    try std.testing.expect(res.header("x-request-id") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"request_id\":\"\"") != null);
    try std.testing.expectEqual(@as(usize, 1), telemetry_event_count);
    try std.testing.expectEqualStrings("", telemetry_last_request_id.?);
}

test "request id header name can be customized via app config" {
    resetTelemetryState(std.testing.allocator);
    defer resetTelemetryState(std.testing.allocator);

    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "observability-request-id-header",
        .version = "0.0.1",
        .request_id_header = "x-correlation-id",
    });
    defer app.deinit();

    app.setTelemetrySink(telemetrySink);
    try app.get("/observe", observabilityHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);

    var generated = try client.get("/observe");
    defer generated.deinit(std.testing.allocator);

    try std.testing.expectEqual(.ok, generated.status);
    const generated_request_id = generated.header("x-correlation-id") orelse return error.TestUnexpectedResult;
    try std.testing.expect(generated_request_id.len != 0);
    try std.testing.expect(generated.header("x-request-id") == null);
    try std.testing.expect(std.mem.indexOf(u8, generated.body, generated_request_id) != null);

    var forwarded = try client.requestWithHeaders(.GET, "/observe", "", &.{
        .{ .name = "x-correlation-id", .value = "corr-123" },
    });
    defer forwarded.deinit(std.testing.allocator);

    try std.testing.expectEqual(.ok, forwarded.status);
    try std.testing.expectEqualStrings("corr-123", forwarded.header("x-correlation-id").?);
    try std.testing.expect(forwarded.header("x-request-id") == null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded.body, "\"request_id\":\"corr-123\"") != null);
}

test "traceparent context populates trace id and span id in dependencies and sinks" {
    resetTelemetryState(std.testing.allocator);
    defer resetTelemetryState(std.testing.allocator);

    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "observability-traceparent",
        .version = "0.0.1",
    });
    defer app.deinit();

    app.setTelemetrySink(telemetrySink);
    app.setTraceSink(traceSink);
    app.setAccessLogSink(accessLogSink);
    try app.get("/observe", observabilityHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    const traceparent = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    const tracestate = "rojo=00f067aa0ba902b7,congo=t61rcWkgMzE";
    const baggage = "user.id=42,tenant=acme";
    var res = try client.requestWithHeaders(.GET, "/observe", "", &.{
        .{ .name = "traceparent", .value = traceparent },
        .{ .name = "tracestate", .value = tracestate },
        .{ .name = "baggage", .value = baggage },
    });
    defer res.deinit(std.testing.allocator);

    try std.testing.expectEqual(.ok, res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"trace_context\":\"00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"tracestate\":\"rojo=00f067aa0ba902b7,congo=t61rcWkgMzE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"baggage\":\"user.id=42,tenant=acme\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"trace_id\":\"4bf92f3577b34da6a3ce929d0e0e4736\"") != null);
    // W3C: the server creates its own span; the caller's span is the parent.
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"span_id\":\"00f067aa0ba902b7\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.header("traceresponse").?, "00-4bf92f3577b34da6a3ce929d0e0e4736-") != null);
    try std.testing.expectEqualStrings("rojo=00f067aa0ba902b7,congo=t61rcWkgMzE", trace_last_tracestate.?);
    try std.testing.expectEqualStrings("user.id=42,tenant=acme", trace_last_baggage.?);
    try std.testing.expectEqualStrings("rojo=00f067aa0ba902b7,congo=t61rcWkgMzE", access_log_last_tracestate.?);
    try std.testing.expectEqualStrings("user.id=42,tenant=acme", access_log_last_baggage.?);
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", telemetry_last_trace_id.?);
    try expectHexId(telemetry_last_span_id.?, 16);
    try std.testing.expect(!std.mem.eql(u8, "00f067aa0ba902b7", telemetry_last_span_id.?));
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", trace_last_trace_id.?);
    try expectHexId(trace_last_span_id.?, 16);
    try std.testing.expect(!std.mem.eql(u8, "00f067aa0ba902b7", trace_last_span_id.?));
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", access_log_last_trace_id.?);
    try expectHexId(access_log_last_span_id.?, 16);
    try std.testing.expect(!std.mem.eql(u8, "00f067aa0ba902b7", access_log_last_span_id.?));
}

test "audit sink receives auth failure events" {
    resetTelemetryState(std.testing.allocator);
    defer resetTelemetryState(std.testing.allocator);

    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "audit-auth",
        .version = "0.0.1",
    });
    defer app.deinit();

    app.setAuditSink(auditSink);
    try app.addDependency("auth_dep", authDependency);
    try app.addSecurityScheme("auth_dep", .{
        .oauth2 = .{
            .flows = .{
                .password = .{
                    .token_url = "/token",
                    .scopes = &.{.{ .name = "admin" }},
                },
            },
        },
    });
    try app.get("/secure", secureHandler, .{
        .dependencies = &.{.{
            .name = "auth_dep",
            .scopes = &.{"admin"},
        }},
    });

    var client = zigmund.TestClient.init(std.testing.allocator, &app);

    var unauthorized = try client.get("/secure");
    defer unauthorized.deinit(std.testing.allocator);
    try std.testing.expectEqual(.unauthorized, unauthorized.status);
    try std.testing.expectEqual(@as(usize, 1), audit_event_count);
    try std.testing.expectEqualStrings("auth", audit_last_category.?);
    try std.testing.expectEqualStrings("http_unauthorized", audit_last_action.?);
    try std.testing.expectEqualStrings("GET", audit_last_method.?);
    try std.testing.expectEqualStrings("/secure", audit_last_path.?);

    var insufficient = try client.requestWithHeaders(.GET, "/secure", "", &.{
        .{ .name = "authorization", .value = "Bearer token-a" },
        .{ .name = "x-scopes", .value = "user" },
    });
    defer insufficient.deinit(std.testing.allocator);
    try std.testing.expectEqual(.forbidden, insufficient.status);
    try std.testing.expectEqual(@as(usize, 2), audit_event_count);
    try std.testing.expectEqualStrings("http_insufficient_scope", audit_last_action.?);
}

test "observability and metrics sinks use route templates for parameterized paths" {
    resetTelemetryState(std.testing.allocator);
    defer resetTelemetryState(std.testing.allocator);

    var app = try zigmund.App.init(std.testing.allocator, .{
        .title = "observability-path-template",
        .version = "0.0.1",
    });
    defer app.deinit();

    app.setTelemetrySink(telemetrySink);
    app.setMetricsSink(metricsSink);
    try app.get("/items/{item_id}", observabilityHandler, .{});

    var client = zigmund.TestClient.init(std.testing.allocator, &app);

    var first = try client.get("/items/42");
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, first.status);

    try std.testing.expectEqual(@as(usize, 1), telemetry_event_count);
    try std.testing.expectEqualStrings("/items/{item_id}", telemetry_last_path.?);
    try std.testing.expectEqual(@as(usize, 2), metrics_event_count);
    try std.testing.expectEqualStrings("/items/{item_id}", metrics_last_path.?);

    var second = try client.get("/items/999");
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, second.status);

    try std.testing.expectEqual(@as(usize, 2), telemetry_event_count);
    try std.testing.expectEqualStrings("/items/{item_id}", telemetry_last_path.?);
    try std.testing.expectEqual(@as(usize, 4), metrics_event_count);
    try std.testing.expectEqualStrings("/items/{item_id}", metrics_last_path.?);
}

test "metrics endpoint includes runtime gauges" {
    var app = try zigmund.App.init(std.testing.allocator, .{ .title = "rt", .version = "1", .metrics_url = "/metrics" });
    defer app.deinit();
    var client = zigmund.TestClient.init(std.testing.allocator, &app);
    var res = try client.get("/metrics");
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqual(.ok, res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "# TYPE zigmund_connections_active gauge") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "zigmund_http_requests_in_flight ") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "zigmund_connections_rejected_total ") != null);
}
