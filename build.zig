const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const openssl_prefix = b.option([]const u8, "openssl-prefix", "Custom OpenSSL installation prefix");

    // C bindings (OpenSSL, zlib, POSIX regex). The translated module carries the
    // libc/system-library links, so packages importing `zigmund` link them too.
    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "zigmund_c",
        .c_source_file = b.path("src/c/zigmund_c.h"),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{
            .{ .name = "ssl" },
            .{ .name = "crypto" },
            .{ .name = "z" },
        },
    });
    addNativeSearchPaths(b, translator, openssl_prefix);

    const zigmund_mod = b.addModule("zigmund", .{
        .root_source_file = b.path("src/zigmund.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c", .module = translator.mod },
        },
    });

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigmund", .module = zigmund_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "zigmund",
        .root_module = cli_mod,
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run Zigmund CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const sbom_step = b.step("sbom", "Generate CycloneDX SBOM");
    const sbom_cmd = b.addRunArtifact(exe);
    sbom_cmd.step.dependOn(b.getInstallStep());
    sbom_cmd.addArgs(&.{ "sbom", "--out", "zigmund.sbom.json" });
    sbom_step.dependOn(&sbom_cmd.step);

    const test_step = b.step("test", "Run library and integration tests");

    const lib_tests = b.addTest(.{ .root_module = zigmund_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    test_step.dependOn(&run_lib_tests.step);

    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    test_step.dependOn(&run_cli_tests.step);

    const test_files = [_][]const u8{
        "tests/conformance/router_test.zig",
        "tests/conformance/openapi_test.zig",
        "tests/conformance/openapi_security_test.zig",
        "tests/conformance/security_scope_oauth_test.zig",
        "tests/conformance/dependencies_middleware_test.zig",
        "tests/conformance/handler_injection_test.zig",
        "tests/conformance/form_file_injection_test.zig",
        "tests/conformance/body_embed_test.zig",
        "tests/conformance/content_type_validation_test.zig",
        "tests/conformance/openapi_request_body_test.zig",
        "tests/conformance/openapi_parameters_test.zig",
        "tests/conformance/openapi_response_model_test.zig",
        "tests/conformance/response_runtime_test.zig",
        "tests/conformance/openapi_advanced_objects_test.zig",
        "tests/conformance/docs_ui_endpoints_test.zig",
        "tests/conformance/openapi_include_in_schema_test.zig",
        "tests/conformance/include_router_merge_test.zig",
        "tests/conformance/mounted_app_test.zig",
        "tests/conformance/optional_parameter_runtime_test.zig",
        "tests/conformance/param_model_binding_test.zig",
        "tests/conformance/custom_route_request_test.zig",
        "tests/conformance/exception_handler_test.zig",
        "tests/conformance/openapi_injected_dependencies_test.zig",
        "tests/conformance/background_tasks_test.zig",
        "tests/conformance/response_model_runtime_shaping_test.zig",
        "tests/conformance/observability_test.zig",
        "tests/conformance/dependency_cleanup_test.zig",
        "tests/conformance/dependency_graph_scope_test.zig",
        "tests/conformance/provider_injection_runtime_test.zig",
        "tests/conformance/typed_dependency_cleanup_test.zig",
        "tests/conformance/unauthorized_header_test.zig",
        "tests/conformance/openapi_components_operation_id_test.zig",
        "tests/conformance/openapi_customization_test.zig",
        "tests/conformance/websocket_security_test.zig",
        "tests/conformance/runtime_server_limits_test.zig",
        "tests/conformance/runtime_tls_config_test.zig",
        "tests/conformance/testclient_websocket_session_test.zig",
        "tests/conformance/integrations_test.zig",
        "tests/conformance/metrics_endpoint_test.zig",
        "tests/conformance/request_parsing_test.zig",
        "tests/conformance/validation_error_test.zig",
        "tests/conformance/parameter_constraints_strict_test.zig",
        "tests/conformance/testclient_cookie_persistence_test.zig",
        "tests/conformance/testclient_lifecycle_test.zig",
        "tests/conformance/state_test.zig",
        "tests/conformance/root_path_test.zig",
        "tests/conformance/api_surface_snapshot_test.zig",
        "tests/conformance/template_engine_test.zig",
        "tests/conformance/cors_middleware_test.zig",
        "tests/conformance/rate_limit_middleware_test.zig",
        "tests/conformance/csrf_middleware_test.zig",
        "tests/conformance/compression_middleware_test.zig",
        "tests/conformance/session_middleware_test.zig",
        "tests/conformance/timeout_middleware_test.zig",
        "tests/conformance/https_redirect_test.zig",
        "tests/conformance/health_check_test.zig",
        "tests/conformance/problem_details_test.zig",
        "tests/conformance/api_versioning_test.zig",
        "tests/conformance/content_negotiation_test.zig",
        "tests/conformance/trusted_host_test.zig",
        "tests/conformance/correlation_id_test.zig",
        "tests/conformance/nested_validation_test.zig",
        "tests/conformance/separate_openapi_schemas_test.zig",
        "tests/conformance/json_lines_test.zig",
        "tests/conformance/computed_fields_test.zig",
        "tests/conformance/discriminated_union_test.zig",
        "tests/conformance/openapi_defaults_test.zig",
        "tests/conformance/security_hardening_test.zig",
        "tests/conformance/http_semantics_test.zig",
        "tests/conformance/streaming_test.zig",
        "tests/conformance/body_validation_test.zig",
        "tests/conformance/idempotency_test.zig",
        "tests/conformance/http_client_test.zig",
        "tests/conformance/jwt_jwks_test.zig",
        "tests/conformance/authz_policy_test.zig",
        "tests/conformance/api_deprecation_test.zig",
        "tests/conformance/otlp_export_test.zig",
        "tests/conformance/redis_store_test.zig",
        "tests/parity/matrix_test.zig",
        "tests/perf/smoke_test.zig",
        "tests/perf/microbench_test.zig",
        "tests/perf/mixed_workload_test.zig",
        "tests/perf/latency_tail_test.zig",
        "tests/perf/socket_load_test.zig",
        "tests/reliability/runtime_reliability_test.zig",
        "tests/interop/proxy_headers_test.zig",
    };

    for (test_files) |path| {
        const mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zigmund", .module = zigmund_mod },
            },
        });
        const test_exe = b.addTest(.{ .root_module = mod });
        const run_test_exe = b.addRunArtifact(test_exe);
        test_step.dependOn(&run_test_exe.step);
    }

    const parity_cmd = b.addSystemCommand(&.{ "sh", "tools/parity/fetch_fastapi_sitemap.sh" });
    const parity_step = b.step("parity-report", "Generate FastAPI parity matrix report");
    parity_step.dependOn(&parity_cmd.step);

    const parity_stubs_cmd = b.addSystemCommand(&.{ "sh", "tools/parity/generate_parity_stubs.sh" });
    const parity_stubs_step = b.step("parity-stubs", "Generate parity stub examples for missing FastAPI pages");
    parity_stubs_step.dependOn(&parity_stubs_cmd.step);

    const perf_step = b.step("perf", "Run performance benchmark families");
    const perf_files = [_][]const u8{
        "tests/perf/smoke_test.zig",
        "tests/perf/microbench_test.zig",
        "tests/perf/mixed_workload_test.zig",
        "tests/perf/latency_tail_test.zig",
        "tests/perf/socket_load_test.zig",
    };
    for (perf_files) |path| {
        const perf_mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = .fast,
            .imports = &.{
                .{ .name = "zigmund", .module = zigmund_mod },
            },
        });
        const perf_exe = b.addTest(.{ .root_module = perf_mod });
        const run_perf_exe = b.addRunArtifact(perf_exe);
        perf_step.dependOn(&run_perf_exe.step);
    }

    const soak_step = b.step("soak", "Run runtime soak and deployment validation test subset");
    const soak_files = [_][]const u8{
        "tests/conformance/runtime_server_limits_test.zig",
        "tests/conformance/runtime_tls_config_test.zig",
        "tests/reliability/runtime_reliability_test.zig",
        "tests/interop/proxy_headers_test.zig",
    };
    for (soak_files) |path| {
        const soak_mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = .fast,
            .imports = &.{
                .{ .name = "zigmund", .module = zigmund_mod },
            },
        });
        const soak_exe = b.addTest(.{ .root_module = soak_mod });
        const run_soak_exe = b.addRunArtifact(soak_exe);
        soak_step.dependOn(&run_soak_exe.step);
    }

    const check_step = b.step("check", "Compile Zigmund without running");
    check_step.dependOn(&exe.step);
    check_step.dependOn(&lib_tests.step);
}

fn addNativeSearchPaths(b: *std.Build, translator: Translator, openssl_prefix: ?[]const u8) void {
    const m = translator.mod;
    if (openssl_prefix) |prefix| {
        const inc: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/include", .{prefix}) };
        translator.addSystemIncludePath(inc);
        m.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
        return;
    }

    const candidates = [_][]const u8{
        "/opt/homebrew",
        "/usr/local",
    };
    for (candidates) |prefix| {
        if (pathExists(b, b.fmt("{s}/include", .{prefix}))) {
            translator.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{prefix}) });
        }
        if (pathExists(b, b.fmt("{s}/lib", .{prefix}))) {
            m.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
        }
    }
}

fn pathExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}
