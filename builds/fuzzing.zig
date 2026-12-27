const std = @import("std");
const sanitizers = @import("sanitizers.zig");
const sql = @import("sql.zig");
const vendor = @import("vendor/root.zig");

pub fn inject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    dependencies: vendor.Artifacts,
    sanitizer: sanitizers.Config,
    tachyon: *std.Build.Module,
    xev: *std.Build.Module,
    sql_config: sql.Config,
    proto: *std.Build.Module,
) void {
    const test_support = b.createModule(.{
        .root_source_file = b.path("src/test_support.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_support.addImport("c", dependencies.c_module);
    test_support.addImport("xev", xev);
    test_support.addImport("tachyon", tachyon);
    test_support.addImport("uz.proto", proto);
    sql_config.attach(test_support);

    const legacy_module = b.createModule(.{
        .root_source_file = b.path("tests/fuzz-test/fuzz_main.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = if (sanitizer.sanitize) .full else null,
        .omit_frame_pointer = if (sanitizer.instrument_c) false else null,
    });
    legacy_module.addImport("test_support", test_support);
    legacy_module.addImport("tachyon", tachyon);
    const legacy_tests = b.addTest(.{ .root_module = legacy_module });
    const run_legacy = sanitizers.add_run_artifact(b, legacy_tests, sanitizer.run);

    const sql_fuzz_module = b.createModule(.{
        .root_source_file = b.path("tests/sql-test/sql_fuzz_tests.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = if (sanitizer.sanitize) .full else null,
        .omit_frame_pointer = if (sanitizer.instrument_c) false else null,
    });
    sql_fuzz_module.addImport("test_support", test_support);
    const sql_tests = b.addTest(.{ .root_module = sql_fuzz_module });
    const run_sql = sanitizers.add_run_artifact(b, sql_tests, sanitizer.run);
    b.step("sql-fuzz", "Fuzz PostgreSQL framing, values, and migration checksums").dependOn(&run_sql.step);

    const udp_fuzz_module = b.createModule(.{
        .root_source_file = b.path("tests/quic-test/udp_receive_fuzz_tests.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = if (sanitizer.sanitize) .full else null,
        .omit_frame_pointer = if (sanitizer.instrument_c) false else null,
    });
    udp_fuzz_module.addImport("test_support", test_support);
    const udp_tests = b.addTest(.{ .root_module = udp_fuzz_module });
    const run_udp = sanitizers.add_run_artifact(b, udp_tests, sanitizer.run);
    b.step("udp-fuzz", "Fuzz ancillary metadata and bounded GRO datagrams").dependOn(&run_udp.step);

    const auth_fuzz = b.step("auth-fuzz", "Fuzz bounded JWT and sealed-session parsers");
    const mcp_fuzz = b.step("mcp-fuzz", "Fuzz MCP JSON-RPC requests and tool arguments");
    const s3_fuzz = b.step("s3-fuzz", "Fuzz canonical S3 request targets and bounded XML responses");
    const smith_targets = [_]SmithTarget{
        .{ .step = auth_fuzz, .name = "jwt_smith", .filter = "fuzz: JWT compact and claims parsers preserve bounds" },
        .{ .step = auth_fuzz, .name = "session_smith", .filter = "fuzz: sealed session envelope decoding preserves bounds" },
        .{
            .step = mcp_fuzz,
            .name = "mcp_smith",
            .filter = "fuzz: MCP requests and declared arguments preserve bounds",
        },
        .{ .step = s3_fuzz, .name = "s3_canonical_smith", .filter = "fuzz: S3 canonical paths and queries round trip" },
        .{ .step = s3_fuzz, .name = "s3_xml_smith", .filter = "fuzz: S3 XML preserves bounded response fields" },
    };
    // Separate artifacts give each parser its own bounded fuzz iteration budget.
    for (smith_targets) |entry| {
        const tests = b.addTest(.{ .name = entry.name, .root_module = legacy_module, .filters = &.{entry.filter} });
        entry.step.dependOn(&sanitizers.add_run_artifact(b, tests, sanitizer.run).step);
    }

    const fuzz_support = b.createModule(.{
        .root_source_file = b.path("src/fuzz_support.zig"),
        .target = target,
        .optimize = optimize,
    });
    const parser_options = b.addOptions();
    parser_options.addOption(bool, "sessions", false);
    parser_options.addOption(bool, "mcp", false);
    parser_options.addOption(bool, "s3", false);
    parser_options.addOption(bool, "metrics", false);
    parser_options.addOption(bool, "trace", false);
    fuzz_support.addOptions("module_options", parser_options);
    fuzz_support.addImport("tachyon", tachyon);
    fuzz_support.addImport("uz.proto", proto);
    fuzz_support.addImport("grpc_frame", b.createModule(.{
        .root_source_file = b.path("src/grpc/frame.zig"),
        .target = target,
        .optimize = optimize,
    }));

    const targets = [_]Target{
        .{ .name = "http_framing", .source = "fuzz/http_framing.zig", .smoke = "fuzz/smoke_http.zig" },
        .{ .name = "ws_masking", .source = "fuzz/ws_masking.zig", .smoke = "fuzz/smoke_ws.zig" },
        .{ .name = "quic_packets", .source = "fuzz/quic_packets.zig", .smoke = "fuzz/smoke_quic.zig" },
        .{ .name = "query_parse", .source = "fuzz/query_parse.zig", .smoke = "fuzz/smoke_query.zig" },
        .{ .name = "cookie_parse", .source = "fuzz/cookie_parse.zig", .smoke = "fuzz/smoke_cookie.zig" },
        .{ .name = "multipart_streaming", .source = "fuzz/multipart_streaming.zig", .smoke = "fuzz/smoke_multipart.zig" },
        .{ .name = "sql_parse", .source = "fuzz/sql_parse.zig", .smoke = "fuzz/smoke_sql.zig" },
        .{ .name = "proto_wire", .source = "fuzz/proto_wire.zig", .smoke = "fuzz/smoke_proto.zig" },
        .{ .name = "grpc_frame", .source = "fuzz/grpc_frame.zig", .smoke = "fuzz/smoke_grpc.zig" },
        .{ .name = "jwt_compact", .source = "fuzz/jwt_compact.zig", .smoke = "fuzz/smoke_jwt.zig" },
        .{ .name = "session_envelope", .source = "fuzz/session_envelope.zig", .smoke = "fuzz/smoke_sessions.zig" },
        .{ .name = "trace_context", .source = "fuzz/trace_context.zig", .smoke = "fuzz/smoke_trace.zig" },
        .{ .name = "otlp_trace", .source = "fuzz/otlp_trace.zig", .smoke = "fuzz/smoke_otlp.zig" },
        .{ .name = "s3_canonical", .source = "fuzz/s3_canonical.zig", .smoke = "fuzz/smoke_s3_canonical.zig" },
        .{ .name = "s3_xml", .source = "fuzz/s3_xml.zig", .smoke = "fuzz/smoke_s3_xml.zig" },
        .{
            .name = "mcp_request",
            .source = "fuzz/mcp_request.zig",
            .smoke = "fuzz/smoke_mcp.zig",
        },
    };

    const object_step = b.step("oss-fuzz-objects", "Build libFuzzer ABI objects with sanitizer coverage");
    const smoke_step = b.step("oss-fuzz-smoke", "Run deterministic protocol-boundary fuzz smoke inputs");
    var coverage_check = b.addSystemCommand(&.{"sh"});
    coverage_check.addFileArg(b.path("fuzz/check_fuzzer_coverage.sh"));
    for (targets) |entry| {
        const object = add_fuzz_object(b, entry.name, entry.source, target, optimize, fuzz_support);
        const install = b.addInstallArtifact(object, .{
            .dest_dir = .{ .override = .{ .custom = "oss-fuzz" } },
            .dest_sub_path = b.fmt("{s}.o", .{entry.name}),
        });
        object_step.dependOn(&install.step);
        coverage_check.addFileArg(object.getEmittedBin());

        const smoke = add_smoke(b, b.fmt("{s}_smoke", .{entry.name}), entry.smoke, target, optimize, fuzz_support);
        smoke_step.dependOn(&sanitizers.add_run_artifact(b, smoke, sanitizer.run).step);
    }
    object_step.dependOn(&coverage_check.step);

    const oss_fuzz = b.step("oss-fuzz", "Build OSS-Fuzz objects and run deterministic smoke inputs");
    oss_fuzz.dependOn(object_step);
    oss_fuzz.dependOn(smoke_step);
    const fuzz = b.step("fuzz", "Run deterministic parser fuzz smoke inputs");
    fuzz.dependOn(&run_legacy.step);
    fuzz.dependOn(&run_sql.step);
    fuzz.dependOn(&run_udp.step);
    fuzz.dependOn(smoke_step);
}

const Target = struct {
    name: []const u8,
    source: []const u8,
    smoke: []const u8,
};

const SmithTarget = struct {
    step: *std.Build.Step,
    name: []const u8,
    filter: []const u8,
};

fn add_fuzz_object(
    b: *std.Build,
    name: []const u8,
    source: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    fuzz_support: *std.Build.Module,
) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = optimize,
        // OSS-Fuzz links the bare object with $CXX; Zig's stack-check runtime
        // is not part of that link, so keep the check out of the object.
        .stack_check = false,
        // `-ffuzz` emits inline-8bit-counter sections without registration
        // calls; `oss-fuzz/zig_sancov_shim.c` registers those sections with
        // libFuzzer at link time, and the object step verifies the sections.
        .fuzz = true,
    });
    module.addImport("fuzz_support", fuzz_support);
    return b.addObject(.{ .name = name, .root_module = module });
}

fn add_smoke(
    b: *std.Build,
    name: []const u8,
    source: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    fuzz_support: *std.Build.Module,
) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("fuzz_support", fuzz_support);
    return b.addExecutable(.{ .name = name, .root_module = module });
}
