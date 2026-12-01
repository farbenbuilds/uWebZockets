const builtin = @import("builtin");
const std = @import("std");

/// Opt-in SIMD HTML escaping benchmark; compiled by the test step for
/// typechecking but not part of the default build.
pub fn inject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    // The recorded benchmark is host-specific. Default cross-triple targets
    // compile for baseline x86-64 and would report SimdUnavailable, so use the
    // host CPU model unless the caller selected one explicitly.
    const bench_target = if (target.query.cpu_model == .determined_by_arch_os and
        target.result.cpu.arch == builtin.target.cpu.arch and target.result.os.tag == builtin.target.os.tag)
    native: {
        var query = target.query;
        query.cpu_model = .native;
        break :native b.resolveTargetQuery(query);
    } else target;
    const escape = b.createModule(.{
        .root_source_file = b.path("src/template/escape.zig"),
        .target = bench_target,
        .optimize = optimize,
    });
    const root = b.createModule(.{
        .root_source_file = b.path("benchmarks/template_escape.zig"),
        .target = bench_target,
        .optimize = optimize,
    });
    root.addImport("html_escape", escape);
    root.addImport("repeat_fixture", b.createModule(.{ .root_source_file = b.path("src/fuzz/repeat_fixture.zig") }));
    const executable = b.addExecutable(.{ .name = "template_escape", .root_module = root });
    const compile = b.step("template-bench", "Build the SIMD HTML escaping benchmark");
    compile.dependOn(&executable.step);
    const run = b.addRunArtifact(executable);
    const run_step = b.step("run-template-bench", "Run the SIMD HTML escaping benchmark");
    run_step.dependOn(&run.step);
    return compile;
}
