const std = @import("std");
const types = @import("types.zig");
const injector = @import("injector.zig");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const websocket = @import("../runtime/websocket.zig");

pub const HttpHandler = *const fn (*Request, std.mem.Allocator) anyerror!Response;
pub const WebSocketHandler = *const fn (*websocket.Connection, *Request, std.mem.Allocator) anyerror!void;
pub const RouteWrapperFn = *const fn (*Request, HttpHandler, std.mem.Allocator) anyerror!Response;

pub const HttpRoute = struct {
    method: types.RouteMethod,
    path: []const u8,
    handler: HttpHandler,
    wrapper: ?RouteWrapperFn = null,
    options: types.StoredRouteOptions,
};

pub const WebSocketRoute = struct {
    path: []const u8,
    handler: WebSocketHandler,
    options: types.WebSocketRouteOptions,
    injected_dependencies: []const types.DependencySpec = &.{},
};

pub const Router = struct {
    allocator: std.mem.Allocator,
    http_routes: std.ArrayListUnmanaged(HttpRoute) = .empty,
    websocket_routes: std.ArrayListUnmanaged(WebSocketRoute) = .empty,
    default_route_wrapper: ?RouteWrapperFn = null,

    pub fn init(allocator: std.mem.Allocator) Router {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Router) void {
        for (self.http_routes.items) |route| {
            self.allocator.free(route.path);
        }
        self.http_routes.deinit(self.allocator);

        for (self.websocket_routes.items) |route| {
            self.allocator.free(route.path);
        }
        self.websocket_routes.deinit(self.allocator);
    }

    pub fn addHttpRoute(
        self: *Router,
        method: types.RouteMethod,
        path: []const u8,
        handler: anytype,
        opts: types.RouteOptions,
    ) !void {
        const canonical = try canonicalizePath(path);
        const owned_path = try self.allocator.dupe(u8, canonical);
        errdefer self.allocator.free(owned_path);

        var stored_opts = types.storeRouteOptions(opts);
        stored_opts.injected_dependencies = injector.deriveOpenApiDependencies(handler);
        stored_opts.injected_parameters = injector.deriveOpenApiParameters(handler);
        stored_opts.injected_request_bodies = injector.deriveOpenApiRequestBodies(handler);
        stored_opts.input_body_type_name = injector.deriveRequestBodyTypeName(handler);
        try self.http_routes.append(self.allocator, .{
            .method = method,
            .path = owned_path,
            .handler = normalizeHttpHandler(handler),
            .wrapper = self.default_route_wrapper,
            .options = stored_opts,
        });
    }

    pub fn addHttpRouteStored(
        self: *Router,
        method: types.RouteMethod,
        path: []const u8,
        handler: HttpHandler,
        wrapper: ?RouteWrapperFn,
        opts: types.StoredRouteOptions,
    ) !void {
        const canonical = try canonicalizePath(path);
        const owned_path = try self.allocator.dupe(u8, canonical);
        errdefer self.allocator.free(owned_path);

        try self.http_routes.append(self.allocator, .{
            .method = method,
            .path = owned_path,
            .handler = handler,
            .wrapper = wrapper,
            .options = opts,
        });
    }

    pub fn setDefaultRouteWrapper(self: *Router, wrapper: anytype) void {
        self.default_route_wrapper = normalizeRouteWrapper(wrapper);
    }

    pub fn addWebSocketRoute(self: *Router, path: []const u8, handler: anytype, opts: types.WebSocketRouteOptions) !void {
        const canonical = try canonicalizePath(path);
        const owned_path = try self.allocator.dupe(u8, canonical);
        errdefer self.allocator.free(owned_path);

        try self.websocket_routes.append(self.allocator, .{
            .path = owned_path,
            .handler = normalizeWebSocketHandler(handler),
            .options = opts,
            .injected_dependencies = injector.deriveOpenApiDependencies(handler),
        });
    }

    pub fn addWebSocketRouteStored(
        self: *Router,
        path: []const u8,
        handler: WebSocketHandler,
        opts: types.WebSocketRouteOptions,
        injected_dependencies: []const types.DependencySpec,
    ) !void {
        const canonical = try canonicalizePath(path);
        const owned_path = try self.allocator.dupe(u8, canonical);
        errdefer self.allocator.free(owned_path);

        try self.websocket_routes.append(self.allocator, .{
            .path = owned_path,
            .handler = handler,
            .options = opts,
            .injected_dependencies = injected_dependencies,
        });
    }

    pub fn httpRoutes(self: *const Router) []const HttpRoute {
        return self.http_routes.items;
    }

    pub fn websocketRoutes(self: *const Router) []const WebSocketRoute {
        return self.websocket_routes.items;
    }

    pub fn findHttp(self: *const Router, request: *Request) !?*const HttpRoute {
        const route_method = types.RouteMethod.fromHttpMethod(request.method) orelse return null;

        if (try self.findHttpForMethod(request, route_method)) |route| return route;
        // RFC 9110 §9.3.2: HEAD is served by the GET handler when no explicit
        // HEAD route exists (the runtime omits the body).
        if (route_method == .HEAD) return self.findHttpForMethod(request, .GET);
        return null;
    }

    fn findHttpForMethod(self: *const Router, request: *Request, route_method: types.RouteMethod) !?*const HttpRoute {
        for (self.http_routes.items) |*route| {
            request.path_params.clearRetainingCapacity();
            if (route.method != route_method) continue;
            if (try matchPath(route.path, request.path, request)) {
                return route;
            }
        }

        request.path_params.clearRetainingCapacity();
        return null;
    }

    /// Methods registered for routes whose path matches `request.path`
    /// (for `405 Method Not Allowed` + `Allow`). HEAD is implied by GET and
    /// OPTIONS is always answered.
    pub fn allowedMethods(self: *const Router, request: *Request) !std.EnumSet(types.RouteMethod) {
        var set = std.EnumSet(types.RouteMethod).empty;
        for (self.http_routes.items) |*route| {
            if (try matchPath(route.path, request.path, request)) set.insert(route.method);
        }
        request.path_params.clearRetainingCapacity();
        if (set.count() != 0) {
            if (set.contains(.GET)) set.insert(.HEAD);
            set.insert(.OPTIONS);
        }
        return set;
    }

    pub fn findWebSocket(self: *const Router, path: []const u8, request: *Request) !?*const WebSocketRoute {
        for (self.websocket_routes.items) |*route| {
            request.path_params.clearRetainingCapacity();
            if (try matchPath(route.path, path, request)) {
                return route;
            }
        }

        request.path_params.clearRetainingCapacity();
        return null;
    }

    fn canonicalizePath(path: []const u8) ![]const u8 {
        if (path.len == 0 or path[0] != '/') return error.InvalidPath;

        var end = path.len;
        while (end > 1 and path[end - 1] == '/') {
            end -= 1;
        }
        return path[0..end];
    }

    fn trimSlashes(path: []const u8) []const u8 {
        var start: usize = 0;
        var end = path.len;

        while (start < end and path[start] == '/') start += 1;
        while (end > start and path[end - 1] == '/') end -= 1;

        return path[start..end];
    }

    fn hasSignificantTrailingSlash(path: []const u8) bool {
        return path.len > 1 and path[path.len - 1] == '/';
    }

    const Segment = struct {
        value: []const u8,
        start: usize,
        end: usize,
    };

    const ParamKind = enum {
        single,
        path,
    };

    const ParamSpec = struct {
        name: []const u8,
        kind: ParamKind,
    };

    fn isParamSegment(segment: []const u8) bool {
        return segment.len >= 3 and segment[0] == '{' and segment[segment.len - 1] == '}';
    }

    fn parseParamSegment(segment: []const u8) ?ParamSpec {
        if (!isParamSegment(segment)) return null;

        const inner = std.mem.trim(u8, segment[1 .. segment.len - 1], " \t");
        if (inner.len == 0) return null;

        if (std.mem.indexOfScalar(u8, inner, ':')) |colon_idx| {
            const name = std.mem.trim(u8, inner[0..colon_idx], " \t");
            if (name.len == 0) return null;

            const converter = std.mem.trim(u8, inner[colon_idx + 1 ..], " \t");
            if (std.mem.eql(u8, converter, "path")) {
                return .{
                    .name = name,
                    .kind = .path,
                };
            }

            return .{
                .name = name,
                .kind = .single,
            };
        }

        return .{
            .name = inner,
            .kind = .single,
        };
    }

    fn nextSegment(path: []const u8, idx: *usize) ?Segment {
        if (idx.* >= path.len) return null;

        const start = idx.*;
        var end = start;
        while (end < path.len and path[end] != '/') : (end += 1) {}

        idx.* = if (end < path.len) end + 1 else end;
        return .{
            .value = path[start..end],
            .start = start,
            .end = end,
        };
    }

    fn matchPath(pattern: []const u8, concrete: []const u8, request: *Request) !bool {
        if (hasSignificantTrailingSlash(pattern) != hasSignificantTrailingSlash(concrete)) {
            return false;
        }

        const pattern_trimmed = trimSlashes(pattern);
        const concrete_trimmed = trimSlashes(concrete);

        var pattern_idx: usize = 0;
        var concrete_idx: usize = 0;

        while (true) {
            const pattern_seg = nextSegment(pattern_trimmed, &pattern_idx);
            const concrete_seg = nextSegment(concrete_trimmed, &concrete_idx);

            if (pattern_seg == null and concrete_seg == null) return true;
            if (pattern_seg == null or concrete_seg == null) return false;

            const p = pattern_seg.?;
            const c = concrete_seg.?;

            if (parseParamSegment(p.value)) |param| {
                switch (param.kind) {
                    .single => {
                        // Decode after splitting so an encoded "%2F" stays
                        // inside this segment instead of creating a new one.
                        const decoded = try percentDecodeSegment(request, c.value) orelse return false;
                        try request.setPathParam(param.name, decoded);
                        continue;
                    },
                    .path => {
                        var probe_idx = pattern_idx;
                        const has_more_pattern_segments = nextSegment(pattern_trimmed, &probe_idx) != null;
                        if (has_more_pattern_segments) return false;

                        const remaining = concrete_trimmed[c.start..];
                        const decoded = try percentDecodeSegment(request, remaining) orelse return false;
                        try request.setPathParam(param.name, decoded);
                        return true;
                    },
                }
            }

            if (!std.mem.eql(u8, p.value, c.value)) {
                if (std.mem.indexOfScalar(u8, c.value, '%') == null) return false;
                const decoded = try percentDecodeSegment(request, c.value) orelse return false;
                if (!std.mem.eql(u8, p.value, decoded)) return false;
            }
        }
    }

    /// Percent-decodes a path segment into the request arena. Returns null for
    /// malformed escapes (treated as a non-match). Segments without '%' are
    /// returned as-is without allocating.
    fn percentDecodeSegment(request: *Request, raw: []const u8) !?[]const u8 {
        if (std.mem.indexOfScalar(u8, raw, '%') == null) return raw;
        const out = try request.arena.allocator().alloc(u8, raw.len);
        var i: usize = 0;
        var o: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '%') {
                if (i + 2 >= raw.len) return null;
                const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return null;
                const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return null;
                out[o] = (hi << 4) | lo;
                i += 3;
            } else {
                out[o] = raw[i];
                i += 1;
            }
            o += 1;
        }
        return out[0..o];
    }

    fn normalizeHttpHandler(handler: anytype) HttpHandler {
        const T = @TypeOf(handler);
        if (T == HttpHandler) return handler;
        if (@typeInfo(T) == .@"fn") {
            if (comptime isDirectHttpHandlerType(T)) {
                const ptr: HttpHandler = &handler;
                return ptr;
            }
            return injector.bindHttpHandler(handler);
        }
        @compileError("HTTP handler must be fn(*Request, std.mem.Allocator) !Response");
    }

    fn normalizeRouteWrapper(wrapper: anytype) RouteWrapperFn {
        const T = @TypeOf(wrapper);
        if (T == RouteWrapperFn) return wrapper;
        if (@typeInfo(T) == .@"fn") {
            if (comptime isRouteWrapperType(T)) {
                const ptr: RouteWrapperFn = &wrapper;
                return ptr;
            }
        }
        @compileError(
            "Route wrapper must be fn(*Request, HttpHandler, std.mem.Allocator) !Response",
        );
    }

    fn normalizeWebSocketHandler(handler: anytype) WebSocketHandler {
        const T = @TypeOf(handler);
        if (T == WebSocketHandler) return handler;
        if (@typeInfo(T) == .@"fn") {
            if (comptime isDirectWebSocketHandlerType(T)) {
                const ptr: WebSocketHandler = &handler;
                return ptr;
            }
            if (comptime isLegacyWebSocketHandlerType(T)) {
                return adaptLegacyWebSocketHandler(handler);
            }
            return injector.bindWebSocketHandler(handler);
        }
        @compileError(
            "WebSocket handler must be fn(*websocket.Connection, *Request, std.mem.Allocator) !void or fn(*websocket.Connection, std.mem.Allocator) !void",
        );
    }

    fn adaptLegacyWebSocketHandler(comptime handler: anytype) WebSocketHandler {
        const Legacy = struct {
            fn run(conn: *websocket.Connection, req: *Request, allocator: std.mem.Allocator) anyerror!void {
                _ = req;
                return @call(.auto, handler, .{ conn, allocator });
            }
        };
        return Legacy.run;
    }

    fn isDirectWebSocketHandlerType(comptime T: type) bool {
        if (@typeInfo(T) != .@"fn") return false;
        const info = @typeInfo(T).@"fn";
        if (info.param_types.len != 3) return false;
        if (info.param_types[0] != *websocket.Connection) return false;
        if (info.param_types[1] != *Request) return false;
        if (info.param_types[2] != std.mem.Allocator) return false;
        if (info.return_type == null) return false;

        const ret = info.return_type.?;
        if (@typeInfo(ret) == .error_union) {
            return @typeInfo(ret).error_union.payload == void;
        }
        return ret == void;
    }

    fn isRouteWrapperType(comptime T: type) bool {
        if (@typeInfo(T) != .@"fn") return false;
        const info = @typeInfo(T).@"fn";
        if (info.param_types.len != 3) return false;
        if (info.param_types[0] != *Request) return false;
        if (info.param_types[1] != HttpHandler) return false;
        if (info.param_types[2] != std.mem.Allocator) return false;
        if (info.return_type == null) return false;

        const ret = info.return_type.?;
        if (@typeInfo(ret) == .error_union) {
            return @typeInfo(ret).error_union.payload == Response;
        }
        return ret == Response;
    }

    fn isLegacyWebSocketHandlerType(comptime T: type) bool {
        if (@typeInfo(T) != .@"fn") return false;
        const info = @typeInfo(T).@"fn";
        if (info.param_types.len != 2) return false;
        if (info.param_types[0] != *websocket.Connection) return false;
        if (info.param_types[1] != std.mem.Allocator) return false;
        if (info.return_type == null) return false;

        const ret = info.return_type.?;
        if (@typeInfo(ret) == .error_union) {
            return @typeInfo(ret).error_union.payload == void;
        }
        return ret == void;
    }

    fn isDirectHttpHandlerType(comptime T: type) bool {
        if (@typeInfo(T) != .@"fn") return false;
        const info = @typeInfo(T).@"fn";
        if (info.param_types.len != 2) return false;
        if (info.param_types[0] != *Request) return false;
        if (info.param_types[1] != std.mem.Allocator) return false;
        if (info.return_type == null) return false;

        const ret = info.return_type.?;
        if (@typeInfo(ret) == .error_union) {
            return @typeInfo(ret).error_union.payload == Response;
        }
        return ret == Response;
    }
};

test "path params are captured" {
    var router = Router.init(std.testing.allocator);
    defer router.deinit();

    const H = struct {
        fn handler(req: *Request, allocator: std.mem.Allocator) !Response {
            _ = req;
            _ = allocator;
            return Response.text("ok");
        }
    };

    try router.addHttpRoute(.GET, "/items/{item_id}", H.handler, .{});

    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/items/abc", "");
    defer req.deinit();

    const matched = try router.findHttp(&req);
    try std.testing.expect(matched != null);
    try std.testing.expectEqualStrings("abc", req.param("item_id").?);
}

test "path converter captures trailing slash-delimited segments" {
    var router = Router.init(std.testing.allocator);
    defer router.deinit();

    const H = struct {
        fn handler(req: *Request, allocator: std.mem.Allocator) !Response {
            _ = req;
            _ = allocator;
            return Response.text("ok");
        }
    };

    try router.addHttpRoute(.GET, "/files/{file_path:path}", H.handler, .{});

    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/files/css/app/site.css", "");
    defer req.deinit();

    const matched = try router.findHttp(&req);
    try std.testing.expect(matched != null);
    try std.testing.expectEqualStrings("css/app/site.css", req.param("file_path").?);
}
