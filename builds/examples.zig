const std = @import("std");
const sanitizers = @import("sanitizers.zig");
const sql = @import("sql.zig");

/// One runnable example exposed as its own build step.
const Example = struct {
    name: []const u8,
    source: []const u8,
    description: []const u8,
    passthru_args: bool = false,
    requires_sqlite: bool = false,
};

const examples = [_]Example{
    .{ .name = "hello_world", .source = "examples/hello_world.zig", .description = "Run the hello_world example" },
    .{ .name = "https_server", .source = "examples/https_server.zig", .description = "Run the ephemeral HTTPS example server" },
    .{ .name = "chat_server", .source = "examples/chat_server.zig", .description = "Run the chat_server example" },
    .{ .name = "http3_server", .source = "examples/http3_server.zig", .description = "Run the HTTP/3 example server" },
    .{ .name = "rpc_server", .source = "examples/rpc_server.zig", .description = "Run the JSON-RPC example server" },
    .{ .name = "basic_microservice", .source = "examples/basic_microservice.zig", .description = "Run the microservice preset example" },
    .{ .name = "custom_builder", .source = "examples/custom_builder.zig", .description = "Run the custom builder example" },
    .{ .name = "shared_nothing_cluster", .source = "examples/shared_nothing_cluster.zig", .description = "Run the shared-nothing worker group example" },
    .{ .name = "tls_cluster", .source = "examples/tls_cluster.zig", .description = "Run the TLS-enabled worker group example" },
    .{ .name = "delay_server", .source = "examples/delay_server.zig", .description = "Run the async /delay timing-wheel example" },
    .{ .name = "sse_tokens", .source = "examples/sse_tokens.zig", .description = "Run the Server-Sent Events token stream example" },
};

const sql_examples = [_]Example{
    .{ .name = "sql_httparena", .source = "examples/sql_httparena.zig", .description = "Run the HttpArena async-db, fortunes and delay routes" },
    .{ .name = "sql_postgres", .source = "examples/sql_postgres.zig", .description = "Run the bounded PostgreSQL World routes" },
    .{ .name = "sql_transactions", .source = "examples/sql_transactions.zig", .description = "Run the transaction and outbox example" },
};

const jobs_examples = [_]Example{
    .{
        .name = "jobs_postgres",
        .source = "examples/jobs_postgres.zig",
        .description = "Run a detached PostgreSQL job in a dedicated example database",
    },
    .{
        .name = "jobs_postgres_transaction",
        .source = "examples/jobs_postgres_transaction.zig",
        .description = "Commit PostgreSQL changes and a durable job in one transaction",
    },
    .{
        .name = "jobs_sqlite",
        .source = "examples/jobs_sqlite.zig",
        .description = "Commit an order and its receipt job together in SQLite",
        .requires_sqlite = true,
    },
    .{
        .name = "jobs_scheduled",
        .source = "examples/jobs_scheduled.zig",
        .description = "Run two occurrences of an interval job in SQLite",
        .requires_sqlite = true,
    },
};

/// Native examples that require one or more optional modules.
pub const Features = struct {
    mcp: bool,
    sessions: bool,
    jwt: bool,
    cache: bool,
    observability: bool,
    s3: bool,
};

pub fn inject(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    module: *std.Build.Module,
    sanitizer: sanitizers.Config,
    sql_config: sql.Config,
    xev: *std.Build.Module,
    recipes: *std.Build.Step,
    features: Features,
) void {
    for (examples) |example| {
        _ = add_example(b, target, optimize, module, sanitizer, example);
    }
    if (features.s3) {
        const compile = b.step("s3-examples", "Install MinIO and presigned upload examples");
        recipes.dependOn(compile);
        const storage_examples = [_]Example{
            .{ .name = "s3_minio", .source = "examples/s3_minio.zig", .description = "Read a MinIO object from a worker route" },
            .{ .name = "s3_presigned_upload", .source = "examples/s3_presigned_upload.zig", .description = "Upload an example object with a presigned URL" },
        };
        for (storage_examples) |example| {
            const executable = add_example(b, target, optimize, module, sanitizer, example);
            compile.dependOn(&b.addInstallArtifact(executable, .{}).step);
        }
    }
    if (features.mcp) {
        const server = add_example(b, target, optimize, module, sanitizer, .{
            .name = "mcp_server",
            .source = "examples/mcp_server.zig",
            .description = "Run the authenticated MCP tools example",
        });
        const compile = b.step("mcp-example", "Install the Streamable HTTP MCP server");
        recipes.dependOn(compile);
        compile.dependOn(&b.addInstallArtifact(server, .{}).step);
    }
    if (features.observability) {
        const server = add_example(b, target, optimize, module, sanitizer, .{
            .name = "observability",
            .source = "examples/observability.zig",
            .description = "Run the metrics, JSON access log and tracing example",
        });
        const compile = b.step("observability-example", "Install the observability example without starting it");
        recipes.dependOn(compile);
        compile.dependOn(&b.addInstallArtifact(server, .{}).step);
    }
    if (features.cache) {
        const compile = b.step("cache-examples", "Install the enabled worker cache examples");
        recipes.dependOn(compile);
        const fragments = add_example(b, target, optimize, module, sanitizer, .{
            .name = "cache_fragments",
            .source = "examples/cache_fragments.zig",
            .description = "Cache a rendered fragment and generate an HTTP ETag",
        });
        compile.dependOn(&b.addInstallArtifact(fragments, .{}).step);
        if (sql_config.sqlite_enabled) {
            const idempotency = add_example(b, target, optimize, module, sanitizer, .{
                .name = "cache_idempotency",
                .source = "examples/cache_idempotency.zig",
                .description = "Replay SQLite receipts through a bounded worker cache",
            });
            compile.dependOn(&b.addInstallArtifact(idempotency, .{}).step);
        }
        if (features.sessions) {
            const sessions = add_example(b, target, optimize, module, sanitizer, .{
                .name = "cache_sessions",
                .source = "examples/cache_sessions.zig",
                .description = "Look up display preferences after verifying a session",
            });
            compile.dependOn(&b.addInstallArtifact(sessions, .{}).step);
        }
    }
    if (features.sessions and features.jwt) {
        const auth = add_example(b, target, optimize, module, sanitizer, .{
            .name = "auth_routes",
            .source = "examples/auth_routes.zig",
            .description = "Run the HTTPS session, bearer-token and JWKS routes",
            .passthru_args = true,
        });
        const compile = b.step("auth-example", "Install the HTTPS authentication example without starting it");
        recipes.dependOn(compile);
        compile.dependOn(&b.addInstallArtifact(auth, .{}).step);
    }
    if (target.result.os.tag == .linux) {
        const rolling = add_example(b, target, optimize, module, sanitizer, .{
            .name = "rolling_server",
            .source = "examples/rolling_server.zig",
            .description = "Run the Linux rolling restart example",
        });
        const install = b.step("rolling-example", "Install the Linux rolling restart example");
        install.dependOn(&b.addInstallArtifact(rolling, .{}).step);
        const benchmark = add_example(b, target, optimize, module, sanitizer, .{
            .name = "sse_benchmark",
            .source = "examples/sse_benchmark.zig",
            .description = "Run the TLS SSE delivery benchmark server",
        });
        benchmark.root_module.addImport("xev", xev);
        const compile = b.step("sse-benchmark-server", "Install the TLS SSE delivery benchmark server");
        compile.dependOn(&b.addInstallArtifact(benchmark, .{}).step);
    }
    const sql_compile = b.step("sql-examples", "Compile enabled SQL examples without starting their servers");
    if (!sql_config.enabled) return;
    if (sql_config.jobs_enabled) {
        const compile = b.step("jobs-examples", "Install the enabled SQL-backed job examples");
        recipes.dependOn(compile);
        for (jobs_examples) |example| {
            if (example.requires_sqlite and !sql_config.sqlite_enabled) continue;
            const executable = add_example(b, target, optimize, module, sanitizer, example);
            executable.root_module.addImport("xev", xev);
            compile.dependOn(&b.addInstallArtifact(executable, .{}).step);
        }
    }
    for (sql_examples) |example| {
        const executable = add_example(b, target, optimize, module, sanitizer, example);
        sql_compile.dependOn(&executable.step);
        recipes.dependOn(&b.addInstallArtifact(executable, .{}).step);
    }
    if (!sql_config.sqlite_enabled) return;
    const sqlite_example = add_example(b, target, optimize, module, sanitizer, .{
        .name = "sql_sqlite",
        .source = "examples/sql_sqlite.zig",
        .description = "Run the startup-prepared SQLite local CRUD example",
    });
    sql_compile.dependOn(&sqlite_example.step);
    recipes.dependOn(&b.addInstallArtifact(sqlite_example, .{}).step);
}

fn add_example(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    module: *std.Build.Module,
    sanitizer: sanitizers.Config,
    example: Example,
) *std.Build.Step.Compile {
    const executable = b.addExecutable(.{
        .name = example.name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(example.source),
            .target = target,
            .optimize = optimize,
        }),
    });
    executable.root_module.addImport("uWebZockets", module);
    b.installArtifact(executable);

    const run = sanitizers.add_run_artifact(b, executable, sanitizer.run);
    if (example.passthru_args) run.addPassthruArgs();
    const step = b.step(example.name, example.description);
    step.dependOn(&run.step);
    return executable;
}
