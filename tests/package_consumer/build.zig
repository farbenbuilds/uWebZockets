const std = @import("std");

const Observability = enum { unused, local, noop, otlp };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sql_enabled = b.option(bool, "sql", "Compile the optional SQL consumer") orelse false;
    const sqlite_enabled = b.option(bool, "sqlite", "Compile the optional SQLite consumer") orelse false;
    const jobs_enabled = b.option(bool, "jobs", "Compile the optional jobs consumer") orelse false;
    const jobs_guide = b.option(std.Build.LazyPath, "jobs-guide", "Compile the extracted jobs guide snippets");
    const exercise_jobs = b.option(bool, "exercise-jobs", "Exercise the jobs API") orelse true;
    const cache = b.option(bool, "cache", "Compile the memory cache consumer");
    const cache_guide = b.option(std.Build.LazyPath, "cache-guide", "Compile the cache guide");
    const exercise_cache = b.option(bool, "exercise-cache", "Exercise the cache API") orelse true;
    const sessions_enabled = b.option(bool, "sessions", "Compile the optional sealed-session consumer") orelse false;
    const jwt_enabled = b.option(bool, "jwt", "Compile the optional JWT consumer") orelse false;
    const s3_enabled = b.option(bool, "s3", "Compile the optional S3 consumer") orelse false;
    const exercise_s3 = b.option(bool, "exercise-s3", "Reference S3 from the consumer") orelse true;
    const mcp = b.option(bool, "mcp", "Compile the optional MCP consumer");
    const mcp_guide = b.option(std.Build.LazyPath, "mcp-guide", "Compile the MCP guide");
    const exercise_mcp = b.option(bool, "exercise-mcp", "Exercise the MCP server API") orelse true;
    const metrics = b.option(bool, "metrics", "Compile worker metrics");
    const trace = b.option(bool, "trace", "Compile tracing and OTLP");
    const exercise_observability = b.option(Observability, "exercise-observability", "Select the observability consumer") orelse .unused;
    const exercise_sql = b.option(bool, "exercise-sql", "Reference SQL from the consumer") orelse true;
    const exercise_auth = b.option(bool, "exercise-auth", "Reference sessions and JWT from the consumer") orelse true;
    const proto = b.option(bool, "proto", "Compile the Protobuf consumer") orelse false;
    const grpc = b.option(bool, "grpc", "Import gRPC and Protobuf with the native server") orelse false;
    const proto_only = proto and !grpc;
    const uwebzockets = b.dependency("uwebzockets", .{
        .target = target,
        .optimize = optimize,
        .sql = sql_enabled,
        .sqlite = sqlite_enabled,
        .jobs = jobs_enabled,
        .sessions = sessions_enabled,
        .jwt = jwt_enabled,
        .s3 = s3_enabled,
        // A null override deliberately tests the dependency's own defaults.
        .mcp = mcp,
        .cache = cache,
        .metrics = metrics,
        .trace = trace,
        .proto = proto,
        .grpc = grpc,
    });

    const executable = b.addExecutable(.{
        .name = "package_consumer",
        .root_module = b.createModule(.{
            .root_source_file = jobs_guide orelse cache_guide orelse mcp_guide orelse
                b.path(if (proto_only) "proto_only.zig" else "main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (proto_only) {
        executable.root_module.addImport("uz.proto", uwebzockets.module("uz.proto"));
    } else {
        executable.root_module.addImport("uWebZockets", uwebzockets.module("uWebZockets"));
        if (grpc) {
            executable.root_module.addImport("uz.grpc", uwebzockets.module("uz.grpc"));
            executable.root_module.addImport("uz.proto", uwebzockets.module("uz.proto"));
        }
        const options = b.addOptions();
        options.addOption(bool, "grpc", grpc);
        options.addOption(bool, "exercise_sql", exercise_sql);
        options.addOption(bool, "exercise_auth", exercise_auth);
        options.addOption(bool, "sessions", sessions_enabled);
        options.addOption(bool, "jwt", jwt_enabled);
        options.addOption(bool, "s3", s3_enabled);
        options.addOption(bool, "exercise_s3", exercise_s3);
        options.addOption(bool, "mcp", mcp orelse false);
        options.addOption(bool, "exercise_mcp", exercise_mcp);
        options.addOption(bool, "metrics", metrics orelse true);
        options.addOption(bool, "trace", trace orelse false);
        options.addOption(Observability, "exercise_observability", exercise_observability);
        options.addOption(bool, "sql", sql_enabled);
        options.addOption(bool, "sqlite", sqlite_enabled);
        options.addOption(bool, "jobs", jobs_enabled);
        options.addOption(bool, "exercise_jobs", exercise_jobs);
        options.addOption(bool, "cache", cache orelse false);
        options.addOption(bool, "exercise_cache", exercise_cache);
        executable.root_module.addOptions("consumer_options", options);
    }
    b.installArtifact(executable);

    const check = b.step("check", "Compile a downstream package consumer");
    check.dependOn(&executable.step);
}
