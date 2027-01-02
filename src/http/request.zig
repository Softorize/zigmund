const std = @import("std");
const reflect = @import("../core/reflect.zig");
const BackgroundTasks = @import("../core/background.zig").BackgroundTasks;
const param_alias = @import("../core/param_alias.zig");
const state_store = @import("../core/state_store.zig");
const Response = @import("response.zig").Response;

pub const Request = struct {
    pub const ValidationLocation = enum {
        query,
        path,
        header,
        cookie,
        body,

        pub fn asString(self: ValidationLocation) []const u8 {
            return switch (self) {
                .query => "query",
                .path => "path",
                .header => "header",
                .cookie => "cookie",
                .body => "body",
            };
        }
    };

    pub const ValidationIssue = struct {
        location: ValidationLocation,
        field: []const u8,
        message: []const u8,
        issue_type: []const u8,
        input: ?[]const u8 = null,
    };

    pub const UploadFile = struct {
        filename: ?[]const u8 = null,
        content_type: ?[]const u8 = null,
        data: []const u8 = "",
    };

    pub const DependencyCleanupFn = *const fn (*Request, []const u8, []const u8, std.mem.Allocator) anyerror!void;
    const DependencyCleanupRunFn = *const fn (*Request, []const u8, ?*anyopaque, std.mem.Allocator) anyerror!void;
    const DependencyCleanupPayloadDeinitFn = *const fn (?*anyopaque, std.mem.Allocator) void;

    const SyntheticHeader = struct {
        name: []u8,
        value: []u8,
    };

    const MultipartPart = struct {
        name: []const u8,
        filename: ?[]const u8 = null,
        content_type: ?[]const u8 = null,
        data: []const u8 = "",
    };

    const ParamModelSource = enum {
        query,
        header,
        cookie,
    };

    const RawDependencyCleanupPayload = struct {
        value: []u8,
        cleanup: DependencyCleanupFn,
    };

    const DependencyCleanup = struct {
        key: []u8,
        payload: ?*anyopaque,
        run: DependencyCleanupRunFn,
        payload_deinit: DependencyCleanupPayloadDeinitFn,
    };

    pub const DependencyOverride = struct {
        resolver: *const fn (*Request, std.mem.Allocator) anyerror!?[]const u8,
        cleanup: ?DependencyCleanupFn = null,
    };

    pub const DependencyOverrideLookupFn = *const fn (?*anyopaque, []const u8) ?DependencyOverride;

    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    raw: ?*std.http.Server.Request = null,
    peer_address: ?std.Io.net.IpAddress = null,
    method: std.http.Method,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    body: []const u8 = "",
    owned_body: ?[]u8 = null,
    request_id: ?[]const u8 = null,
    owned_request_id: ?[]u8 = null,
    request_id_inline: [64]u8 = undefined,
    request_id_inline_len: usize = 0,
    correlation_id: ?[]const u8 = null,
    owned_correlation_id: ?[]u8 = null,
    correlation_id_inline: [64]u8 = undefined,
    correlation_id_inline_len: usize = 0,
    path_params: std.StringHashMapUnmanaged([]const u8) = .empty,
    query_params: std.StringHashMapUnmanaged([]const u8) = .empty,
    synthetic_headers: std.ArrayListUnmanaged(SyntheticHeader) = .empty,
    state: state_store.Store,
    app_state: ?*state_store.Store = null,
    dependency_override_ctx: ?*anyopaque = null,
    dependency_override_lookup: ?DependencyOverrideLookupFn = null,
    dependency_values: std.StringHashMapUnmanaged([]const u8) = .empty,
    dependency_owned_values: std.ArrayListUnmanaged([]u8) = .empty,
    dependency_cleanups: std.ArrayListUnmanaged(DependencyCleanup) = .empty,
    dependency_cleanups_ran: bool = false,
    validation_issues: std.ArrayListUnmanaged(ValidationIssue) = .empty,
    background_tasks: BackgroundTasks,
    background_tasks_ran: bool = false,
    /// Set by request middleware to answer the request without running the
    /// route handler (e.g. CSRF/rate-limit/trusted-host rejections, redirects).
    /// Response middleware still runs on it.
    early_response: ?Response = null,
    multipart_cache: ?[]const MultipartPart = null,
    /// Set once the route handler was invoked (vs. middleware/framework answers).
    handler_ran: bool = false,
    /// Set when the handler exceeded its deadline and a 504 was returned; the
    /// handler's side effects may or may not have happened.
    deadline_exceeded: bool = false,
    /// True when the connection was TLS-terminated by this server.
    tls_connection: bool = false,
    /// Handler time budget set by `timeoutMw`; enforced with cancelation.
    deadline_ms: ?u64 = null,
    deadline_message: []const u8 = "Request timeout",
    /// Dependency names resolved by the route dependency registry (as opposed
    /// to values seeded by the framework or middleware).
    registry_resolved: std.StringHashMapUnmanaged(void) = .empty,
    /// The app whose `prepareRequestContext` last ran for this request
    /// (mounted sub-apps re-prepare with their own state).
    context_prepared_by: ?*const anyopaque = null,

    pub const BodyError = error{ BodyTooLarge, BodyReadTimeout } || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError;

    pub fn initFromRaw(allocator: std.mem.Allocator, raw: *std.http.Server.Request) !Request {
        return initFromRawWithBodyLimit(allocator, raw, 8 * 1024 * 1024);
    }

    pub fn initFromRawWithBodyLimit(
        allocator: std.mem.Allocator,
        raw: *std.http.Server.Request,
        max_body_bytes: usize,
    ) !Request {
        return initFromRawWithBodyLimitAndPeer(allocator, raw, max_body_bytes, null);
    }

    pub fn initFromRawWithBodyLimitAndPeer(
        allocator: std.mem.Allocator,
        raw: *std.http.Server.Request,
        max_body_bytes: usize,
        peer_address: ?std.Io.net.IpAddress,
    ) !Request {
        const split = splitTarget(raw.head.target);
        var req: Request = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .raw = raw,
            .peer_address = peer_address,
            .method = raw.head.method,
            .target = raw.head.target,
            .path = split.path,
            .query = split.query,
            .body = "",
            .state = state_store.Store.init(allocator),
            .background_tasks = BackgroundTasks.init(allocator),
        };
        errdefer req.deinit();

        try req.storeRawHeaders(raw);
        try req.parseQueryParams();
        try req.readBodyFromRaw(max_body_bytes);
        return req;
    }

    pub fn initSynthetic(
        allocator: std.mem.Allocator,
        method: std.http.Method,
        target: []const u8,
        body: []const u8,
    ) !Request {
        return initSyntheticWithHeaders(allocator, method, target, body, &.{});
    }

    pub fn initSyntheticWithHeaders(
        allocator: std.mem.Allocator,
        method: std.http.Method,
        target: []const u8,
        body: []const u8,
        headers: []const std.http.Header,
    ) !Request {
        const split = splitTarget(target);
        var req: Request = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .raw = null,
            .method = method,
            .target = target,
            .path = split.path,
            .query = split.query,
            .body = body,
            .state = state_store.Store.init(allocator),
            .background_tasks = BackgroundTasks.init(allocator),
        };
        errdefer req.deinit();

        try req.storeSyntheticHeaders(headers);
        try req.parseQueryParams();
        return req;
    }

    /// Short-circuit the request from a request middleware: the route handler
    /// is skipped and `response` is sent after response middleware runs.
    /// Takes ownership of `response`; a previously set early response is freed.
    pub fn markRegistryResolved(self: *Request, key: []const u8) !void {
        try self.registry_resolved.put(self.arena.allocator(), key, {});
    }

    pub fn isRegistryResolved(self: *const Request, key: []const u8) bool {
        return self.registry_resolved.contains(key);
    }

    pub fn respondEarly(self: *Request, response: Response) void {
        if (self.early_response) |*previous| previous.deinit(self.allocator);
        self.early_response = response;
    }

    pub fn takeEarlyResponse(self: *Request) ?Response {
        const response = self.early_response;
        self.early_response = null;
        return response;
    }

    pub fn deinit(self: *Request) void {
        if (self.early_response) |*response| {
            response.deinit(self.allocator);
            self.early_response = null;
        }
        self.state.deinit();
        self.arena.deinit();

        if (self.owned_body) |buf| {
            self.allocator.free(buf);
            self.owned_body = null;
        }
        if (self.owned_request_id) |id| {
            self.allocator.free(id);
            self.owned_request_id = null;
            self.request_id = null;
        }
        if (self.owned_correlation_id) |id| {
            self.allocator.free(id);
            self.owned_correlation_id = null;
            self.correlation_id = null;
        }

        for (self.dependency_owned_values.items) |item| {
            self.allocator.free(item);
        }
        self.dependency_owned_values.deinit(self.allocator);
        self.dependency_values.deinit(self.allocator);

        for (self.dependency_cleanups.items) |cleanup| {
            self.allocator.free(cleanup.key);
            cleanup.payload_deinit(cleanup.payload, self.allocator);
        }
        self.dependency_cleanups.deinit(self.allocator);

        self.validation_issues.deinit(self.allocator);
        self.background_tasks.deinit();
        for (self.synthetic_headers.items) |hdr| {
            self.allocator.free(hdr.name);
            self.allocator.free(hdr.value);
        }
        self.synthetic_headers.deinit(self.allocator);

        self.path_params.deinit(self.allocator);
        self.query_params.deinit(self.allocator);
    }

    pub fn setStateBorrowed(self: *Request, key: []const u8, value: anytype) !void {
        try self.state.setBorrowed(key, state_store.Store.erasePointer(value));
    }

    pub fn setStateOwned(self: *Request, key: []const u8, value: anytype, cleanup: anytype) !void {
        try self.state.setOwned(
            key,
            state_store.Store.erasePointer(value),
            state_store.Store.normalizeCleanup(cleanup),
        );
    }

    pub fn removeState(self: *Request, key: []const u8) bool {
        return self.state.remove(key);
    }

    pub fn stateAs(self: *Request, comptime Ptr: type, key: []const u8) ?Ptr {
        return self.state.getAs(Ptr, key);
    }

    pub fn attachAppState(self: *Request, app_state: *state_store.Store) void {
        self.app_state = app_state;
    }

    pub fn appStateAs(self: *Request, comptime Ptr: type, key: []const u8) ?Ptr {
        const store = self.app_state orelse return null;
        return store.getAs(Ptr, key);
    }

    pub fn attachDependencyOverrideLookup(
        self: *Request,
        ctx: ?*anyopaque,
        lookup: ?DependencyOverrideLookupFn,
    ) void {
        self.dependency_override_ctx = ctx;
        self.dependency_override_lookup = lookup;
    }

    pub fn dependencyOverride(self: *const Request, key: []const u8) ?DependencyOverride {
        const lookup = self.dependency_override_lookup orelse return null;
        return lookup(self.dependency_override_ctx, key);
    }

    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.synthetic_headers.items) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, name)) return hdr.value;
        }
        return null;
    }

    pub fn cookie(self: *const Request, key: []const u8) ?[]const u8 {
        const cookie_header = self.header("cookie") orelse return null;
        var pairs = std.mem.splitScalar(u8, cookie_header, ';');
        while (pairs.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " \t");
            if (trimmed.len == 0) continue;
            const eq_idx = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const name = trimmed[0..eq_idx];
            const value = trimmed[eq_idx + 1 ..];
            if (std.mem.eql(u8, name, key)) return value;
        }
        return null;
    }

    pub fn cookieAs(self: *Request, comptime T: type, key: []const u8) !T {
        return self.resolveTypedValue(T, self.cookie(key), .cookie, key);
    }

    pub fn setPathParam(self: *Request, key: []const u8, value: []const u8) !void {
        try self.path_params.put(self.allocator, key, value);
    }

    pub fn param(self: *const Request, key: []const u8) ?[]const u8 {
        return self.path_params.get(key);
    }

    pub fn queryParam(self: *const Request, key: []const u8) ?[]const u8 {
        return self.query_params.get(key);
    }

    pub fn queryParamsAllLeaky(self: *Request, key: []const u8) ![]const []const u8 {
        var values: std.ArrayList([]const u8) = .empty;
        errdefer values.deinit(self.arena.allocator());

        if (self.query.len == 0) return &.{};

        var pairs = std.mem.splitScalar(u8, self.query, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            if (std.mem.indexOfScalar(u8, pair, '=')) |idx| {
                const decoded_key = try self.decodeFormComponentLeaky(pair[0..idx]);
                if (!std.mem.eql(u8, decoded_key, key)) continue;
                const decoded_value = try self.decodeFormComponentLeaky(pair[idx + 1 ..]);
                try values.append(self.arena.allocator(), decoded_value);
                continue;
            }

            const decoded_key = try self.decodeFormComponentLeaky(pair);
            if (!std.mem.eql(u8, decoded_key, key)) continue;
            try values.append(self.arena.allocator(), "");
        }

        return values.toOwnedSlice(self.arena.allocator());
    }

    pub fn queryAs(self: *Request, comptime T: type, key: []const u8) !T {
        return self.resolveTypedValue(T, self.queryParam(key), .query, key);
    }

    pub fn paramAs(self: *Request, comptime T: type, key: []const u8) !T {
        return self.resolveTypedValue(T, self.param(key), .path, key);
    }

    pub fn headerAs(self: *Request, comptime T: type, key: []const u8) !T {
        return self.resolveTypedValue(T, self.header(key), .header, key);
    }

    pub fn queryModelAsLeaky(self: *Request, comptime T: type) !T {
        return self.bindParameterModelLeaky(T, .query, false);
    }

    pub fn headerModelAsLeaky(self: *Request, comptime T: type, comptime convert_underscores: bool) !T {
        return self.bindParameterModelLeaky(T, .header, convert_underscores);
    }

    pub fn cookieModelAsLeaky(self: *Request, comptime T: type) !T {
        return self.bindParameterModelLeaky(T, .cookie, false);
    }

    pub fn bodyJson(self: *Request, comptime T: type) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, self.allocator, self.body, .{}) catch {
            try self.addValidationIssue(.{
                .location = .body,
                .field = "body",
                .message = "Invalid JSON body",
                .issue_type = "json_invalid",
                // Never echo the raw body: it may carry credentials or secrets.
                .input = null,
            });
            return error.ValidationFailed;
        };
    }

    /// Parse the JSON body into `T` with Pydantic-style validation:
    /// * syntax errors -> one `json_invalid` issue;
    /// * otherwise the document is checked against `T` and *every* problem is
    ///   reported with its field path (`loc: ["body","address","zip"]`):
    ///   `missing`, `int_type`, `string_type`, `enum`, `extra_forbidden`, ...;
    /// * unknown fields are ignored unless `T` declares
    ///   `pub const zigmund_forbid_extra = true;`.
    pub fn bodyJsonLeaky(self: *Request, comptime T: type) !T {
        const arena = self.arena.allocator();
        const tree = std.json.parseFromSliceLeaky(std.json.Value, arena, self.body, .{}) catch {
            try self.addValidationIssue(.{
                .location = .body,
                .field = "body",
                .message = "Invalid JSON body",
                .issue_type = "json_invalid",
                // Never echo the raw body: it may carry credentials or secrets.
                .input = null,
            });
            return error.ValidationFailed;
        };
        const before = self.validation_issues.items.len;
        try self.validateJsonShape(T, tree, "");
        if (self.validation_issues.items.len > before) return error.ValidationFailed;

        return std.json.parseFromValueLeaky(T, arena, tree, .{
            .ignore_unknown_fields = !forbidsExtra(T),
        }) catch {
            try self.addValidationIssue(.{
                .location = .body,
                .field = "body",
                .message = "Input does not match the expected schema",
                .issue_type = "model_type",
                .input = null,
            });
            return error.ValidationFailed;
        };
    }

    fn forbidsExtra(comptime T: type) bool {
        const Base = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
        if (@typeInfo(Base) != .@"struct") return false;
        return @hasDecl(Base, "zigmund_forbid_extra") and Base.zigmund_forbid_extra;
    }

    fn jsonFieldPath(self: *Request, parent: []const u8, child: []const u8) ![]const u8 {
        if (parent.len == 0) return child;
        return self.arena.allocator().print("{s}.{s}", .{ parent, child });
    }

    fn addShapeIssue(self: *Request, path: []const u8, message: []const u8, issue_type: []const u8) !void {
        try self.addValidationIssue(.{
            .location = .body,
            .field = if (path.len == 0) "body" else path,
            .message = message,
            .issue_type = issue_type,
            .input = null,
        });
    }

    /// Walks `value` against the Zig type `T`, recording every mismatch.
    /// Types with custom JSON parsing (`jsonParse`/`jsonParseFromValue`),
    /// unions and `std.json.Value` are left to the std parser.
    fn validateJsonShape(self: *Request, comptime T: type, value: std.json.Value, path: []const u8) !void {
        if (T == std.json.Value) return;
        switch (@typeInfo(T)) {
            .optional => |opt| {
                if (value == .null) return;
                return self.validateJsonShape(opt.child, value, path);
            },
            .bool => if (value != .bool) try self.addShapeIssue(path, "Input should be a valid boolean", "bool_type"),
            .int => switch (value) {
                .integer => |i| if (std.math.cast(T, i) == null) try self.addShapeIssue(path, "Input is out of range for this integer", "int_range"),
                .number_string => |n| _ = std.fmt.parseInt(T, n, 10) catch try self.addShapeIssue(path, "Input should be a valid integer", "int_type"),
                else => try self.addShapeIssue(path, "Input should be a valid integer", "int_type"),
            },
            .float => switch (value) {
                .integer, .float, .number_string => {},
                else => try self.addShapeIssue(path, "Input should be a valid number", "float_type"),
            },
            .@"enum" => |info| {
                if (@hasDecl(T, "jsonParse") or @hasDecl(T, "jsonParseFromValue")) return;
                switch (value) {
                    .string => |str| if (std.meta.stringToEnum(T, str) == null) try self.addShapeIssue(path, "Input should be one of the allowed values", "enum"),
                    .integer => if (info.mode == .nonexhaustive) {} else try self.addShapeIssue(path, "Input should be one of the allowed values", "enum"),
                    else => try self.addShapeIssue(path, "Input should be one of the allowed values", "enum"),
                }
            },
            .pointer => |ptr| {
                if (ptr.size != .slice) return;
                if (ptr.child == u8) {
                    if (value != .string) try self.addShapeIssue(path, "Input should be a valid string", "string_type");
                    return;
                }
                if (value != .array) return self.addShapeIssue(path, "Input should be a valid list", "list_type");
                for (value.array.items, 0..) |item, idx| {
                    var idx_buf: [20]u8 = undefined;
                    const idx_str = try std.fmt.bufPrint(&idx_buf, "{d}", .{idx});
                    const item_path = try self.jsonFieldPath(path, try self.arena.allocator().dupe(u8, idx_str));
                    try self.validateJsonShape(ptr.child, item, item_path);
                }
            },
            .@"struct" => |info| {
                if (@hasDecl(T, "jsonParse") or @hasDecl(T, "jsonParseFromValue")) return;
                if (info.is_tuple) return;
                if (value != .object) return self.addShapeIssue(path, "Input should be a valid object", "model_type");
                const object = value.object;
                inline for (reflect.fields(T)) |field| {
                    const field_path = try self.jsonFieldPath(path, field.name);
                    if (object.get(field.name)) |child| {
                        try self.validateJsonShape(field.type, child, field_path);
                    } else if (field.default_value_ptr == null and @typeInfo(field.type) != .optional) {
                        try self.addShapeIssue(field_path, "Field required", "missing");
                    }
                }
                if (@hasDecl(T, "zigmund_forbid_extra") and T.zigmund_forbid_extra) {
                    var it = object.iterator();
                    outer: while (it.next()) |entry| {
                        inline for (reflect.fields(T)) |field| {
                            if (std.mem.eql(u8, entry.key_ptr.*, field.name)) continue :outer;
                        }
                        try self.addShapeIssue(try self.jsonFieldPath(path, entry.key_ptr.*), "Extra inputs are not permitted", "extra_forbidden");
                    }
                }
            },
            else => {},
        }
    }

    pub fn formField(self: *Request, key: []const u8) !?[]const u8 {
        if (self.isMultipartFormData()) {
            const parts = try self.multipartPartsLeaky();
            for (parts) |part| {
                if (!std.mem.eql(u8, part.name, key)) continue;
                return part.data;
            }
            return null;
        }

        var pairs = std.mem.splitScalar(u8, self.body, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;

            const eq_idx = std.mem.indexOfScalar(u8, pair, '=') orelse {
                const decoded_key = try self.decodeFormComponentLeaky(pair);
                if (std.mem.eql(u8, decoded_key, key)) return "";
                continue;
            };

            const decoded_key = try self.decodeFormComponentLeaky(pair[0..eq_idx]);
            if (!std.mem.eql(u8, decoded_key, key)) continue;

            const value = pair[eq_idx + 1 ..];
            return try self.decodeFormComponentLeaky(value);
        }
        return null;
    }

    pub fn formAsLeaky(self: *Request, comptime T: type) !T {
        switch (@typeInfo(T)) {
            .@"struct" => {
                var out: T = undefined;
                inline for (reflect.fields(T)) |field| {
                    const raw_value = self.formField(field.name) catch {
                        try self.failValidation(.body, field.name, "Invalid form encoding", "form_invalid", self.body);
                        return error.ValidationFailed;
                    };

                    if (raw_value) |raw| {
                        const parsed = parseFormValue(field.type, raw) catch {
                            try self.failValidation(.body, field.name, "Invalid value", "type_error", raw);
                            return error.ValidationFailed;
                        };
                        @field(out, field.name) = parsed;
                    } else {
                        if (field.default_value_ptr) |default_ptr| {
                            const typed_default: *const field.type = @ptrCast(@alignCast(default_ptr));
                            @field(out, field.name) = typed_default.*;
                        } else if (@typeInfo(field.type) == .optional) {
                            @field(out, field.name) = null;
                        } else {
                            try self.failValidation(.body, field.name, "Field required", "missing", null);
                            return error.ValidationFailed;
                        }
                    }
                }
                return out;
            },
            else => {
                const decoded = self.decodeFormComponentLeaky(self.body) catch {
                    try self.failValidation(.body, "body", "Invalid form encoding", "form_invalid", self.body);
                    return error.ValidationFailed;
                };
                return parseFormValue(T, decoded) catch {
                    try self.failValidation(.body, "body", "Invalid value", "type_error", decoded);
                    return error.ValidationFailed;
                };
            },
        }
    }

    pub fn fileAs(self: *Request, comptime T: type) !T {
        return self.fileAsWithMediaType(T, null);
    }

    pub fn fileAsWithMediaType(self: *Request, comptime T: type, expected_file_media: ?[]const u8) !T {
        if (comptime isUploadFileSliceType(T)) {
            if (self.isMultipartFormData()) {
                const parts = try self.resolveAllMultipartFileParts();
                for (parts) |part| try self.validateFileMediaType(expected_file_media, part.content_type);
                return self.coerceUploadFileSliceOutput(T, parts);
            }

            const raw_content_type = self.header("content-type");
            try self.validateFileMediaType(expected_file_media, raw_content_type);
            return self.coerceSingleUploadFileSliceOutput(T, self.body, raw_content_type);
        }

        if (self.isMultipartFormData()) {
            const part = try self.resolveMultipartFilePart();
            try self.validateFileMediaType(expected_file_media, part.content_type);
            return self.coerceFileOutput(T, part.data, part.filename, part.content_type);
        }

        const raw_content_type = self.header("content-type");
        try self.validateFileMediaType(expected_file_media, raw_content_type);
        return self.coerceFileOutput(T, self.body, null, raw_content_type);
    }

    fn validateFileMediaType(self: *Request, expected_file_media: ?[]const u8, actual_media: ?[]const u8) !void {
        const expected = expected_file_media orelse return;
        if (std.ascii.eqlIgnoreCase(expected, "application/octet-stream")) return;

        if (actual_media) |actual| {
            if (contentTypeMatches(actual, expected)) return;
        } else {
            // When no content type is provided, keep backward-compatible behavior.
            return;
        }

        try self.addValidationIssue(.{
            .location = .body,
            .field = "file",
            .message = "Unsupported media type",
            .issue_type = "unsupported_media_type",
            .input = if (actual_media) |actual| actual else "(missing)",
        });
        return error.UnsupportedMediaType;
    }

    fn isUploadFileSliceType(comptime T: type) bool {
        if (@typeInfo(T) != .pointer) return false;
        const ptr = @typeInfo(T).pointer;
        return ptr.size == .slice and ptr.child == UploadFile;
    }

    fn coerceFileOutput(
        self: *Request,
        comptime T: type,
        data: []const u8,
        filename: ?[]const u8,
        content_type: ?[]const u8,
    ) !T {
        switch (@typeInfo(T)) {
            .pointer => |ptr| {
                if (ptr.size != .slice or ptr.child != u8) {
                    try self.addValidationIssue(.{
                        .location = .body,
                        .field = "file",
                        .message = "Unsupported file target type",
                        .issue_type = "type_error",
                    });
                    return error.ValidationFailed;
                }

                if (ptr.attrs.@"const") return data;
                return try self.arena.allocator().dupe(u8, data);
            },
            .@"struct" => {
                if (T == UploadFile) {
                    return .{
                        .filename = filename,
                        .content_type = content_type,
                        .data = data,
                    };
                }
                try self.addValidationIssue(.{
                    .location = .body,
                    .field = "file",
                    .message = "Unsupported file target type",
                    .issue_type = "type_error",
                });
                return error.ValidationFailed;
            },
            else => {
                try self.addValidationIssue(.{
                    .location = .body,
                    .field = "file",
                    .message = "Unsupported file target type",
                    .issue_type = "type_error",
                });
                return error.ValidationFailed;
            },
        }
    }

    fn coerceUploadFileSliceOutput(self: *Request, comptime T: type, parts: []const MultipartPart) !T {
        const out = try self.arena.allocator().alloc(UploadFile, parts.len);
        for (parts, 0..) |part, idx| {
            out[idx] = .{
                .filename = part.filename,
                .content_type = part.content_type,
                .data = part.data,
            };
        }
        return out;
    }

    fn coerceSingleUploadFileSliceOutput(
        self: *Request,
        comptime T: type,
        data: []const u8,
        content_type: ?[]const u8,
    ) !T {
        const out = try self.arena.allocator().alloc(UploadFile, 1);
        out[0] = .{
            .filename = null,
            .content_type = content_type,
            .data = data,
        };
        return out;
    }

    pub fn setDependencyValue(self: *Request, key: []const u8, value: []const u8) !void {
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);

        try self.dependency_owned_values.append(self.allocator, owned_value);
        try self.dependency_values.put(self.allocator, key, owned_value);
    }

    pub fn setDependencyValueBorrowed(self: *Request, key: []const u8, value: []const u8) !void {
        try self.dependency_values.put(self.allocator, key, value);
    }

    pub fn registerDependencyCleanup(
        self: *Request,
        key: []const u8,
        value: []const u8,
        cleanup: DependencyCleanupFn,
    ) !void {
        const payload = try self.allocator.create(RawDependencyCleanupPayload);
        errdefer self.allocator.destroy(payload);

        payload.value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(payload.value);
        payload.cleanup = cleanup;

        try self.registerCleanupEntry(key, payload, runRawDependencyCleanup, deinitRawDependencyCleanupPayload);
    }

    pub fn registerAutoDependencyCleanup(self: *Request, comptime T: type, key: []const u8, value: T) !void {
        if (!comptime supportsAutoDependencyCleanup(T)) {
            @compileError("automatic dependency cleanup requires a zigmund_cleanup, deinit, or close method");
        }

        const Cleanup = struct {
            fn run(req: *Request, cleanup_key: []const u8, payload: ?*anyopaque, allocator: std.mem.Allocator) anyerror!void {
                _ = cleanup_key;
                const typed: *T = @ptrCast(@alignCast(payload orelse return));
                return callAutoDependencyCleanup(T, typed, req, allocator);
            }

            fn deinitPayload(payload: ?*anyopaque, allocator: std.mem.Allocator) void {
                const typed: *T = @ptrCast(@alignCast(payload orelse return));
                allocator.destroy(typed);
            }
        };

        const payload = try self.allocator.create(T);
        errdefer self.allocator.destroy(payload);
        payload.* = value;

        try self.registerCleanupEntry(key, payload, Cleanup.run, Cleanup.deinitPayload);
    }

    pub fn runDependencyCleanups(self: *Request, allocator: std.mem.Allocator) !void {
        if (self.dependency_cleanups_ran) return;
        self.dependency_cleanups_ran = true;

        var first_err: ?anyerror = null;
        var idx = self.dependency_cleanups.items.len;
        while (idx > 0) {
            idx -= 1;
            const cleanup = self.dependency_cleanups.items[idx];
            cleanup.run(self, cleanup.key, cleanup.payload, allocator) catch |err| {
                std.log.debug("dependency cleanup failed for '{s}': {s}", .{ cleanup.key, @errorName(err) });
                if (first_err == null) first_err = err;
            };
        }
        if (first_err) |err| return err;
    }

    fn registerCleanupEntry(
        self: *Request,
        key: []const u8,
        payload: ?*anyopaque,
        run: DependencyCleanupRunFn,
        payload_deinit: DependencyCleanupPayloadDeinitFn,
    ) !void {
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);

        try self.dependency_cleanups.append(self.allocator, .{
            .key = owned_key,
            .payload = payload,
            .run = run,
            .payload_deinit = payload_deinit,
        });
    }

    fn runRawDependencyCleanup(
        req: *Request,
        key: []const u8,
        payload: ?*anyopaque,
        allocator: std.mem.Allocator,
    ) anyerror!void {
        const typed: *RawDependencyCleanupPayload = @ptrCast(@alignCast(payload orelse return));
        return typed.cleanup(req, key, typed.value, allocator);
    }

    fn deinitRawDependencyCleanupPayload(payload: ?*anyopaque, allocator: std.mem.Allocator) void {
        const typed: *RawDependencyCleanupPayload = @ptrCast(@alignCast(payload orelse return));
        allocator.free(typed.value);
        allocator.destroy(typed);
    }

    const AutoCleanupCallKind = enum {
        value_only,
        value_with_allocator,
        value_with_request_allocator,
        pointer_only,
        pointer_with_allocator,
        pointer_with_request_allocator,
    };

    const AutoCleanupSpec = struct {
        decl_name: []const u8,
        call_kind: AutoCleanupCallKind,
    };

    pub fn supportsAutoDependencyCleanup(comptime T: type) bool {
        return autoCleanupSpecFor(T, T) != null or
            (autoCleanupPointeeType(T) != null and autoCleanupSpecFor(T, autoCleanupPointeeType(T).?) != null);
    }

    fn callAutoDependencyCleanup(
        comptime T: type,
        value: *T,
        req: *Request,
        allocator: std.mem.Allocator,
    ) anyerror!void {
        if (comptime autoCleanupSpecFor(T, T)) |spec| {
            return invokeAutoCleanup(T, T, value, req, allocator, spec);
        }
        if (comptime autoCleanupPointeeType(T)) |Owner| {
            if (comptime autoCleanupSpecFor(T, Owner)) |spec| {
                return invokeAutoCleanup(T, Owner, value, req, allocator, spec);
            }
        }
        unreachable;
    }

    fn invokeAutoCleanup(
        comptime T: type,
        comptime Owner: type,
        value: *T,
        req: *Request,
        allocator: std.mem.Allocator,
        comptime spec: AutoCleanupSpec,
    ) anyerror!void {
        const cleanup = @field(Owner, spec.decl_name);
        switch (spec.call_kind) {
            .value_only => try finishAutoCleanupCall(@call(.auto, cleanup, .{value.*})),
            .value_with_allocator => try finishAutoCleanupCall(@call(.auto, cleanup, .{ value.*, allocator })),
            .value_with_request_allocator => try finishAutoCleanupCall(@call(.auto, cleanup, .{ value.*, req, allocator })),
            .pointer_only => try finishAutoCleanupCall(@call(.auto, cleanup, .{value})),
            .pointer_with_allocator => try finishAutoCleanupCall(@call(.auto, cleanup, .{ value, allocator })),
            .pointer_with_request_allocator => try finishAutoCleanupCall(@call(.auto, cleanup, .{ value, req, allocator })),
        }
    }

    fn finishAutoCleanupCall(result: anytype) anyerror!void {
        const ResultType = @TypeOf(result);
        if (@typeInfo(ResultType) == .error_union) {
            try result;
            return;
        }
    }

    fn autoCleanupSpecFor(comptime T: type, comptime Owner: type) ?AutoCleanupSpec {
        if (!isAutoCleanupOwnerType(Owner)) return null;

        inline for ([_][]const u8{ "zigmund_cleanup", "deinit", "close" }) |decl_name| {
            if (!@hasDecl(Owner, decl_name)) continue;
            const FnType = @TypeOf(@field(Owner, decl_name));
            if (autoCleanupCallKind(FnType, T)) |call_kind| {
                return .{
                    .decl_name = decl_name,
                    .call_kind = call_kind,
                };
            }
        }
        return null;
    }

    fn autoCleanupCallKind(comptime FnType: type, comptime T: type) ?AutoCleanupCallKind {
        if (@typeInfo(FnType) != .@"fn") return null;
        const info = @typeInfo(FnType).@"fn";
        const ReturnType = info.return_type orelse return null;
        if (!isVoidLikeType(ReturnType)) return null;

        if (info.param_types.len == 1 and info.param_types[0] == T) return .value_only;
        if (info.param_types.len == 2 and info.param_types[0] == T and info.param_types[1] == std.mem.Allocator) {
            return .value_with_allocator;
        }
        if (info.param_types.len == 3 and
            info.param_types[0] == T and
            info.param_types[1] == *Request and
            info.param_types[2] == std.mem.Allocator)
        {
            return .value_with_request_allocator;
        }

        if (isPointerType(T)) return null;

        if (info.param_types.len == 1 and info.param_types[0] == *T) return .pointer_only;
        if (info.param_types.len == 2 and info.param_types[0] == *T and info.param_types[1] == std.mem.Allocator) {
            return .pointer_with_allocator;
        }
        if (info.param_types.len == 3 and
            info.param_types[0] == *T and
            info.param_types[1] == *Request and
            info.param_types[2] == std.mem.Allocator)
        {
            return .pointer_with_request_allocator;
        }
        return null;
    }

    fn autoCleanupPointeeType(comptime T: type) ?type {
        if (@typeInfo(T) != .pointer) return null;
        const child = @typeInfo(T).pointer.child;
        if (!isAutoCleanupOwnerType(child)) return null;
        return child;
    }

    fn isAutoCleanupOwnerType(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum", .@"opaque" => true,
            else => false,
        };
    }

    fn isVoidLikeType(comptime T: type) bool {
        if (T == void) return true;
        if (@typeInfo(T) != .error_union) return false;
        return @typeInfo(T).error_union.payload == void;
    }

    fn isPointerType(comptime T: type) bool {
        return @typeInfo(T) == .pointer;
    }

    pub fn setRequestId(self: *Request, request_id: []const u8) !void {
        const owned = try self.allocator.dupe(u8, request_id);
        errdefer self.allocator.free(owned);

        if (self.owned_request_id) |current| {
            self.allocator.free(current);
        }

        self.owned_request_id = owned;
        self.request_id = owned;
        self.request_id_inline_len = 0;
    }

    pub fn setRequestIdBorrowed(self: *Request, request_id: []const u8) void {
        if (self.owned_request_id) |current| {
            self.allocator.free(current);
            self.owned_request_id = null;
        }
        self.request_id = request_id;
        self.request_id_inline_len = 0;
    }

    pub fn setRequestIdInline(self: *Request, request_id: []const u8) !void {
        if (request_id.len > self.request_id_inline.len) return error.RequestIdTooLong;
        if (self.owned_request_id) |current| {
            self.allocator.free(current);
            self.owned_request_id = null;
        }
        @memcpy(self.request_id_inline[0..request_id.len], request_id);
        self.request_id_inline_len = request_id.len;
        self.request_id = self.request_id_inline[0..request_id.len];
    }

    pub fn requestId(self: *const Request) ?[]const u8 {
        return self.request_id;
    }

    pub fn correlationId(self: *const Request) ?[]const u8 {
        return self.correlation_id;
    }

    pub fn setCorrelationId(self: *Request, id: []const u8) !void {
        const owned = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned);

        if (self.owned_correlation_id) |current| {
            self.allocator.free(current);
        }

        self.owned_correlation_id = owned;
        self.correlation_id = owned;
        self.correlation_id_inline_len = 0;
    }

    pub fn setCorrelationIdBorrowed(self: *Request, id: []const u8) void {
        if (self.owned_correlation_id) |current| {
            self.allocator.free(current);
            self.owned_correlation_id = null;
        }
        self.correlation_id = id;
        self.correlation_id_inline_len = 0;
    }

    pub fn setCorrelationIdInline(self: *Request, id: []const u8) !void {
        if (id.len > self.correlation_id_inline.len) return error.CorrelationIdTooLong;
        if (self.owned_correlation_id) |current| {
            self.allocator.free(current);
            self.owned_correlation_id = null;
        }
        @memcpy(self.correlation_id_inline[0..id.len], id);
        self.correlation_id_inline_len = id.len;
        self.correlation_id = self.correlation_id_inline[0..id.len];
    }

    pub fn setPeerAddress(self: *Request, peer_address: std.Io.net.IpAddress) void {
        self.peer_address = peer_address;
    }

    pub fn peerAddress(self: *const Request) ?std.Io.net.IpAddress {
        return self.peer_address;
    }

    pub fn dependency(self: *const Request, key: []const u8) ?[]const u8 {
        return self.dependency_values.get(key);
    }

    pub fn validationIssues(self: *const Request) []const ValidationIssue {
        return self.validation_issues.items;
    }

    pub fn hasValidationIssues(self: *const Request) bool {
        return self.validation_issues.items.len != 0;
    }

    pub fn backgroundTasks(self: *Request) *BackgroundTasks {
        return &self.background_tasks;
    }

    pub fn runBackgroundTasks(self: *Request) !void {
        if (self.background_tasks_ran) return;
        self.background_tasks_ran = true;
        try self.background_tasks.runAll();
    }

    fn splitTarget(target: []const u8) struct { path: []const u8, query: []const u8 } {
        if (std.mem.indexOfScalar(u8, target, '?')) |idx| {
            return .{ .path = target[0..idx], .query = target[idx + 1 ..] };
        }
        return .{ .path = target, .query = "" };
    }

    fn storeHeaderOwned(self: *Request, name: []const u8, value: []const u8) !void {
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        try self.synthetic_headers.append(self.allocator, .{
            .name = owned_name,
            .value = owned_value,
        });
    }

    fn storeSyntheticHeaders(self: *Request, headers: []const std.http.Header) !void {
        for (headers) |hdr| {
            try self.storeHeaderOwned(hdr.name, hdr.value);
        }
    }

    fn storeRawHeaders(self: *Request, raw: *std.http.Server.Request) !void {
        var it = raw.iterateHeaders();
        while (it.next()) |hdr| {
            try self.storeHeaderOwned(hdr.name, hdr.value);
        }
    }

    fn parseQueryParams(self: *Request) !void {
        if (self.query.len == 0) return;

        var pairs = std.mem.splitScalar(u8, self.query, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            if (std.mem.indexOfScalar(u8, pair, '=')) |idx| {
                const key = try self.decodeFormComponentLeaky(pair[0..idx]);
                const value = try self.decodeFormComponentLeaky(pair[idx + 1 ..]);
                if (key.len == 0) continue;
                try self.query_params.put(self.allocator, key, value);
            } else {
                const decoded_key = try self.decodeFormComponentLeaky(pair);
                if (decoded_key.len == 0) continue;
                try self.query_params.put(self.allocator, decoded_key, "");
            }
        }
    }

    fn readBodyFromRaw(self: *Request, max_len: usize) BodyError!void {
        const raw = self.raw orelse return;
        if (!raw.head.method.requestHasBody()) return;
        // RFC 9112 §6.3 (rule 7): a request with neither Content-Length nor
        // Transfer-Encoding has a zero-length body. Without this check the
        // reader would wait for EOF and time out with 408.
        if (raw.head.content_length == null and raw.head.transfer_encoding == .none) return;

        var read_buffer: [8192]u8 = undefined;
        const reader = try raw.readerExpectContinue(&read_buffer);
        const body = reader.allocRemaining(self.allocator, .limited(max_len)) catch |err| switch (err) {
            error.StreamTooLong => return error.BodyTooLarge,
            error.ReadFailed => return error.BodyReadTimeout,
            else => return err,
        };
        self.owned_body = body;
        self.body = body;
    }

    fn isMultipartFormData(self: *const Request) bool {
        const content_type = self.header("content-type") orelse return false;
        return startsWithIgnoreCase(content_type, "multipart/form-data");
    }

    fn resolveMultipartFilePart(self: *Request) !MultipartPart {
        const file_parts = try self.resolveAllMultipartFileParts();
        return file_parts[0];
    }

    fn resolveAllMultipartFileParts(self: *Request) ![]const MultipartPart {
        const parts = self.multipartPartsLeaky() catch {
            try self.addValidationIssue(.{
                .location = .body,
                .field = "file",
                .message = "Invalid multipart body",
                .issue_type = "multipart_invalid",
                // Never echo the raw body: it may carry credentials or secrets.
                .input = null,
            });
            return error.ValidationFailed;
        };

        var file_parts: std.ArrayList(MultipartPart) = .empty;
        errdefer file_parts.deinit(self.arena.allocator());

        for (parts) |part| {
            if (part.filename != null) {
                try file_parts.append(self.arena.allocator(), part);
            }
        }

        if (file_parts.items.len == 0) {
            for (parts) |part| {
                if (std.mem.eql(u8, part.name, "file")) {
                    try file_parts.append(self.arena.allocator(), part);
                }
            }
        }

        if (file_parts.items.len != 0) {
            return try file_parts.toOwnedSlice(self.arena.allocator());
        }

        try self.addValidationIssue(.{
            .location = .body,
            .field = "file",
            .message = "Field required",
            .issue_type = "missing",
        });
        return error.ValidationFailed;
    }

    /// Upper bound on multipart parts per request (form-field flooding guard).
    pub const max_multipart_parts: usize = 1024;

    fn multipartPartsLeaky(self: *Request) ![]const MultipartPart {
        // Parsed once per request; every form/file accessor reuses it.
        if (self.multipart_cache) |cached| return cached;
        const parts = try self.parseMultipartPartsLeaky();
        self.multipart_cache = parts;
        return parts;
    }

    fn parseMultipartPartsLeaky(self: *Request) ![]const MultipartPart {
        const boundary = self.multipartBoundary() orelse return error.MissingMultipartBoundary;
        const boundary_marker = try self.arena.allocator().print("--{s}", .{boundary});
        const part_delimiter = try self.arena.allocator().print("\r\n--{s}", .{boundary});

        if (!std.mem.startsWith(u8, self.body, boundary_marker)) return error.InvalidMultipartBody;

        var cursor: usize = boundary_marker.len;
        var parts: std.ArrayList(MultipartPart) = .empty;
        errdefer parts.deinit(self.arena.allocator());

        while (cursor <= self.body.len) {
            if (std.mem.startsWith(u8, self.body[cursor..], "--")) {
                return try parts.toOwnedSlice(self.arena.allocator());
            }

            if (!std.mem.startsWith(u8, self.body[cursor..], "\r\n")) return error.InvalidMultipartBody;
            cursor += 2;

            const header_end_rel = std.mem.indexOf(u8, self.body[cursor..], "\r\n\r\n") orelse return error.InvalidMultipartBody;
            const header_blob = self.body[cursor .. cursor + header_end_rel];
            cursor += header_end_rel + 4;

            if (parts.items.len >= max_multipart_parts) return error.TooManyMultipartParts;
            var part = try parseMultipartHeaders(header_blob);
            const body_end_rel = std.mem.indexOf(u8, self.body[cursor..], part_delimiter) orelse return error.InvalidMultipartBody;
            part.data = self.body[cursor .. cursor + body_end_rel];
            try parts.append(self.arena.allocator(), part);

            cursor += body_end_rel + 2;
            if (!std.mem.startsWith(u8, self.body[cursor..], boundary_marker)) return error.InvalidMultipartBody;
            cursor += boundary_marker.len;
        }

        return error.InvalidMultipartBody;
    }

    fn multipartBoundary(self: *const Request) ?[]const u8 {
        const content_type = self.header("content-type") orelse return null;

        var parts = std.mem.splitScalar(u8, content_type, ';');
        const media_type = std.mem.trim(u8, parts.next() orelse return null, " \t");
        if (!std.ascii.eqlIgnoreCase(media_type, "multipart/form-data")) return null;

        while (parts.next()) |segment| {
            const parameter = std.mem.trim(u8, segment, " \t");
            const eq_idx = std.mem.indexOfScalar(u8, parameter, '=') orelse continue;

            const key = std.mem.trim(u8, parameter[0..eq_idx], " \t");
            if (!std.ascii.eqlIgnoreCase(key, "boundary")) continue;

            var value = std.mem.trim(u8, parameter[eq_idx + 1 ..], " \t");
            if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
                value = value[1 .. value.len - 1];
            }
            if (value.len == 0) return null;
            return value;
        }

        return null;
    }

    fn parseMultipartHeaders(headers: []const u8) !MultipartPart {
        var part: MultipartPart = .{ .name = "" };

        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const colon_idx = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const header_name = std.mem.trim(u8, line[0..colon_idx], " \t");
            const header_value = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");

            if (std.ascii.eqlIgnoreCase(header_name, "content-disposition")) {
                try parseContentDispositionHeader(header_value, &part);
            } else if (std.ascii.eqlIgnoreCase(header_name, "content-type")) {
                part.content_type = header_value;
            }
        }

        if (part.name.len == 0) return error.MultipartMissingName;
        return part;
    }

    fn parseContentDispositionHeader(value: []const u8, part: *MultipartPart) !void {
        var tokens = std.mem.splitScalar(u8, value, ';');
        const kind = std.mem.trim(u8, tokens.next() orelse return error.InvalidMultipartDisposition, " \t");
        if (!std.ascii.eqlIgnoreCase(kind, "form-data")) return error.InvalidMultipartDisposition;

        while (tokens.next()) |token| {
            const attr = std.mem.trim(u8, token, " \t");
            if (attr.len == 0) continue;

            const eq_idx = std.mem.indexOfScalar(u8, attr, '=') orelse continue;
            const key = std.mem.trim(u8, attr[0..eq_idx], " \t");
            var attr_value = std.mem.trim(u8, attr[eq_idx + 1 ..], " \t");
            if (attr_value.len >= 2 and attr_value[0] == '"' and attr_value[attr_value.len - 1] == '"') {
                attr_value = attr_value[1 .. attr_value.len - 1];
            }

            if (std.ascii.eqlIgnoreCase(key, "name")) {
                part.name = attr_value;
            } else if (std.ascii.eqlIgnoreCase(key, "filename")) {
                part.filename = attr_value;
            }
        }
    }

    fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
        if (value.len < prefix.len) return false;
        return std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
    }

    fn contentTypeMatches(actual: []const u8, expected: []const u8) bool {
        return std.ascii.eqlIgnoreCase(mediaTypeToken(actual), mediaTypeToken(expected));
    }

    fn mediaTypeToken(raw: []const u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
        return std.mem.trim(u8, raw[0..end], " \t");
    }

    fn parseScalar(comptime T: type, input: []const u8) !T {
        if (T == std.Uri) return std.Uri.parse(input);
        if (T == std.Io.net.IpAddress) return std.Io.net.IpAddress.parse(input, 0);
        if (T == std.Io.net.Ip4Address) return std.Io.net.Ip4Address.parse(input, 0);
        if (T == std.Io.net.Ip6Address) return std.Io.net.Ip6Address.parse(input, 0);

        switch (@typeInfo(T)) {
            .optional => |opt| return try parseScalar(opt.child, input),
            .int => return std.fmt.parseInt(T, input, 10),
            .comptime_int => return std.fmt.parseInt(T, input, 10),
            .float => return std.fmt.parseFloat(T, input),
            .comptime_float => return std.fmt.parseFloat(T, input),
            .bool => {
                if (std.ascii.eqlIgnoreCase(input, "true") or std.mem.eql(u8, input, "1")) return true;
                if (std.ascii.eqlIgnoreCase(input, "false") or std.mem.eql(u8, input, "0")) return false;
                return error.InvalidBoolean;
            },
            .pointer => |info| {
                if (info.size == .slice and info.child == u8) return input;
                return error.UnsupportedType;
            },
            .@"enum" => return std.meta.stringToEnum(T, input) orelse error.InvalidEnumValue,
            else => return error.UnsupportedType,
        }
    }

    fn parseFormValue(comptime T: type, raw: []const u8) !T {
        if (@typeInfo(T) == .optional) {
            const Child = @typeInfo(T).optional.child;
            if (raw.len == 0) return null;
            return try parseScalar(Child, raw);
        }
        return parseScalar(T, raw);
    }

    fn bindParameterModelLeaky(
        self: *Request,
        comptime T: type,
        comptime source: ParamModelSource,
        comptime convert_underscores: bool,
    ) !T {
        const Base = stripOptionalType(T);
        if (@typeInfo(Base) != .@"struct") return error.UnsupportedType;

        var out: Base = undefined;
        inline for (reflect.fields(Base)) |field| {
            const key = parameterModelFieldName(Base, source, field.name, convert_underscores);

            if (comptime source == .query and isRepeatedQueryFieldType(field.type)) {
                const raw_values = try self.queryParamsAllLeaky(key);
                if (raw_values.len == 0) {
                    try self.assignMissingParameterModelField(Base, field, &out, source, key);
                } else {
                    @field(out, field.name) = try self.parseRepeatedQueryField(field.type, key, raw_values);
                }
            } else {
                const raw_value = switch (source) {
                    .query => self.queryParam(key),
                    .header => self.header(key),
                    .cookie => self.cookie(key),
                };

                if (raw_value) |raw| {
                    const parsed = parseScalar(field.type, raw) catch {
                        try self.failValidation(validationLocationForModelSource(source), key, "Invalid value", "type_error", raw);
                        return error.ValidationFailed;
                    };
                    @field(out, field.name) = parsed;
                } else {
                    try self.assignMissingParameterModelField(Base, field, &out, source, key);
                }
            }
        }

        return out;
    }

    fn parseRepeatedQueryField(
        self: *Request,
        comptime T: type,
        key: []const u8,
        raw_values: []const []const u8,
    ) !T {
        const SliceType = stripOptionalType(T);
        const ptr = @typeInfo(SliceType).pointer;
        const Child = ptr.child;

        const out = try self.arena.allocator().alloc(Child, raw_values.len);
        for (raw_values, 0..) |raw, idx| {
            out[idx] = parseScalar(Child, raw) catch {
                try self.failValidation(.query, key, "Invalid value", "type_error", raw);
                return error.ValidationFailed;
            };
        }
        return out;
    }

    fn assignMissingParameterModelField(
        self: *Request,
        comptime Base: type,
        comptime field: reflect.Field,
        out: *Base,
        comptime source: ParamModelSource,
        key: []const u8,
    ) !void {
        if (field.default_value_ptr) |default_ptr| {
            const typed_default: *const field.type = @ptrCast(@alignCast(default_ptr));
            @field(out.*, field.name) = typed_default.*;
            return;
        }
        if (@typeInfo(field.type) == .optional) {
            @field(out.*, field.name) = null;
            return;
        }
        try self.failValidation(validationLocationForModelSource(source), key, "Field required", "missing", null);
        return error.ValidationFailed;
    }

    fn validationLocationForModelSource(source: ParamModelSource) ValidationLocation {
        return switch (source) {
            .query => .query,
            .header => .header,
            .cookie => .cookie,
        };
    }

    fn parameterModelFieldName(
        comptime Model: type,
        comptime source: ParamModelSource,
        comptime field_name: []const u8,
        comptime convert_underscores: bool,
    ) []const u8 {
        if (parameterModelFieldAlias(Model, source, field_name)) |alias| return alias;
        if (source != .header or !convert_underscores) return field_name;

        const Holder = struct {
            fn build() [field_name.len]u8 {
                var out: [field_name.len]u8 = undefined;
                inline for (field_name, 0..) |ch, idx| {
                    out[idx] = if (ch == '_') '-' else ch;
                }
                return out;
            }

            const value = build();
        };
        return Holder.value[0..];
    }

    fn parameterModelFieldAlias(
        comptime Model: type,
        comptime source: ParamModelSource,
        comptime field_name: []const u8,
    ) ?[]const u8 {
        const decl_name = switch (source) {
            .query => "zigmund_query_aliases",
            .header => "zigmund_header_aliases",
            .cookie => "zigmund_cookie_aliases",
        };
        return param_alias.lookupFieldAlias(Model, decl_name, field_name);
    }

    fn isRepeatedQueryFieldType(comptime T: type) bool {
        const Base = stripOptionalType(T);
        if (@typeInfo(Base) != .pointer) return false;
        const ptr = @typeInfo(Base).pointer;
        return ptr.size == .slice and ptr.child != u8;
    }

    fn stripOptionalType(comptime T: type) type {
        if (@typeInfo(T) == .optional) {
            return @typeInfo(T).optional.child;
        }
        return T;
    }

    fn decodeFormComponentLeaky(self: *Request, input: []const u8) ![]const u8 {
        if (std.mem.indexOfScalar(u8, input, '+') == null and std.mem.indexOfScalar(u8, input, '%') == null) {
            return input;
        }

        const out = try self.arena.allocator().alloc(u8, input.len);
        var in_idx: usize = 0;
        var out_idx: usize = 0;
        while (in_idx < input.len) : (in_idx += 1) {
            const ch = input[in_idx];
            switch (ch) {
                '+' => {
                    out[out_idx] = ' ';
                    out_idx += 1;
                },
                '%' => {
                    if (in_idx + 2 >= input.len) return error.InvalidPercentEncoding;
                    const hi = hexNibble(input[in_idx + 1]) orelse return error.InvalidPercentEncoding;
                    const lo = hexNibble(input[in_idx + 2]) orelse return error.InvalidPercentEncoding;
                    out[out_idx] = (hi << 4) | lo;
                    out_idx += 1;
                    in_idx += 2;
                },
                else => {
                    out[out_idx] = ch;
                    out_idx += 1;
                },
            }
        }
        return out[0..out_idx];
    }

    fn hexNibble(ch: u8) ?u8 {
        return switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => null,
        };
    }

    pub fn addValidationIssue(self: *Request, issue: ValidationIssue) !void {
        try self.validation_issues.append(self.allocator, issue);
    }

    /// Helper to add a validation issue. Used by formAsLeaky to reduce
    /// the repeated addValidationIssue + return error.ValidationFailed pattern.
    fn failValidation(
        self: *Request,
        comptime location: ValidationLocation,
        field: []const u8,
        message: []const u8,
        issue_type: []const u8,
        input: ?[]const u8,
    ) !void {
        try self.addValidationIssue(.{
            .location = location,
            .field = field,
            .message = message,
            .issue_type = issue_type,
            .input = input,
        });
    }

    /// Generic helper that eliminates duplication across cookieAs, queryAs,
    /// paramAs, and headerAs. Resolves a raw string value into a typed T,
    /// recording a validation issue when the key is missing or unparseable.
    fn resolveTypedValue(
        self: *Request,
        comptime T: type,
        raw_value: ?[]const u8,
        comptime location: ValidationLocation,
        field: []const u8,
    ) !T {
        const raw = raw_value orelse {
            if (@typeInfo(T) == .optional) return null;
            try self.addValidationIssue(.{
                .location = location,
                .field = field,
                .message = "Field required",
                .issue_type = "missing",
            });
            return error.ValidationFailed;
        };

        return parseScalar(T, raw) catch {
            try self.addValidationIssue(.{
                .location = location,
                .field = field,
                .message = "Invalid value",
                .issue_type = "type_error",
                .input = raw,
            });
            return error.ValidationFailed;
        };
    }
};

test "query parsing" {
    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/items?page=1&size=20", "");
    defer req.deinit();

    try std.testing.expectEqualStrings("1", req.queryParam("page").?);
    try std.testing.expectEqualStrings("20", req.queryParam("size").?);
}

test "typed query parsing" {
    var req = try Request.initSynthetic(std.testing.allocator, .GET, "/items?page=2&active=true", "");
    defer req.deinit();

    try std.testing.expectEqual(@as(i64, 2), try req.queryAs(i64, "page"));
    try std.testing.expectEqual(true, try req.queryAs(bool, "active"));
}
