const std = @import("std");
const examples = @import("../examples.zig");
const fuzzing = @import("../fuzzing.zig");
const sanitizers = @import("../sanitizers.zig");
const sql = @import("../sql.zig");
const sql_bench = @import("../sql_bench.zig");
const template_bench = @import("../template_bench.zig");
const testing = @import("../testing.zig");
const vendor = @import("../vendor/root.zig");

/// Step handles produced by the native testing graph.
pub const Steps = testing.Steps;

pub fn inject(
    b: *std.Build,
    version: std.SemanticVersion,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    target_is_native: bool,
) Steps {
    const sanitizer = sanitizers.configure(b, target, target_is_native);
    const sql_config = sql.configure(b, target, optimize, sanitizer);
    const zslay_dependency = b.dependency("zslay", .{ .target = target, .optimize = optimize });
    const xev_dependency = b.dependency("libxev", .{ .target = target, .optimize = optimize });
    const zslay = zslay_dependency.module("zslay");
    // The pinned dependency is the maintained downstream fork; XEV-001 lives
    // in its integration branch, so no local source overlay is applied.
    const xev_impl = xev_dependency.module("xev");
    // Transport code imports this shim as "xev" so the loop can fall back from
    // io_uring to epoll at runtime; the fork is imported underneath.
    const xev = b.createModule(.{
        .root_source_file = b.path("src/core/xev.zig"),
        .target = target,
        .optimize = optimize,
    });
    xev.addImport("xev_impl", xev_impl);

    const module = b.addModule("uWebZockets", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = if (sanitizer.sanitize) .full else null,
        .omit_frame_pointer = if (sanitizer.instrument_c) false else null,
    });
    module.link_libc = true;
    module.link_libcpp = true;
    module.addImport("zslay", zslay);
    module.addImport("xev", xev);
    sql_config.attach(module);

    const archive_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = if (sanitizer.sanitize) .full else null,
        .omit_frame_pointer = if (sanitizer.instrument_c) false else null,
        .link_libc = true,
        .link_libcpp = true,
    });
    archive_module.addImport("zslay", zslay);
    archive_module.addImport("xev", xev);
    archive_module.addImport("module_options", sql_config.options_module);
    if (sql_config.sqlite_c) |sqlite_c| archive_module.addImport("sqlite_c", sqlite_c);

    const library = b.addLibrary(.{
        .linkage = .static,
        .name = "uWebZockets",
        .root_module = archive_module,
        .version = version,
    });
    const dependencies = vendor.configure(b, target, optimize, sanitizer);
    dependencies.add_includes(module);
    dependencies.add_includes(archive_module);
    module.addImport("c", dependencies.c_module);
    archive_module.addImport("c", dependencies.c_module);
    archive_module.addCSourceFile(.{
        .file = b.path("src/quic/lsquic_shim.c"),
        .flags = sanitizer.c_flags(),
    });
    vendor.add_platform_libraries(archive_module, target);
    module.linkLibrary(library);
    dependencies.link(module);
    sanitizer.attach(module);

    const archive_check: ?*std.Build.Step.Run = if (has_path(b, "scripts/check_static_archive.sh")) check: {
        const run = b.addSystemCommand(&.{ "sh", b.pathFromRoot("scripts/check_static_archive.sh") });
        run.addFileArg(library.getEmittedBin());
        break :check run;
    } else null;
    const install_library = b.addInstallArtifact(library, .{});
    if (archive_check) |check| install_library.step.dependOn(&check.step);
    b.getInstallStep().dependOn(&install_library.step);
    const library_step = b.step("lib", "Build and install only the static library");
    library_step.dependOn(&install_library.step);
    if (sql_config.sqlite_library) |sqlite_library| {
        const install_sqlite = b.addInstallArtifact(sqlite_library, .{});
        library_step.dependOn(&install_sqlite.step);
        b.getInstallStep().dependOn(&install_sqlite.step);
    }

    const install_header = b.addInstallHeaderFile(b.path("include/uWebZockets.h"), "uWebZockets.h");
    b.getInstallStep().dependOn(&install_header.step);
    library_step.dependOn(&install_header.step);
    install_vendor_libraries(b, dependencies, library_step);

    if (has_path(b, "examples")) {
        examples.inject(b, target, optimize, module, sanitizer, sql_config);
    }
    if (has_path(b, "benchmarks/sql_query_probe.zig") and has_path(b, "benchmarks/sql_cluster_server.zig")) {
        sql_bench.inject(b, target, optimize, module, xev, sanitizer, sql_config.enabled);
    }
    const test_steps: Steps = if (has_path(b, "tests"))
        testing.inject(
            b,
            target,
            optimize,
            module,
            library,
            archive_check,
            dependencies,
            sanitizer,
            zslay,
            xev,
            sql_config,
        )
    else
        empty_test_steps(b);
    if (has_path(b, "benchmarks/template_escape.zig")) {
        const template_bench_step = template_bench.inject(b, target, optimize);
        test_steps.test_step.dependOn(template_bench_step);
    }
    if (has_path(b, "fuzz")) {
        fuzzing.inject(b, target, optimize, dependencies, sanitizer, zslay, xev, sql_config);
    }
    return .{ .test_step = test_steps.test_step, .test_compile = test_steps.test_compile };
}

/// Returns whether a repository-relative path exists in this package.
fn has_path(b: *std.Build, sub_path: []const u8) bool {
    b.build_root.handle.access(b.graph.io, sub_path, .{}) catch return false;
    return true;
}

/// Keeps the public test step names available when repository tests are absent.
fn empty_test_steps(b: *std.Build) Steps {
    return .{
        .test_step = b.step("test", "Run tests"),
        .test_compile = b.step("test-compile", "Compile tests without running them"),
    };
}

fn install_vendor_libraries(
    b: *std.Build,
    dependencies: vendor.Artifacts,
    library_step: *std.Build.Step,
) void {
    const libraries = [_]*std.Build.Step.Compile{
        dependencies.bssl.ssl,
        dependencies.bssl.crypto,
        dependencies.lsquic.library,
        dependencies.deflate.library,
        dependencies.z.library,
    };
    for (libraries) |artifact| {
        const install = b.addInstallArtifact(artifact, .{});
        b.getInstallStep().dependOn(&install.step);
        library_step.dependOn(&install.step);
    }
}
