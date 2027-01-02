const std = @import("std");
const reflect = @import("reflect.zig");
const zio = @import("../runtime/io.zig");
const types = @import("types.zig");
const response_runtime = @import("response_runtime.zig");
const param_alias = @import("param_alias.zig");
const params = @import("../params/mod.zig");
const security = @import("../security/mod.zig");
const BackgroundTasks = @import("background.zig").BackgroundTasks;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const websocket = @import("../runtime/websocket.zig");
const c = @import("c");

pub const HttpHandler = *const fn (*Request, std.mem.Allocator) anyerror!Response;

const ResolveContext = struct {
    const CachedValueDeinitFn = *const fn (?*anyopaque, std.mem.Allocator) void;

    const CachedValue = struct {
        type_name: []const u8,
        payload: ?*anyopaque,
        payload_deinit: CachedValueDeinitFn,
    };

    allocator: std.mem.Allocator,
    ws_conn: ?*websocket.Connection = null,
    stack: std.ArrayListUnmanaged([]const u8) = .empty,
    request_cache: std.StringHashMapUnmanaged(CachedValue) = .empty,

    fn init(allocator: std.mem.Allocator) ResolveContext {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *ResolveContext) void {
        var it = self.request_cache.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.payload_deinit(entry.value_ptr.payload, self.allocator);
        }
        self.request_cache.deinit(self.allocator);
        self.stack.deinit(self.allocator);
    }

    fn push(self: *ResolveContext, key: []const u8) !void {
        try self.stack.append(self.allocator, key);
    }

    fn pop(self: *ResolveContext) void {
        if (self.stack.items.len == 0) return;
        self.stack.items.len -= 1;
    }

    fn contains(self: *const ResolveContext, key: []const u8) bool {
        for (self.stack.items) |current| {
            if (std.mem.eql(u8, current, key)) return true;
        }
        return false;
    }

    fn getCached(self: *const ResolveContext, comptime T: type, key: []const u8) ?T {
        const cached = self.request_cache.get(key) orelse return null;
        if (!std.mem.eql(u8, cached.type_name, @typeName(T))) return null;
        const typed: *T = @ptrCast(@alignCast(cached.payload orelse return null));
        return typed.*;
    }

    fn setCached(self: *ResolveContext, comptime T: type, key: []const u8, value: T) !void {
        const Holder = struct {
            fn deinit(payload: ?*anyopaque, allocator: std.mem.Allocator) void {
                const typed: *T = @ptrCast(@alignCast(payload orelse return));
                allocator.destroy(typed);
            }
        };

        const owned_value = try self.allocator.create(T);
        errdefer self.allocator.destroy(owned_value);
        owned_value.* = value;

        if (self.request_cache.fetchRemove(key)) |removed| {
            removed.value.payload_deinit(removed.value.payload, self.allocator);
        }
        try self.request_cache.put(self.allocator, key, .{
            .type_name = @typeName(T),
            .payload = @ptrCast(owned_value),
            .payload_deinit = Holder.deinit,
        });
    }
};

pub fn bindHttpHandler(comptime handler: anytype) HttpHandler {
    const Handler = struct {
        fn run(req: *Request, allocator: std.mem.Allocator) anyerror!Response {
            return invokeInjected(handler, req, allocator);
        }
    };
    return Handler.run;
}

pub const WebSocketHandler = *const fn (*websocket.Connection, *Request, std.mem.Allocator) anyerror!void;

pub fn bindWebSocketHandler(comptime handler: anytype) WebSocketHandler {
    const Handler = struct {
        fn run(conn: *websocket.Connection, req: *Request, allocator: std.mem.Allocator) anyerror!void {
            return invokeWebSocketInjected(handler, conn, req, allocator);
        }
    };
    return Handler.run;
}

pub fn deriveOpenApiDependencies(comptime handler: anytype) []const types.DependencySpec {
    const HandlerType = @TypeOf(handler);
    if (@typeInfo(HandlerType) != .@"fn") return &.{};

    const count = comptime countProviderMarkers(HandlerType);
    if (count == 0) return &.{};

    const Derived = struct {
        const specs = buildProviderSpecs(HandlerType);
    };
    return &Derived.specs;
}

pub fn deriveOpenApiParameters(comptime handler: anytype) []const types.InjectedParameter {
    const HandlerType = @TypeOf(handler);
    if (@typeInfo(HandlerType) != .@"fn") return &.{};

    const count = comptime countParameterMarkers(HandlerType);
    if (count == 0) return &.{};

    const Derived = struct {
        const specs = buildParameterSpecs(HandlerType);
    };
    return &Derived.specs;
}

pub fn deriveOpenApiRequestBodies(comptime handler: anytype) []const types.InjectedRequestBody {
    const HandlerType = @TypeOf(handler);
    if (@typeInfo(HandlerType) != .@"fn") return &.{};

    const count = comptime countRequestBodyMarkers(HandlerType);
    if (count == 0) return &.{};

    const Derived = struct {
        const specs = buildRequestBodySpecs(HandlerType);
    };
    return &Derived.specs;
}

/// Returns the @typeName of the first Body parameter's inner type, or null if
/// the handler has no Body parameter.  Used by the OpenAPI generator to detect
/// when the same struct type appears in both request-body and response-model
/// positions so that it can emit distinct Input/Output schemas.
pub fn deriveRequestBodyTypeName(comptime handler: anytype) ?[]const u8 {
    const HandlerType = @TypeOf(handler);
    if (@typeInfo(HandlerType) != .@"fn") return null;
    return comptime findBodyTypeName(HandlerType);
}

fn findBodyTypeName(comptime HandlerType: type) ?[]const u8 {
    const fn_info = @typeInfo(HandlerType).@"fn";
    inline for (fn_info.param_types) |param_type| {
        if (param_type) |ParamType| {
            if (isContainerType(ParamType) and
                @hasDecl(ParamType, "Location") and
                @hasDecl(ParamType, "ValueType") and
                @hasDecl(ParamType, "options") and
                @hasField(ParamType, "value"))
            {
                if (ParamType.Location == .body) return @typeName(ParamType.ValueType);
            }
        }
    }
    return null;
}

// NOTE (audit #21): `invokeInjected` and `invokeWebSocketInjected` below are
// intentionally kept as separate functions despite their structural similarity.
// Key differences:
//   1. The WebSocket variant accepts an extra `conn: *websocket.Connection` parameter.
//   2. It stores `conn` into `context.ws_conn` before argument resolution so that
//      downstream resolvers can access the WebSocket connection.
//   3. Return-type adaptation uses `adaptVoidReturn` (void payload) instead of
//      `adaptReturn` (Response payload).
// Merging them into a single generic would obscure these differences and make the
// code harder to maintain, so the duplication is deliberate.
fn invokeInjected(comptime handler: anytype, req: *Request, allocator: std.mem.Allocator) anyerror!Response {
    const HandlerType = @TypeOf(handler);
    if (@typeInfo(HandlerType) != .@"fn") {
        @compileError("Injected handler must be a function");
    }

    const fn_info = @typeInfo(HandlerType).@"fn";
    const ArgsTuple = std.meta.ArgsTuple(HandlerType);
    var context = ResolveContext.init(allocator);
    defer context.deinit();

    var args: ArgsTuple = undefined;
    inline for (fn_info.param_types, 0..) |param_type, idx| {
        const ParamType = param_type orelse @compileError("Handler parameters must have concrete types");
        @field(args, std.fmt.comptimePrint("{d}", .{idx})) = try resolveArg(ParamType, req, allocator, &context);
    }

    const result = @call(.auto, handler, args);
    return adaptReturn(HandlerType, result, req, allocator);
}

fn invokeWebSocketInjected(
    comptime handler: anytype,
    conn: *websocket.Connection,
    req: *Request,
    allocator: std.mem.Allocator,
) anyerror!void {
    const HandlerType = @TypeOf(handler);
    if (@typeInfo(HandlerType) != .@"fn") {
        @compileError("Injected websocket handler must be a function");
    }

    const fn_info = @typeInfo(HandlerType).@"fn";
    const ArgsTuple = std.meta.ArgsTuple(HandlerType);
    var context = ResolveContext.init(allocator);
    context.ws_conn = conn;
    defer context.deinit();

    var args: ArgsTuple = undefined;
    inline for (fn_info.param_types, 0..) |param_type, idx| {
        const ParamType = param_type orelse @compileError("Websocket handler parameters must have concrete types");
        @field(args, std.fmt.comptimePrint("{d}", .{idx})) = try resolveArg(ParamType, req, allocator, &context);
    }

    const result = @call(.auto, handler, args);
    return adaptVoidReturn(HandlerType, result);
}

fn resolveArg(
    comptime ParamType: type,
    req: *Request,
    allocator: std.mem.Allocator,
    context: *ResolveContext,
) anyerror!ParamType {
    if (ParamType == *websocket.Connection) {
        return context.ws_conn orelse error.WebSocketConnectionUnavailable;
    }
    if (ParamType == *Request) return req;
    if (ParamType == *BackgroundTasks) return req.backgroundTasks();
    if (ParamType == std.mem.Allocator) return allocator;

    if (comptime isParamMarkerType(ParamType)) {
        return try resolveParamMarker(ParamType, req);
    }

    if (comptime isProviderMarkerType(ParamType)) {
        return try resolveProviderMarker(ParamType, req, allocator, context);
    }

    @compileError(
        "Unsupported handler parameter type `" ++ @typeName(ParamType) ++
            "`. Use *Request, *BackgroundTasks, std.mem.Allocator, Query/Path/Header/Cookie/Body/Form/File, Depends, or Security.",
    );
}

fn isParamMarkerType(comptime T: type) bool {
    if (!isContainerType(T)) return false;
    return @hasDecl(T, "Location") and @hasDecl(T, "ValueType") and @hasDecl(T, "options") and @hasField(T, "value");
}

fn resolveParamMarker(comptime Marker: type, req: *Request) anyerror!Marker {
    const location = Marker.Location;
    const ValueType = Marker.ValueType;
    const strict_mode = isStrictModeEnabled(Marker, req);

    var out: Marker = .{};

    switch (location) {
        .query => {
            if (comptime isParameterModelMarker(Marker)) {
                out.value = try req.queryModelAsLeaky(ValueType);
                return out;
            }
            const key = Marker.options.alias orelse @compileError("Query marker requires `alias` for automatic injection");
            const raw_value = req.queryParam(key);
            if (raw_value == null) {
                if (Marker.options.required) {
                    return failValidation(req, .{
                        .location = .query,
                        .field = key,
                        .message = "Field required",
                        .issue_type = "missing",
                    });
                }
                out.value = null;
                return out;
            }
            const parsed = try req.queryAs(ValueType, key);
            try validateMarkerInput(Marker, req, .query, key, raw_value, parsed, strict_mode);
            out.value = parsed;
        },
        .path => {
            const key = Marker.options.alias orelse @compileError("Path marker requires `alias` for automatic injection");
            const raw_value = req.param(key);
            const parsed = try req.paramAs(ValueType, key);
            try validateMarkerInput(Marker, req, .path, key, raw_value, parsed, strict_mode);
            out.value = parsed;
        },
        .header => {
            if (comptime isParameterModelMarker(Marker)) {
                out.value = try req.headerModelAsLeaky(ValueType, Marker.options.convert_underscores);
                return out;
            }
            const key = Marker.options.alias orelse @compileError("Header marker requires `alias` for automatic injection");
            const raw_value = req.header(key);
            const parsed = try req.headerAs(ValueType, key);
            try validateMarkerInput(Marker, req, .header, key, raw_value, parsed, strict_mode);
            out.value = parsed;
        },
        .cookie => {
            if (comptime isParameterModelMarker(Marker)) {
                out.value = try req.cookieModelAsLeaky(ValueType);
                return out;
            }
            const key = Marker.options.alias orelse @compileError("Cookie marker requires `alias` for automatic injection");
            const raw_value = req.cookie(key);
            const parsed = try req.cookieAs(ValueType, key);
            try validateMarkerInput(Marker, req, .cookie, key, raw_value, parsed, strict_mode);
            out.value = parsed;
        },
        .body => {
            try ensureBodyContentType(req, Marker.options.media_type);
            if (Marker.options.embed) {
                const Wrapper = EmbeddedBodyWrapper(ValueType);
                const wrapped = try req.bodyJsonLeaky(Wrapper);
                const parsed = wrapped.body;
                try validateMarkerInput(Marker, req, .body, "body", null, parsed, strict_mode);
                try validateModelConstraints(ValueType, parsed, req, .body, "body");
                out.value = parsed;
            } else if (comptime isDiscriminatedUnion(ValueType)) {
                const parsed = parseDiscriminatedUnion(ValueType, req.body, req.arena.allocator()) catch {
                    try req.addValidationIssue(.{
                        .location = .body,
                        .field = "body",
                        .message = "Invalid discriminated union body",
                        .issue_type = "json_invalid",
                        .input = req.body,
                    });
                    return error.ValidationFailed;
                };
                try validateMarkerInput(Marker, req, .body, "body", null, parsed, strict_mode);
                out.value = parsed;
            } else {
                const parsed = try req.bodyJsonLeaky(ValueType);
                try validateMarkerInput(Marker, req, .body, "body", null, parsed, strict_mode);
                try validateModelConstraints(ValueType, parsed, req, .body, "body");
                out.value = parsed;
            }
        },
        .form => {
            try ensureFormContentType(req, Marker.options.media_type);
            const parsed = try req.formAsLeaky(ValueType);
            try validateMarkerInput(Marker, req, .body, "form", null, parsed, strict_mode);
            try validateModelConstraints(ValueType, parsed, req, .body, "form");
            out.value = parsed;
        },
        .file => {
            try ensureFileRequestContentType(req);
            const parsed = try req.fileAsWithMediaType(ValueType, Marker.options.media_type);
            try validateMarkerInput(Marker, req, .body, "file", null, parsed, strict_mode);
            try validateModelConstraints(ValueType, parsed, req, .body, "file");
            out.value = parsed;
        },
    }

    return out;
}

fn isParameterModelMarker(comptime Marker: type) bool {
    return switch (Marker.Location) {
        .query, .header, .cookie => Marker.options.alias == null and isFlatParameterModelType(Marker.ValueType),
        else => false,
    };
}

fn isStrictModeEnabled(comptime Marker: type, req: *const Request) bool {
    if (Marker.options.strict) return true;
    const raw = req.dependency("zigmund.validation.strict") orelse return false;
    return std.ascii.eqlIgnoreCase(raw, "true");
}

fn validateMarkerInput(
    comptime Marker: type,
    req: *Request,
    location: Request.ValidationLocation,
    field: []const u8,
    raw_value: ?[]const u8,
    parsed_value: Marker.ValueType,
    strict_mode: bool,
) !void {
    if (strict_mode) {
        try validateStrictMode(Marker.ValueType, req, location, field, raw_value);
    }
    try validateEnumConstraint(Marker, req, location, field, raw_value, parsed_value);
    try validateLengthAndPatternConstraints(Marker, req, location, field, raw_value, parsed_value);
    try validateNumericConstraints(Marker, req, location, field, raw_value, parsed_value);
    try validateModelHook(Marker.ValueType, req, location, field, parsed_value);
}

fn validateStrictMode(
    comptime T: type,
    req: *Request,
    location: Request.ValidationLocation,
    field: []const u8,
    raw_value: ?[]const u8,
) !void {
    const input = raw_value orelse return;
    const Base = stripOptionalType(T);
    switch (@typeInfo(Base)) {
        .bool => {
            if (!std.ascii.eqlIgnoreCase(input, "true") and !std.ascii.eqlIgnoreCase(input, "false")) {
                return failValidation(req, .{
                    .location = location,
                    .field = field,
                    .message = "Strict mode requires true/false for boolean values",
                    .issue_type = "strict_bool",
                    .input = input,
                });
            }
        },
        else => {},
    }
}

fn validateEnumConstraint(
    comptime Marker: type,
    req: *Request,
    location: Request.ValidationLocation,
    field: []const u8,
    raw_value: ?[]const u8,
    parsed_value: Marker.ValueType,
) !void {
    if (Marker.options.enum_values.len == 0) return;

    if (raw_value) |raw| {
        if (stringInList(Marker.options.enum_values, raw)) return;
    }

    var value_buf: [128]u8 = undefined;
    if (scalarValueToString(Marker.ValueType, parsed_value, &value_buf)) |serialized| {
        if (stringInList(Marker.options.enum_values, serialized)) return;
    }

    return failValidation(req, .{
        .location = location,
        .field = field,
        .message = "Value is not one of the allowed enum values",
        .issue_type = "enum",
        .input = raw_value,
    });
}

fn validateLengthAndPatternConstraints(
    comptime Marker: type,
    req: *Request,
    location: Request.ValidationLocation,
    field: []const u8,
    raw_value: ?[]const u8,
    parsed_value: Marker.ValueType,
) !void {
    const candidate = stringConstraintValue(Marker.ValueType, raw_value, parsed_value) orelse return;

    if (Marker.options.min_length) |min_len| {
        if (candidate.len < min_len) {
            return failValidation(req, .{
                .location = location,
                .field = field,
                .message = "String is shorter than min_length",
                .issue_type = "min_length",
                .input = candidate,
            });
        }
    }

    if (Marker.options.max_length) |max_len| {
        if (candidate.len > max_len) {
            return failValidation(req, .{
                .location = location,
                .field = field,
                .message = "String is longer than max_length",
                .issue_type = "max_length",
                .input = candidate,
            });
        }
    }

    if (Marker.options.pattern) |pattern| {
        if (!patternMatches(candidate, pattern)) {
            return failValidation(req, .{
                .location = location,
                .field = field,
                .message = "String does not match required pattern",
                .issue_type = "pattern",
                .input = candidate,
            });
        }
    }
}

fn validateNumericConstraints(
    comptime Marker: type,
    req: *Request,
    location: Request.ValidationLocation,
    field: []const u8,
    raw_value: ?[]const u8,
    parsed_value: Marker.ValueType,
) !void {
    const numeric = numericAsF64(Marker.ValueType, parsed_value) orelse return;

    // Each numeric bound (gt, ge, lt, le) follows the same check-and-fail pattern.
    if (Marker.options.gt) |threshold| {
        if (!(numeric > threshold)) {
            return failValidation(req, .{
                .location = location,
                .field = field,
                .message = "Value must be greater than gt",
                .issue_type = "gt",
                .input = raw_value,
            });
        }
    }

    if (Marker.options.ge) |threshold| {
        if (!(numeric >= threshold)) {
            return failValidation(req, .{
                .location = location,
                .field = field,
                .message = "Value must be greater than or equal to ge",
                .issue_type = "ge",
                .input = raw_value,
            });
        }
    }

    if (Marker.options.lt) |threshold| {
        if (!(numeric < threshold)) {
            return failValidation(req, .{
                .location = location,
                .field = field,
                .message = "Value must be less than lt",
                .issue_type = "lt",
                .input = raw_value,
            });
        }
    }

    if (Marker.options.le) |threshold| {
        if (!(numeric <= threshold)) {
            return failValidation(req, .{
                .location = location,
                .field = field,
                .message = "Value must be less than or equal to le",
                .issue_type = "le",
                .input = raw_value,
            });
        }
    }
}

const ModelValidatorCallKind = enum {
    value_only,
    value_with_request,
};

fn validateModelHook(
    comptime ValueType: type,
    req: *Request,
    location: Request.ValidationLocation,
    field: []const u8,
    parsed_value: ValueType,
) !void {
    const BaseType = stripOptionalType(ValueType);
    const call_kind = switch (@typeInfo(BaseType)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => blk: {
            if (!@hasDecl(BaseType, "zigmund_validate")) return;
            break :blk comptime modelValidatorCallKind(
                @TypeOf(BaseType.zigmund_validate),
                BaseType,
            ) orelse @compileError(
                "zigmund_validate must be fn(" ++ @typeName(BaseType) ++ ") !void or fn(" ++ @typeName(BaseType) ++ ", *Request) !void",
            );
        },
        else => return,
    };

    if (@typeInfo(ValueType) == .optional) {
        if (parsed_value) |value| {
            try runModelValidator(
                BaseType,
                value,
                req,
                location,
                field,
                call_kind,
            );
        }
        return;
    }

    try runModelValidator(
        BaseType,
        parsed_value,
        req,
        location,
        field,
        call_kind,
    );
}

fn runModelValidator(
    comptime ValueType: type,
    value: ValueType,
    req: *Request,
    location: Request.ValidationLocation,
    field: []const u8,
    comptime call_kind: ModelValidatorCallKind,
) !void {
    const result = switch (call_kind) {
        .value_only => ValueType.zigmund_validate(value),
        .value_with_request => ValueType.zigmund_validate(value, req),
    };

    result catch |err| {
        return failValidation(req, .{
            .location = location,
            .field = field,
            .message = "Model validation failed",
            .issue_type = "model_validator",
            .input = @errorName(err),
        });
    };
}

fn modelValidatorCallKind(comptime FnType: type, comptime ValueType: type) ?ModelValidatorCallKind {
    if (@typeInfo(FnType) != .@"fn") return null;
    const info = @typeInfo(FnType).@"fn";
    const ReturnType = info.return_type orelse return null;
    if (!isErrorUnionVoid(ReturnType)) return null;

    if (info.param_types.len == 1 and info.param_types[0] == ValueType) {
        return .value_only;
    }
    if (info.param_types.len == 2 and
        info.param_types[0] == ValueType and
        info.param_types[1] == *Request)
    {
        return .value_with_request;
    }
    return null;
}

fn isErrorUnionVoid(comptime T: type) bool {
    if (@typeInfo(T) != .error_union) return false;
    return @typeInfo(T).error_union.payload == void;
}

/// Recursively validates a parsed struct value against `zigmund_field_constraints`
/// declarations.  Each constrained field is checked for gt/ge/lt/le, min_length,
/// max_length, and pattern.  Nested struct fields are validated recursively so
/// that deeply-nested models propagate constraints automatically.
fn validateModelConstraints(
    comptime T: type,
    value: T,
    req: *Request,
    comptime location: Request.ValidationLocation,
    comptime field_prefix: []const u8,
) !void {
    const Base = stripOptionalType(T);
    if (@typeInfo(Base) != .@"struct") return;

    // If T is optional, unwrap or skip if null.
    if (@typeInfo(T) == .optional) {
        if (value) |inner| {
            try validateModelConstraints(Base, inner, req, location, field_prefix);
        }
        return;
    }

    // Check zigmund_field_constraints on this type.
    if (@hasDecl(T, "zigmund_field_constraints")) {
        const constraints = T.zigmund_field_constraints;
        inline for (reflect.fields(@TypeOf(constraints))) |cfield| {
            const field_constraint = @field(constraints, cfield.name);
            const field_value = @field(value, cfield.name);
            const field_path = field_prefix ++ "." ++ cfield.name;

            // String length / pattern constraints
            if (comptime hasConstraintField(@TypeOf(field_constraint), "min_length")) {
                if (@field(field_constraint, "min_length")) |min_len| {
                    if (constraintStringValue(@TypeOf(field_value), field_value)) |sv| {
                        if (sv.len < min_len) {
                            return failValidation(req, .{
                                .location = location,
                                .field = field_path,
                                .message = "String is shorter than min_length",
                                .issue_type = "min_length",
                                .input = sv,
                            });
                        }
                    }
                }
            }

            if (comptime hasConstraintField(@TypeOf(field_constraint), "max_length")) {
                if (@field(field_constraint, "max_length")) |max_len| {
                    if (constraintStringValue(@TypeOf(field_value), field_value)) |sv| {
                        if (sv.len > max_len) {
                            return failValidation(req, .{
                                .location = location,
                                .field = field_path,
                                .message = "String is longer than max_length",
                                .issue_type = "max_length",
                                .input = sv,
                            });
                        }
                    }
                }
            }

            if (comptime hasConstraintField(@TypeOf(field_constraint), "pattern")) {
                if (@field(field_constraint, "pattern")) |pat| {
                    if (constraintStringValue(@TypeOf(field_value), field_value)) |sv| {
                        if (!patternMatches(sv, pat)) {
                            return failValidation(req, .{
                                .location = location,
                                .field = field_path,
                                .message = "String does not match required pattern",
                                .issue_type = "pattern",
                                .input = sv,
                            });
                        }
                    }
                }
            }

            // Numeric constraints
            if (comptime hasConstraintField(@TypeOf(field_constraint), "gt")) {
                if (@field(field_constraint, "gt")) |threshold| {
                    if (numericAsF64(@TypeOf(field_value), field_value)) |numeric| {
                        if (!(numeric > threshold)) {
                            return failValidation(req, .{
                                .location = location,
                                .field = field_path,
                                .message = "Value must be greater than gt",
                                .issue_type = "gt",
                            });
                        }
                    }
                }
            }

            if (comptime hasConstraintField(@TypeOf(field_constraint), "ge")) {
                if (@field(field_constraint, "ge")) |threshold| {
                    if (numericAsF64(@TypeOf(field_value), field_value)) |numeric| {
                        if (!(numeric >= threshold)) {
                            return failValidation(req, .{
                                .location = location,
                                .field = field_path,
                                .message = "Value must be greater than or equal to ge",
                                .issue_type = "ge",
                            });
                        }
                    }
                }
            }

            if (comptime hasConstraintField(@TypeOf(field_constraint), "lt")) {
                if (@field(field_constraint, "lt")) |threshold| {
                    if (numericAsF64(@TypeOf(field_value), field_value)) |numeric| {
                        if (!(numeric < threshold)) {
                            return failValidation(req, .{
                                .location = location,
                                .field = field_path,
                                .message = "Value must be less than lt",
                                .issue_type = "lt",
                            });
                        }
                    }
                }
            }

            if (comptime hasConstraintField(@TypeOf(field_constraint), "le")) {
                if (@field(field_constraint, "le")) |threshold| {
                    if (numericAsF64(@TypeOf(field_value), field_value)) |numeric| {
                        if (!(numeric <= threshold)) {
                            return failValidation(req, .{
                                .location = location,
                                .field = field_path,
                                .message = "Value must be less than or equal to le",
                                .issue_type = "le",
                            });
                        }
                    }
                }
            }
        }
    }

    // Recurse into nested struct fields.
    inline for (reflect.fields(T)) |field| {
        const FieldBase = stripOptionalType(field.type);
        if (@typeInfo(FieldBase) == .@"struct") {
            const nested_path = field_prefix ++ "." ++ field.name;
            if (@typeInfo(field.type) == .optional) {
                if (@field(value, field.name)) |inner| {
                    try validateModelConstraints(FieldBase, inner, req, location, nested_path);
                }
            } else {
                try validateModelConstraints(field.type, @field(value, field.name), req, location, nested_path);
            }
        }
    }
}

/// Returns the string value from a field for constraint checking, unwrapping
/// optionals and checking for `[]const u8` slices.
fn constraintStringValue(comptime T: type, value: T) ?[]const u8 {
    if (@typeInfo(T) == .optional) {
        if (value == null) return null;
        const Child = @typeInfo(T).optional.child;
        return constraintStringValue(Child, value.?);
    }
    if (@typeInfo(T) == .pointer) {
        const ptr = @typeInfo(T).pointer;
        if (ptr.size == .slice and ptr.child == u8) return value;
    }
    return null;
}

/// Checks whether a constraint struct type has a given field name.
fn hasConstraintField(comptime T: type, comptime name: []const u8) bool {
    inline for (reflect.fields(T)) |f| {
        if (std.mem.eql(u8, f.name, name)) return true;
    }
    return false;
}

fn numericAsF64(comptime T: type, value: T) ?f64 {
    if (@typeInfo(T) == .optional) {
        if (value == null) return null;
        const Child = @typeInfo(T).optional.child;
        return numericAsF64(Child, value.?);
    }

    return switch (@typeInfo(T)) {
        .int, .comptime_int => @as(f64, @floatFromInt(value)),
        .float, .comptime_float => @as(f64, @floatCast(value)),
        else => null,
    };
}

fn stringConstraintValue(comptime T: type, raw_value: ?[]const u8, parsed_value: T) ?[]const u8 {
    if (raw_value) |raw| return raw;

    if (@typeInfo(T) == .optional) {
        if (parsed_value == null) return null;
        const Child = @typeInfo(T).optional.child;
        return stringConstraintValue(Child, null, parsed_value.?);
    }

    if (@typeInfo(T) == .pointer) {
        const ptr = @typeInfo(T).pointer;
        if (ptr.size == .slice and ptr.child == u8) return parsed_value;
    }
    return null;
}

fn scalarValueToString(comptime T: type, value: T, out_buf: []u8) ?[]const u8 {
    if (@typeInfo(T) == .optional) {
        if (value == null) return null;
        const Child = @typeInfo(T).optional.child;
        return scalarValueToString(Child, value.?, out_buf);
    }

    return switch (@typeInfo(T)) {
        .pointer => |ptr| blk: {
            if (ptr.size == .slice and ptr.child == u8) break :blk value;
            break :blk null;
        },
        .bool => std.fmt.bufPrint(out_buf, "{}", .{value}) catch null,
        .int, .comptime_int => std.fmt.bufPrint(out_buf, "{}", .{value}) catch null,
        .float, .comptime_float => std.fmt.bufPrint(out_buf, "{d}", .{value}) catch null,
        else => null,
    };
}

fn stringInList(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn patternMatches(value: []const u8, pattern: []const u8) bool {
    if (patternMatchesPosix(value, pattern)) |matched| return matched;
    std.log.warn(
        "POSIX regex compilation failed for pattern '{s}', using literal fallback",
        .{pattern},
    );
    return patternMatchesLiteral(value, pattern);
}

// Use an opaque-safe byte buffer for regex_t because on Linux the struct is
// opaque to Zig's @cImport and cannot be stack-allocated directly.
// 256 bytes is sufficient for regex_t on all known platforms (glibc ~64 bytes,
// musl ~72 bytes, macOS ~64 bytes).
const regex_buf_size = 256;

const RegexSlot = struct {
    buf: [regex_buf_size]u8 align(@alignOf(usize)) = undefined,
};

/// Compiled patterns, keyed by pattern text. Patterns come from comptime
/// route options, so the set is small and fixed; entries live for the process.
/// POSIX `regexec` is safe to call concurrently on a compiled regex.
var regex_cache: std.StringHashMapUnmanaged(*RegexSlot) = .empty;
var regex_cache_lock: zio.Mutex = .{};
const regex_cache_max = 512;

fn compiledRegex(pattern: []const u8) ?*c.regex_t {
    regex_cache_lock.lock();
    defer regex_cache_lock.unlock();
    if (regex_cache.get(pattern)) |slot| return @ptrCast(&slot.buf);
    if (regex_cache.count() >= regex_cache_max) return null;

    const gpa = std.heap.c_allocator;
    const pattern_z = gpa.dupeSentinel(u8, pattern, 0) catch return null;
    const slot = gpa.create(RegexSlot) catch {
        gpa.free(pattern_z);
        return null;
    };
    const regex: *c.regex_t = @ptrCast(&slot.buf);
    if (c.regcomp(regex, pattern_z.ptr, c.REG_EXTENDED) != 0) {
        gpa.destroy(slot);
        gpa.free(pattern_z);
        return null;
    }
    regex_cache.put(gpa, pattern_z[0..pattern.len], slot) catch {
        c.regfree(regex);
        gpa.destroy(slot);
        gpa.free(pattern_z);
        return null;
    };
    return regex;
}

fn patternMatchesPosix(value: []const u8, pattern: []const u8) ?bool {
    if (pattern.len == 0) return true;

    const regex = compiledRegex(pattern) orelse return null;

    const value_z = std.heap.c_allocator.dupeSentinel(u8, value, 0) catch return null;
    defer std.heap.c_allocator.free(value_z);

    const exec_rc = c.regexec(regex, value_z.ptr, 0, null, 0);
    if (exec_rc == 0) return true;
    if (exec_rc == c.REG_NOMATCH) return false;
    return null;
}

fn patternMatchesLiteral(value: []const u8, pattern: []const u8) bool {
    if (pattern.len == 0) return true;

    const anchored_start = pattern[0] == '^';
    const anchored_end = pattern.len > 1 and pattern[pattern.len - 1] == '$';
    const body_start: usize = if (anchored_start) 1 else 0;
    const body_end: usize = if (anchored_end) pattern.len - 1 else pattern.len;
    const body = if (body_start <= body_end) pattern[body_start..body_end] else "";

    if (anchored_start and anchored_end) return std.mem.eql(u8, value, body);
    if (anchored_start) return std.mem.startsWith(u8, value, body);
    if (anchored_end) return std.mem.endsWith(u8, value, body);
    return std.mem.indexOf(u8, value, body) != null;
}

/// Convenience helper: records a validation issue and unconditionally returns
/// `error.ValidationFailed`.  Turns the recurring 4-6 line pattern
/// (`addValidationIssue` + `return error.ValidationFailed`) into a single
/// `return failValidation(req, .{...})` call.
fn failValidation(req: *Request, issue: Request.ValidationIssue) anyerror {
    req.addValidationIssue(issue) catch |err| return err;
    return error.ValidationFailed;
}

fn isProviderMarkerType(comptime T: type) bool {
    if (!isContainerType(T)) return false;
    return @hasDecl(T, "marker_kind") and @hasDecl(T, "Provider") and @hasField(T, "value");
}

fn isContainerType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

fn ensureBodyContentType(req: *Request, expected: []const u8) !void {
    const actual = req.header("content-type") orelse return;
    if (contentTypeMatches(actual, expected)) return;
    try addUnsupportedMediaIssue(req, "body", actual);
    return error.UnsupportedMediaType;
}

fn ensureFormContentType(req: *Request, expected: []const u8) !void {
    const actual = req.header("content-type") orelse return;
    const actual_token = mediaTypeToken(actual);

    if (std.ascii.eqlIgnoreCase(mediaTypeToken(expected), "application/x-www-form-urlencoded")) {
        if (std.ascii.eqlIgnoreCase(actual_token, "application/x-www-form-urlencoded") or
            std.ascii.eqlIgnoreCase(actual_token, "multipart/form-data"))
        {
            return;
        }
    } else if (contentTypeMatches(actual, expected)) {
        return;
    }

    try addUnsupportedMediaIssue(req, "form", actual);
    return error.UnsupportedMediaType;
}

fn ensureFileRequestContentType(req: *Request) !void {
    const actual = req.header("content-type") orelse return;
    if (std.ascii.eqlIgnoreCase(mediaTypeToken(actual), "multipart/form-data")) return;
    try addUnsupportedMediaIssue(req, "file", actual);
    return error.UnsupportedMediaType;
}

fn addUnsupportedMediaIssue(req: *Request, field: []const u8, actual: []const u8) !void {
    try req.addValidationIssue(.{
        .location = .body,
        .field = field,
        .message = "Unsupported media type",
        .issue_type = "unsupported_media_type",
        .input = actual,
    });
}

fn contentTypeMatches(actual: []const u8, expected: []const u8) bool {
    return std.ascii.eqlIgnoreCase(mediaTypeToken(actual), mediaTypeToken(expected));
}

fn mediaTypeToken(raw: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    return std.mem.trim(u8, raw[0..end], " \t");
}

fn resolveProviderMarker(
    comptime Marker: type,
    req: *Request,
    allocator: std.mem.Allocator,
    context: *ResolveContext,
) anyerror!Marker {
    const use_cache = markerUsesCache(Marker);
    const cache_key = markerRuntimeCacheKey(Marker);
    const cleanup_fn = markerDependsCleanup(Marker);
    const optional_security = markerOptionalSecurity(Marker);
    const override_entry = if (cache_key) |key| req.dependencyOverride(key) else null;

    if (use_cache and cache_key != null) {
        if (try loadCachedMarkerValue(Marker, req, context, cache_key.?)) |cached| {
            var out_cached: Marker = .{};
            out_cached.value = cached;
            return out_cached;
        }
    }

    // Track the resolution stack for the whole provider call: the `defer`
    // must live in function scope (inside the `if` block it would pop before
    // the provider runs and cycles would recurse until the stack overflows).
    var pushed = false;
    if (cache_key) |key| {
        if (context.contains(key)) return error.DependencyCycleDetected;
        try context.push(key);
        pushed = true;
    }
    defer if (pushed) context.pop();

    if (Marker.marker_kind == params.MarkerKind.security and
        @hasDecl(Marker, "required_scopes") and
        Marker.required_scopes.len > 0)
    {
        try security.setRequiredScopes(req, Marker.required_scopes);
    }

    const provider_result = if (override_entry) |entry|
        try callOverrideProvider(Marker.ProviderValueType, entry, req, allocator)
    else
        try callProvider(Marker.Provider, req, allocator, context);

    var out: Marker = .{};
    const value_opt: ?Marker.ProviderValueType = provider_result;

    if (Marker.marker_kind == params.MarkerKind.security and value_opt == null) {
        if (optional_security and
            (!@hasDecl(Marker, "required_scopes") or Marker.required_scopes.len == 0))
        {
            out.value = null;
            return out;
        }
        return error.Unauthorized;
    }

    if (Marker.marker_kind == params.MarkerKind.security and
        @hasDecl(Marker, "required_scopes") and
        Marker.required_scopes.len > 0 and
        !security.hasRequiredScopes(req, Marker.required_scopes))
    {
        return error.InsufficientScope;
    }

    out.value = value_opt;

    const effective_cleanup = if (override_entry) |entry| entry.cleanup orelse cleanup_fn else cleanup_fn;
    const can_register_request_cleanup = @hasDecl(Marker, "options") and Marker.options.cache_scope == .request;

    if (can_register_request_cleanup) {
        if (value_opt) |value| {
            const cleanup_key = cache_key orelse @typeName(@TypeOf(Marker.Provider));
            if (effective_cleanup) |cleanup| {
                if (cacheableProviderValue(Marker.ProviderValueType, value)) |cleanup_value| {
                    try req.registerDependencyCleanup(cleanup_key, cleanup_value, cleanup);
                }
            } else if (override_entry == null and
                Marker.marker_kind == params.MarkerKind.depends and
                comptime Request.supportsAutoDependencyCleanup(Marker.ProviderValueType))
            {
                try req.registerAutoDependencyCleanup(Marker.ProviderValueType, cleanup_key, value);
            }
        }
    }

    if (use_cache) {
        if (value_opt) |value| {
            if (cacheableProviderValue(Marker.ProviderValueType, value)) |cache_value| {
                if (@hasDecl(Marker, "dependency_name")) {
                    if (Marker.dependency_name) |named| {
                        try req.setDependencyValue(named, cache_value);
                    }
                }
            }
            if (cache_key) |key| {
                try context.setCached(Marker.ProviderValueType, key, value);
            }
        }
    }

    return out;
}

fn callOverrideProvider(
    comptime T: type,
    override: Request.DependencyOverride,
    req: *Request,
    allocator: std.mem.Allocator,
) anyerror!?T {
    const raw = try override.resolver(req, allocator) orelse return null;
    return parseCachedProviderValue(T, raw) orelse error.DependencyOverrideTypeMismatch;
}

fn callProvider(
    comptime provider: anytype,
    req: *Request,
    allocator: std.mem.Allocator,
    context: *ResolveContext,
) anyerror!ProviderResultType(provider) {
    const ProviderType = @TypeOf(provider);
    if (@typeInfo(ProviderType) != .@"fn") @compileError("Provider must be a function");

    const fn_info = @typeInfo(ProviderType).@"fn";
    const ArgsTuple = std.meta.ArgsTuple(ProviderType);

    var args: ArgsTuple = undefined;
    inline for (fn_info.param_types, 0..) |param_type, idx| {
        const ParamType = param_type orelse @compileError("Provider parameters must have concrete types");
        @field(args, std.fmt.comptimePrint("{d}", .{idx})) = try resolveArg(ParamType, req, allocator, context);
    }

    const call_result = @call(.auto, provider, args);

    const ReturnType = fn_info.return_type orelse @compileError("Provider must return a value");
    if (@typeInfo(ReturnType) == .error_union) {
        return try call_result;
    }
    return call_result;
}

fn markerRuntimeCacheKey(comptime Marker: type) ?[]const u8 {
    if (@hasDecl(Marker, "dependency_name")) {
        if (Marker.dependency_name) |name| return name;
    }
    if (@hasDecl(Marker, "Provider")) return @typeName(@TypeOf(Marker.Provider));
    return null;
}

fn markerUsesCache(comptime Marker: type) bool {
    if (Marker.marker_kind == .depends and @hasDecl(Marker, "options")) {
        return Marker.options.use_cache;
    }
    return true;
}

fn markerOptionalSecurity(comptime Marker: type) bool {
    if (Marker.marker_kind != .security) return false;
    if (@hasDecl(Marker, "optional_security_marker")) return Marker.optional_security_marker;
    return false;
}

fn markerDependsCleanup(comptime Marker: type) ?Request.DependencyCleanupFn {
    if (Marker.marker_kind != .depends) return null;
    if (!@hasDecl(Marker, "options")) return null;
    return Marker.options.cleanup;
}

fn loadCachedMarkerValue(
    comptime Marker: type,
    req: *Request,
    context: *ResolveContext,
    key: []const u8,
) !?Marker.ProviderValueType {
    if (@hasDecl(Marker, "dependency_name")) {
        if (Marker.dependency_name) |name| {
            if (req.dependency(name)) |raw| {
                if (parseCachedProviderValue(Marker.ProviderValueType, raw)) |parsed| return parsed;
            }
        }
    }

    return context.getCached(Marker.ProviderValueType, key);
}

fn parseCachedProviderValue(comptime T: type, raw: []const u8) ?T {
    if (@typeInfo(T) == .pointer) {
        const ptr = @typeInfo(T).pointer;
        if (ptr.size == .slice and ptr.child == u8) return raw;
        return null;
    }

    return switch (@typeInfo(T)) {
        .bool => blk: {
            if (std.ascii.eqlIgnoreCase(raw, "true")) break :blk true;
            if (std.ascii.eqlIgnoreCase(raw, "false")) break :blk false;
            break :blk null;
        },
        .int, .comptime_int => std.fmt.parseInt(T, raw, 10) catch null,
        .float, .comptime_float => std.fmt.parseFloat(T, raw) catch null,
        else => null,
    };
}

fn cacheableProviderValue(comptime T: type, value: T) ?[]const u8 {
    if (@typeInfo(T) == .pointer) {
        const ptr = @typeInfo(T).pointer;
        if (ptr.size == .slice and ptr.child == u8) return value;
        return null;
    }
    return null;
}

fn ProviderResultType(comptime provider: anytype) type {
    const ProviderType = @TypeOf(provider);
    const ReturnType = @typeInfo(ProviderType).@"fn".return_type orelse @compileError("Provider must return a value");
    if (@typeInfo(ReturnType) == .error_union) {
        return @typeInfo(ReturnType).error_union.payload;
    }
    return ReturnType;
}

fn countProviderMarkers(comptime HandlerType: type) usize {
    if (@typeInfo(HandlerType) != .@"fn") return 0;
    const fn_info = @typeInfo(HandlerType).@"fn";

    var count: usize = 0;
    inline for (fn_info.param_types) |param_type| {
        const ParamType = param_type orelse continue;
        if (isProviderMarkerType(ParamType)) count += 1;
    }
    return count;
}

fn buildProviderSpecs(comptime HandlerType: type) [countProviderMarkers(HandlerType)]types.DependencySpec {
    const fn_info = @typeInfo(HandlerType).@"fn";
    var specs: [countProviderMarkers(HandlerType)]types.DependencySpec = undefined;
    var spec_idx: usize = 0;

    inline for (fn_info.param_types, 0..) |param_type, param_idx| {
        const ParamType = param_type orelse continue;
        if (!isProviderMarkerType(ParamType)) continue;
        specs[spec_idx] = providerSpecForMarker(ParamType, param_idx);
        spec_idx += 1;
    }

    return specs;
}

fn providerSpecForMarker(comptime Marker: type, comptime param_index: usize) types.DependencySpec {
    const marker_kind = Marker.marker_kind;
    const optional_security = markerOptionalSecurity(Marker);
    const has_required_scopes = marker_kind == .security and
        @hasDecl(Marker, "required_scopes") and
        Marker.required_scopes.len > 0;

    const name = blk: {
        if (@hasDecl(Marker, "dependency_name")) {
            if (Marker.dependency_name) |declared_name| break :blk declared_name;
        }
        break :blk defaultProviderSpecName(marker_kind, param_index);
    };

    const required = if (marker_kind == .security)
        (!optional_security or has_required_scopes)
    else if (@hasDecl(Marker, "provider_returns_optional"))
        !Marker.provider_returns_optional
    else
        true;

    const use_cache = if (marker_kind == .depends and @hasDecl(Marker, "options"))
        Marker.options.use_cache
    else
        true;

    const cache_scope = if (marker_kind == .depends and @hasDecl(Marker, "options"))
        switch (Marker.options.cache_scope) {
            .request => types.DependencyCacheScope.request,
            .app => types.DependencyCacheScope.app,
        }
    else
        types.DependencyCacheScope.request;

    const depends_on = if (marker_kind == .depends and @hasDecl(Marker, "options"))
        Marker.options.depends_on
    else
        &.{};

    const scopes = if (marker_kind == .security and @hasDecl(Marker, "required_scopes"))
        Marker.required_scopes
    else
        &.{};

    return .{
        .name = name,
        .required = required,
        .use_cache = use_cache,
        .cache_scope = cache_scope,
        .depends_on = depends_on,
        .scopes = scopes,
    };
}

fn defaultProviderSpecName(comptime marker_kind: params.MarkerKind, comptime param_index: usize) []const u8 {
    return switch (marker_kind) {
        .depends => std.fmt.comptimePrint("depends_{d}", .{param_index}),
        .security => std.fmt.comptimePrint("security_{d}", .{param_index}),
    };
}

const SchemaDescriptor = struct {
    schema_type: []const u8 = "string",
    schema_format: ?[]const u8 = null,
    is_array: bool = false,
};

fn countParameterMarkers(comptime HandlerType: type) usize {
    if (@typeInfo(HandlerType) != .@"fn") return 0;
    const fn_info = @typeInfo(HandlerType).@"fn";

    var count: usize = 0;
    inline for (fn_info.param_types) |param_type| {
        const ParamType = param_type orelse continue;
        if (!isParamMarkerType(ParamType)) continue;
        if (isParameterLocation(ParamType.Location)) count += countParameterSpecsForMarker(ParamType);
    }
    return count;
}

fn buildParameterSpecs(comptime HandlerType: type) [countParameterMarkers(HandlerType)]types.InjectedParameter {
    const fn_info = @typeInfo(HandlerType).@"fn";
    var specs: [countParameterMarkers(HandlerType)]types.InjectedParameter = undefined;
    var spec_idx: usize = 0;

    inline for (fn_info.param_types) |param_type| {
        const ParamType = param_type orelse continue;
        if (!isParamMarkerType(ParamType)) continue;
        if (!isParameterLocation(ParamType.Location)) continue;

        fillParameterSpecsForMarker(ParamType, &specs, &spec_idx);
    }
    return specs;
}

fn countParameterSpecsForMarker(comptime Marker: type) usize {
    if (!isParameterModelMarker(Marker)) return 1;
    const Base = stripOptionalType(Marker.ValueType);
    return reflect.fields(Base).len;
}

fn fillParameterSpecsForMarker(
    comptime Marker: type,
    specs: []types.InjectedParameter,
    spec_idx: *usize,
) void {
    if (!isParameterModelMarker(Marker)) {
        specs[spec_idx.*] = parameterSpecForMarker(Marker);
        spec_idx.* += 1;
        return;
    }

    const Base = stripOptionalType(Marker.ValueType);
    inline for (reflect.fields(Base)) |field| {
        specs[spec_idx.*] = parameterSpecForModelField(Marker, field);
        spec_idx.* += 1;
    }
}

fn parameterSpecForMarker(comptime Marker: type) types.InjectedParameter {
    const location = Marker.Location;
    const schema = schemaForType(Marker.ValueType);
    const required_from_type = !isOptionalType(Marker.ValueType);

    return .{
        .name = switch (location) {
            .query, .path, .header, .cookie => Marker.options.alias orelse @compileError(
                "Injected marker requires `alias` for OpenAPI parameter generation",
            ),
            else => @compileError("Invalid parameter marker location"),
        },
        .in = switch (location) {
            .query => .query,
            .path => .path,
            .header => .header,
            .cookie => .cookie,
            else => @compileError("Invalid parameter marker location"),
        },
        .required = switch (location) {
            .query => Marker.options.required,
            .path => true,
            .header, .cookie => required_from_type,
            else => true,
        },
        .deprecated = switch (location) {
            .query => Marker.options.deprecated,
            else => false,
        },
        .description = Marker.options.description,
        .schema_type = schema.schema_type,
        .schema_format = schema.schema_format,
        .is_array = schema.is_array,
        .gt = Marker.options.gt,
        .ge = Marker.options.ge,
        .lt = Marker.options.lt,
        .le = Marker.options.le,
        .min_length = Marker.options.min_length,
        .max_length = Marker.options.max_length,
        .pattern = Marker.options.pattern,
        .enum_values = effectiveEnumValues(Marker),
        .strict = Marker.options.strict,
        .openapi_examples = Marker.options.openapi_examples,
    };
}

fn parameterSpecForModelField(
    comptime Marker: type,
    comptime field: reflect.Field,
) types.InjectedParameter {
    const location = Marker.Location;
    const Base = stripOptionalType(Marker.ValueType);
    const schema = schemaForType(field.type);
    const required = !isOptionalType(field.type) and field.default_value_ptr == null;

    return .{
        .name = parameterModelFieldExternalName(Base, location, field.name, markerConvertsUnderscores(Marker)),
        .in = switch (location) {
            .query => .query,
            .header => .header,
            .cookie => .cookie,
            else => @compileError("Invalid parameter model marker location"),
        },
        .required = required,
        .deprecated = switch (location) {
            .query => Marker.options.deprecated,
            else => false,
        },
        .description = null,
        .schema_type = schema.schema_type,
        .schema_format = schema.schema_format,
        .is_array = schema.is_array,
        .default_json = compileTimeDefaultJson(field.type, field.default_value_ptr),
    };
}

fn markerConvertsUnderscores(comptime Marker: type) bool {
    return switch (Marker.Location) {
        .header => Marker.options.convert_underscores,
        else => false,
    };
}

fn parameterModelFieldExternalName(
    comptime Model: type,
    comptime location: params.Location,
    comptime field_name: []const u8,
    comptime convert_underscores: bool,
) []const u8 {
    if (parameterModelFieldAlias(Model, location, field_name)) |alias| return alias;
    if (location != .header or !convert_underscores) return field_name;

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
    comptime location: params.Location,
    comptime field_name: []const u8,
) ?[]const u8 {
    const decl_name = switch (location) {
        .query => "zigmund_query_aliases",
        .header => "zigmund_header_aliases",
        .cookie => "zigmund_cookie_aliases",
        else => return null,
    };
    return param_alias.lookupFieldAlias(Model, decl_name, field_name);
}

fn isParameterLocation(location: params.Location) bool {
    return switch (location) {
        .query, .path, .header, .cookie => true,
        else => false,
    };
}

fn isOptionalType(comptime T: type) bool {
    return @typeInfo(T) == .optional;
}

fn isFlatParameterModelType(comptime T: type) bool {
    const Base = stripOptionalType(T);
    if (@typeInfo(Base) != .@"struct") return false;
    if (Base == Request.UploadFile) return false;

    inline for (reflect.fields(Base)) |field| {
        const FieldBase = stripOptionalType(field.type);
        switch (@typeInfo(FieldBase)) {
            .bool, .int, .comptime_int, .float, .comptime_float, .@"enum" => {},
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.child == u8) continue;
                if (ptr.size == .slice and ptr.child != u8) continue;
                return false;
            },
            .@"struct" => {
                if (FieldBase == std.Uri or
                    FieldBase == std.Io.net.IpAddress or
                    FieldBase == std.Io.net.Ip4Address or
                    FieldBase == std.Io.net.Ip6Address)
                {
                    continue;
                }
                return false;
            },
            else => return false,
        }
    }

    return true;
}

fn countRequestBodyMarkers(comptime HandlerType: type) usize {
    if (@typeInfo(HandlerType) != .@"fn") return 0;
    const fn_info = @typeInfo(HandlerType).@"fn";

    var count: usize = 0;
    inline for (fn_info.param_types) |param_type| {
        const ParamType = param_type orelse continue;
        if (!isParamMarkerType(ParamType)) continue;
        if (isRequestBodyLocation(ParamType.Location)) count += 1;
    }
    return count;
}

fn handlerHasFileMarker(comptime HandlerType: type) bool {
    if (@typeInfo(HandlerType) != .@"fn") return false;
    const fn_info = @typeInfo(HandlerType).@"fn";

    inline for (fn_info.param_types) |param_type| {
        const ParamType = param_type orelse continue;
        if (!isParamMarkerType(ParamType)) continue;
        if (ParamType.Location == .file) return true;
    }
    return false;
}

fn buildRequestBodySpecs(comptime HandlerType: type) [countRequestBodyMarkers(HandlerType)]types.InjectedRequestBody {
    const fn_info = @typeInfo(HandlerType).@"fn";
    const has_file = comptime handlerHasFileMarker(HandlerType);

    var specs: [countRequestBodyMarkers(HandlerType)]types.InjectedRequestBody = undefined;
    var spec_idx: usize = 0;

    inline for (fn_info.param_types) |param_type| {
        const ParamType = param_type orelse continue;
        if (!isParamMarkerType(ParamType)) continue;
        if (!isRequestBodyLocation(ParamType.Location)) continue;

        specs[spec_idx] = requestBodySpecForMarker(ParamType, has_file);
        spec_idx += 1;
    }
    return specs;
}

fn requestBodySpecForMarker(comptime Marker: type, comptime has_file: bool) types.InjectedRequestBody {
    const location = Marker.Location;
    const media_type = switch (location) {
        .body => Marker.options.media_type,
        .form => if (has_file) "multipart/form-data" else Marker.options.media_type,
        .file => "multipart/form-data",
        else => @compileError("Invalid request body marker location"),
    };
    const required = @typeInfo(Marker.ValueType) != .optional;

    if (comptime isDiscriminatedUnion(Marker.ValueType)) {
        const disc_info = deriveDiscriminatorInfo(Marker.ValueType);
        return .{
            .media_type = media_type,
            .required = required,
            .source = switch (location) {
                .body => .body,
                .form => .form,
                .file => .file,
                else => unreachable,
            },
            .discriminator_property = disc_info.property,
            .discriminator_variants = &disc_info.variants,
        };
    }

    const fields = deriveBodyFields(Marker, has_file);

    return .{
        .media_type = media_type,
        .required = required,
        .source = switch (location) {
            .body => .body,
            .form => .form,
            .file => .file,
            else => unreachable,
        },
        .fields = fields,
    };
}

fn isRequestBodyLocation(location: params.Location) bool {
    return switch (location) {
        .body, .form, .file => true,
        else => false,
    };
}

fn deriveBodyFields(comptime Marker: type, comptime has_file: bool) []const types.InjectedBodyField {
    const count = comptime countBodyFields(Marker);
    if (count == 0) return &.{};

    const Holder = struct {
        const fields = buildBodyFields(Marker, has_file);
    };
    return &Holder.fields;
}

fn countBodyFields(comptime Marker: type) usize {
    const location = Marker.Location;
    const ValueType = Marker.ValueType;

    if (location == .file) return 1;
    if (location == .body and Marker.options.embed) return 1;

    const BaseType = stripOptionalType(ValueType);
    if (@typeInfo(BaseType) == .@"struct" and BaseType != Request.UploadFile) {
        return reflect.fields(BaseType).len;
    }
    return 1;
}

fn buildBodyFields(comptime Marker: type, comptime has_file: bool) [countBodyFields(Marker)]types.InjectedBodyField {
    _ = has_file;
    const location = Marker.Location;
    const ValueType = Marker.ValueType;
    const BaseType = stripOptionalType(ValueType);
    var out: [countBodyFields(Marker)]types.InjectedBodyField = undefined;

    if (location == .file) {
        const schema = schemaForFileType(ValueType);
        out[0] = .{
            .name = "file",
            .required = !isOptionalType(ValueType),
            .schema_type = schema.schema_type,
            .schema_format = schema.schema_format,
            .is_array = schema.is_array,
            .description = Marker.options.description,
            .min_length = Marker.options.min_length,
            .max_length = Marker.options.max_length,
            .pattern = Marker.options.pattern,
            .enum_values = effectiveEnumValues(Marker),
            .strict = Marker.options.strict,
        };
        return out;
    }

    if (location == .body and Marker.options.embed) {
        const schema = schemaForType(ValueType);
        out[0] = .{
            .name = "body",
            .required = !isOptionalType(ValueType),
            .schema_type = schema.schema_type,
            .schema_format = schema.schema_format,
            .is_array = schema.is_array,
            .description = Marker.options.description,
            .gt = Marker.options.gt,
            .ge = Marker.options.ge,
            .lt = Marker.options.lt,
            .le = Marker.options.le,
            .min_length = Marker.options.min_length,
            .max_length = Marker.options.max_length,
            .pattern = Marker.options.pattern,
            .enum_values = effectiveEnumValues(Marker),
            .strict = Marker.options.strict,
        };
        return out;
    }

    if (@typeInfo(BaseType) == .@"struct" and BaseType != Request.UploadFile) {
        const fields = reflect.fields(BaseType);
        inline for (fields, 0..) |field, idx| {
            const schema = schemaForType(field.type);
            out[idx] = .{
                .name = field.name,
                .required = !isOptionalType(field.type) and field.default_value_ptr == null,
                .schema_type = schema.schema_type,
                .schema_format = schema.schema_format,
                .is_array = schema.is_array,
                .schema_json = if (comptime types.needsRichSchema(field.type)) types.jsonSchemaLiteral(field.type) else null,
            };
        }
        return out;
    }

    const schema = schemaForType(ValueType);
    out[0] = .{
        .name = if (location == .body and Marker.options.embed) "body" else "value",
        .required = !isOptionalType(ValueType),
        .schema_type = schema.schema_type,
        .schema_format = schema.schema_format,
        .is_array = schema.is_array,
        .description = Marker.options.description,
        .gt = Marker.options.gt,
        .ge = Marker.options.ge,
        .lt = Marker.options.lt,
        .le = Marker.options.le,
        .min_length = Marker.options.min_length,
        .max_length = Marker.options.max_length,
        .pattern = Marker.options.pattern,
        .enum_values = effectiveEnumValues(Marker),
        .strict = Marker.options.strict,
    };
    return out;
}

/// Explicit `enum_values` win; otherwise a Zig `enum` parameter type
/// documents its tag names (so generated clients get a closed set).
fn effectiveEnumValues(comptime Marker: type) []const []const u8 {
    if (Marker.options.enum_values.len != 0) return Marker.options.enum_values;
    if (!@hasDecl(Marker, "ValueType")) return &.{};
    const Base = stripOptionalType(Marker.ValueType);
    if (@typeInfo(Base) != .@"enum") return &.{};
    const Holder = struct {
        const names = blk: {
            const fields = reflect.enumFields(Base);
            var out: [fields.len][]const u8 = undefined;
            for (fields, 0..) |field, idx| out[idx] = field.name;
            break :blk out;
        };
    };
    return &Holder.names;
}

fn stripOptionalType(comptime T: type) type {
    if (@typeInfo(T) == .optional) {
        return @typeInfo(T).optional.child;
    }
    return T;
}

fn EmbeddedBodyWrapper(comptime ValueType: type) type {
    return if (isOptionalType(ValueType))
        struct { body: ValueType = null }
    else
        struct { body: ValueType };
}

/// Returns true if `T` is a `union(enum)` that carries a `zigmund_discriminator`
/// declaration, indicating it should be parsed via discriminated-union logic.
fn isDiscriminatedUnion(comptime T: type) bool {
    const Base = stripOptionalType(T);
    if (@typeInfo(Base) != .@"union") return false;
    return @hasDecl(Base, "zigmund_discriminator");
}

/// Generates a helper struct with a single field whose name matches the
/// discriminator declaration on `T`.  Used to extract just the discriminator
/// value from the raw JSON body without parsing the full payload.
fn DiscriminatorExtractor(comptime T: type) type {
    const Base = stripOptionalType(T);
    const field_name = Base.zigmund_discriminator;
    const names: []const []const u8 = &.{field_name};
    return @Struct(.auto, null, names, &.{[]const u8}, &.{.{}});
}

/// Parse a JSON body into a discriminated `union(enum)`.
///
/// 1. Extract the discriminator field value using a lightweight helper struct.
/// 2. Match the value against the union's field (tag) names at comptime.
/// 3. Parse the full body into the matched variant's payload type.
fn parseDiscriminatedUnion(comptime T: type, json_body: []const u8, allocator: std.mem.Allocator) !T {
    const Base = stripOptionalType(T);
    const Extractor = DiscriminatorExtractor(T);

    // Step 1: Extract discriminator value
    const extractor = std.json.parseFromSliceLeaky(Extractor, allocator, json_body, .{
        .ignore_unknown_fields = true,
    }) catch return error.UnknownDiscriminatorValue;

    const discriminator_value = @field(extractor, Base.zigmund_discriminator);

    // Step 2 & 3: Match against union field names and parse
    inline for (reflect.fields(Base)) |field| {
        if (std.mem.eql(u8, discriminator_value, field.name)) {
            const payload = try std.json.parseFromSliceLeaky(
                field.type,
                allocator,
                json_body,
                .{ .ignore_unknown_fields = true },
            );
            return @unionInit(T, field.name, payload);
        }
    }

    return error.UnknownDiscriminatorValue;
}

/// Comptime helper that builds discriminator metadata for OpenAPI schema generation.
/// Returns the discriminator property name and an array of variant descriptors,
/// each carrying the variant's tag name and its struct fields for schema emission.
fn deriveDiscriminatorInfo(comptime T: type) struct {
    property: []const u8,
    variants: [reflect.fields(stripOptionalType(T)).len]types.InjectedRequestBody.DiscriminatorVariant,
} {
    const Base = stripOptionalType(T);
    const union_fields = reflect.fields(Base);
    var variants: [union_fields.len]types.InjectedRequestBody.DiscriminatorVariant = undefined;

    inline for (union_fields, 0..) |field, idx| {
        variants[idx] = .{
            .name = field.name,
            .fields = deriveVariantFields(field.type),
        };
    }

    return .{
        .property = Base.zigmund_discriminator,
        .variants = variants,
    };
}

/// Derive `InjectedBodyField` entries for a single union variant's payload struct.
fn deriveVariantFields(comptime T: type) []const types.InjectedBodyField {
    if (@typeInfo(T) != .@"struct") return &.{};
    const struct_fields = reflect.fields(T);
    if (struct_fields.len == 0) return &.{};

    const Holder = struct {
        const fields = blk: {
            var out: [struct_fields.len]types.InjectedBodyField = undefined;
            for (struct_fields, 0..) |field, idx| {
                const field_schema = schemaForType(field.type);
                out[idx] = .{
                    .name = field.name,
                    .required = !isOptionalType(field.type) and field.default_value_ptr == null,
                    .schema_type = field_schema.schema_type,
                    .schema_format = field_schema.schema_format,
                    .is_array = field_schema.is_array,
                };
            }
            break :blk out;
        };
    };
    return &Holder.fields;
}

fn schemaForFileType(comptime T: type) SchemaDescriptor {
    const Base = stripOptionalType(T);
    if (@typeInfo(Base) == .pointer) {
        const ptr = @typeInfo(Base).pointer;
        if (ptr.size == .slice and ptr.child == Request.UploadFile) {
            return .{ .schema_type = "string", .schema_format = "binary", .is_array = true };
        }
        if (ptr.size == .slice and ptr.child == u8) {
            return .{ .schema_type = "string", .schema_format = "binary" };
        }
    }
    if (Base == Request.UploadFile) {
        return .{ .schema_type = "string", .schema_format = "binary" };
    }
    return .{ .schema_type = "string", .schema_format = "binary" };
}

fn schemaForType(comptime T: type) SchemaDescriptor {
    const Base = stripOptionalType(T);
    if (Base == std.Uri) {
        return .{
            .schema_type = "string",
            .schema_format = "uri",
        };
    }
    if (Base == std.Io.net.Ip4Address) {
        return .{
            .schema_type = "string",
            .schema_format = "ipv4",
        };
    }
    if (Base == std.Io.net.Ip6Address) {
        return .{
            .schema_type = "string",
            .schema_format = "ipv6",
        };
    }
    if (Base == std.Io.net.IpAddress) {
        return .{ .schema_type = "string" };
    }

    return switch (@typeInfo(Base)) {
        .bool => .{ .schema_type = "boolean" },
        .int => |info| .{
            .schema_type = "integer",
            .schema_format = if (info.bits <= 32) "int32" else "int64",
        },
        .comptime_int => .{
            .schema_type = "integer",
            .schema_format = "int64",
        },
        .float => |info| .{
            .schema_type = "number",
            .schema_format = if (info.bits <= 32) "float" else "double",
        },
        .comptime_float => .{
            .schema_type = "number",
            .schema_format = "double",
        },
        .pointer => |ptr| blk: {
            if (ptr.size == .slice and ptr.child == u8) break :blk .{ .schema_type = "string" };
            if (ptr.size == .slice) {
                const child_schema = schemaForType(ptr.child);
                break :blk .{
                    .schema_type = child_schema.schema_type,
                    .schema_format = child_schema.schema_format,
                    .is_array = true,
                };
            }
            break :blk .{ .schema_type = "string" };
        },
        .@"struct" => if (Base == Request.UploadFile)
            .{ .schema_type = "string", .schema_format = "binary" }
        else
            .{ .schema_type = "object" },
        else => .{ .schema_type = "string" },
    };
}

fn adaptReturn(
    comptime HandlerType: type,
    result: anytype,
    req: *Request,
    allocator: std.mem.Allocator,
) anyerror!Response {
    const ReturnType = @typeInfo(HandlerType).@"fn".return_type orelse @compileError("Handler must return a value");

    if (@typeInfo(ReturnType) == .error_union) {
        const payload = @typeInfo(ReturnType).error_union.payload;
        if (payload == Response) {
            return try result;
        }
        return response_runtime.serializeValue(req, allocator, try result);
    }

    if (ReturnType == Response) {
        return result;
    }
    return response_runtime.serializeValue(req, allocator, result);
}

fn adaptVoidReturn(comptime HandlerType: type, result: anytype) anyerror!void {
    const ReturnType = @typeInfo(HandlerType).@"fn".return_type orelse @compileError("Handler must return a value");

    if (@typeInfo(ReturnType) == .error_union) {
        const payload = @typeInfo(ReturnType).error_union.payload;
        if (payload != void) {
            @compileError("WebSocket handler error union payload must be void, got " ++ @typeName(payload));
        }
        try result;
        return;
    }

    if (ReturnType != void) {
        @compileError("WebSocket handler return type must be void or !void");
    }
    return result;
}

/// Produce a comptime JSON literal for the default value of a struct field,
/// or null if no default is present or the type is not representable.
fn compileTimeDefaultJson(
    comptime FieldType: type,
    comptime default_value_ptr: ?*const anyopaque,
) ?[]const u8 {
    if (default_value_ptr == null) return null;
    const ptr: *const FieldType = @ptrCast(@alignCast(default_value_ptr.?));
    return compileTimeValueJson(FieldType, ptr.*);
}

fn compileTimeValueJson(comptime T: type, comptime value: T) ?[]const u8 {
    if (@typeInfo(T) == .optional) {
        if (value == null) return "null";
        const Child = @typeInfo(T).optional.child;
        return compileTimeValueJson(Child, value.?);
    }

    return switch (@typeInfo(T)) {
        .bool => if (value) "true" else "false",
        .int => std.fmt.comptimePrint("{d}", .{value}),
        .comptime_int => std.fmt.comptimePrint("{d}", .{value}),
        .float, .comptime_float => std.fmt.comptimePrint("{d}", .{value}),
        .pointer => |ptr_info| blk: {
            if (ptr_info.size == .slice and ptr_info.child == u8) {
                break :blk std.fmt.comptimePrint("\"{s}\"", .{value});
            }
            break :blk null;
        },
        .@"enum" => std.fmt.comptimePrint("\"{s}\"", .{@tagName(value)}),
        else => null,
    };
}
