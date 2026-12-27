const std = @import("std");
const support = @import("test_support");
const radix = support.radix;
const mcp = support.public_api.mcp;
const registry = mcp.registry;
const Metadata = mcp.Metadata;
const Schema = mcp.schema.Schema;

fn handler(_: *support.Request, _: *support.Response) void {}

fn include_tool(context: *const anyopaque, name: []const u8) bool {
    const hidden: *const []const u8 = @ptrCast(@alignCast(context));
    return !std.mem.eql(u8, name, hidden.*);
}

fn contains(document: []const u8, fragment: []const u8) bool {
    return std.mem.indexOf(u8, document, fragment) != null;
}

const planet_input: Schema = .{ .object = &.{
    .{ .name = "id", .schema = .{ .integer = .{ .minimum = 1, .maximum = 42 } } },
} };

const planet_output: Schema = .{ .object = &.{
    .{ .name = "name", .schema = .{ .string = .{ .min_length = 1, .max_length = 20 } } },
} };

test "MCP registry shares exact HTTP metadata with OpenAPI when a WebSocket comes first" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    var path = "/planet/:id".*;
    try router.ws(&path, .{});
    try std.testing.expectError(error.RouteNotFound, router.describe(.get, &path, &.{}));
    try router.get(&path, handler);
    try router.post(&path, handler);
    try std.testing.expectError(error.RouteNotFound, router.describe(.get, "/planet/1", &.{}));
    try std.testing.expectError(error.RouteNotFound, router.describe(.head, &path, &.{}));
    const metadata = Metadata{
        .operation_id = "planet_lookup",
        .summary = "Lookup",
        .description = "Find a \"planet\"",
        .tags = &.{ "catalog", "planet" },
        .input_schema = planet_input,
        .output_schema = planet_output,
        .mcp = .{},
    };
    try router.describe(.get, &path, &metadata);
    try std.testing.expectError(error.RouteAlreadyDescribed, router.describe(.get, &path, &.{}));
    try router.describe(.post, &path, &.{
        .deprecated = true,
        .input_schema = .{ .object = &.{.{ .name = "label", .schema = .{ .string = .{} } }} },
        .mcp = .{},
    });
    @memset(&path, 'z');

    var tools = registry.Registry{};
    try tools.build(&router);
    try std.testing.expectEqual(1, tools.items().len);
    const tool = tools.get("planet_lookup").?;
    try std.testing.expectEqualStrings("/planet/:id", tool.path);
    try std.testing.expectEqual(.get, tool.method);
    try std.testing.expect(tool.metadata == &metadata);
    try std.testing.expect(!tool.destructive());
    var bytes: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try tool.write(&writer);
    const json = writer.buffered();
    try std.testing.expect(try std.json.Scanner.validate(std.testing.allocator, json));
    try std.testing.expect(contains(json, "\"title\":\"Lookup\""));
    try std.testing.expect(contains(json, "\"description\":\"Find a \\\"planet\\\"\""));
    try std.testing.expect(contains(json, "\"readOnlyHint\":true"));
    try std.testing.expect(contains(json, "\"inputSchema\":{\"type\":\"object\""));
    try std.testing.expect(contains(json, "\"outputSchema\":{\"type\":\"object\""));
    try std.testing.expect(contains(json, "\"additionalProperties\":false"));

    const spec = try router.write_openapi(&bytes, .{});
    try std.testing.expect(try std.json.Scanner.validate(std.testing.allocator, spec));
    try std.testing.expect(contains(spec, "\"/planet/{id}\""));
    try std.testing.expect(contains(spec, "\"x-websocket\":true"));
    try std.testing.expect(contains(spec, "\"operationId\":\"planet_lookup\""));
    try std.testing.expect(contains(spec, "\"summary\":\"Lookup\""));
    try std.testing.expect(contains(spec, "\"tags\":[\"catalog\",\"planet\"]"));
    try std.testing.expect(contains(spec, "\"deprecated\":true"));
    try std.testing.expect(contains(spec, "\"parameters\":[{\"name\":\"id\",\"in\":\"path\""));
    try std.testing.expect(contains(spec, "\"required\":true,\"schema\":{\"type\":\"integer\""));
    try std.testing.expect(contains(spec, "\"requestBody\""));
    try std.testing.expectEqual(1, std.mem.count(u8, spec, "\"requestBody\""));
    try std.testing.expect(contains(spec, "\"properties\":{\"label\""));
    try std.testing.expect(contains(spec, "\"minimum\":1,\"maximum\":42"));
    try std.testing.expect(contains(spec, "\"minLength\":1,\"maxLength\":20"));
    try std.testing.expect(!contains(spec, "\"mcp\""));
}

test "MCP registry captures and procedure parameters do not declare a raw HTTP request body" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.get("/read/:id", handler);
    try router.head("/check/:id", handler);
    try router.delete("/erase/:id", handler);
    try router.post("/rpc", handler);
    const path_metadata = Metadata{ .input_schema = planet_input, .mcp = .{} };
    try router.describe(.get, "/read/:id", &path_metadata);
    try router.describe(.head, "/check/:id", &path_metadata);
    try router.describe(.delete, "/erase/:id", &path_metadata);
    try router.describe(.post, "/rpc", &.{
        .operation_id = "find",
        .input_schema = planet_input,
        .output_schema = planet_output,
        .mcp = .{ .procedure = "catalog.find" },
    });
    var bytes: [4096]u8 = undefined;
    const spec = try router.write_openapi(&bytes, .{});
    try std.testing.expect(try std.json.Scanner.validate(std.testing.allocator, spec));
    try std.testing.expect(contains(spec, "\"operationId\":\"find\""));
    try std.testing.expectEqual(3, std.mem.count(u8, spec, "\"in\":\"path\""));
    try std.testing.expect(!contains(spec, "\"requestBody\""));
    try std.testing.expect(!contains(spec, "\"application/json\""));
    var catalog = registry.Registry{};
    try catalog.build(&router);
    var writer = std.Io.Writer.fixed(&bytes);
    try catalog.get("find").?.write(&writer);
    try std.testing.expect(contains(writer.buffered(), "\"inputSchema\""));
    try std.testing.expect(contains(writer.buffered(), "\"outputSchema\""));
}

test "MCP registry filters private routes, derives names and honors public overrides" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.get("/planet/list", handler);
    try router.describe(.get, "/planet/list", &.{ .summary = "Planets", .mcp = .{} });
    try router.post("/rpc", handler);
    try router.describe(.post, "/rpc", &.{
        .operation_id = "original",
        .summary = "Old",
        .description = "Old details",
        .mcp = .{
            .name = "new_tool",
            .title = "New",
            .description = "Details",
            .procedure = "catalog.create",
            .icons = &.{.{ .src = "https://cdn.example.com/logo.png", .mime_type = "image/png" }},
            .annotations = .{
                .read_only_hint = true,
                .destructive_hint = false,
                .idempotent_hint = true,
                .open_world_hint = false,
            },
        },
    });
    try router.get("/hidden", handler);
    try router.get("/no_opt_in", handler);
    try router.describe(.get, "/no_opt_in", &.{ .operation_id = "private" });
    try router.get("/internal", handler);
    try router.describe(.get, "/internal", &.{ .internal = true, .mcp = .{} });
    try router.get("/old", handler);
    try router.describe(.get, "/old", &.{ .deprecated = true, .mcp = .{} });
    try router.get("/disabled", handler);
    try router.describe(.get, "/disabled", &.{ .mcp = .{ .enabled = false } });
    try router.get("/filtered", handler);
    const hidden: []const u8 = "filtered";
    try router.describe(.get, "/filtered", &.{
        .mcp = .{ .filter = .{ .context = @ptrCast(&hidden), .include = include_tool } },
    });
    var tools = registry.Registry{};
    try tools.build(&router);
    try std.testing.expectEqual(2, tools.items().len);
    var bytes: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try tools.get("planet_list").?.write(&writer);
    try std.testing.expect(contains(writer.buffered(), "\"description\":\"Planets\""));
    try std.testing.expect(!contains(writer.buffered(), "outputSchema"));
    try std.testing.expect(tools.get("original") == null);
    const tool = tools.get("new_tool").?;
    writer = .fixed(&bytes);
    try tool.write(&writer);
    const json = writer.buffered();
    try std.testing.expect(try std.json.Scanner.validate(std.testing.allocator, json));
    try std.testing.expect(contains(json, "\"title\":\"New\""));
    try std.testing.expect(contains(json, "\"description\":\"Details\""));
    try std.testing.expect(contains(json, "\"readOnlyHint\":true"));
    try std.testing.expect(contains(json, "\"destructiveHint\":false"));
    try std.testing.expect(contains(json, "\"idempotentHint\":true"));
    try std.testing.expect(contains(json, "\"openWorldHint\":false"));
    try std.testing.expect(contains(json, "\"mimeType\":\"image/png\""));
    try std.testing.expect(!contains(json, "catalog.create"));
    try std.testing.expect(!contains(json, "Old"));
}

test "MCP registry rejects duplicate derived or explicit names without partial discovery" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.get("/planet/list", handler);
    try router.describe(.get, "/planet/list", &.{ .mcp = .{} });
    try router.get("/other", handler);
    try router.describe(.get, "/other", &.{ .mcp = .{ .name = "planet_list" } });
    var tools = registry.Registry{};
    try std.testing.expectError(error.DuplicateToolName, tools.build(&router));
    try std.testing.expectEqual(0, tools.items().len);
}

test "MCP registry reaches the exact capacity without truncating tool names" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    for (0..registry.max_tools) |index| {
        var buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/item/{d}", .{index});
        try router.get(path, handler);
        try router.describe(.get, path, &.{ .mcp = .{} });
    }
    var tools = registry.Registry{};
    try tools.build(&router);
    try std.testing.expectEqual(16, tools.items().len);
    try router.get("/overflow", handler);
    try router.describe(.get, "/overflow", &.{ .mcp = .{} });
    try std.testing.expectError(error.ToolCapacityReached, tools.build(&router));
}

test "MCP registry rejects unsupported routes and malformed declarations at registration" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.trace("/probe", handler);
    try std.testing.expectError(error.InvalidToolRoute, router.describe(.trace, "/probe", &.{
        .mcp = .{},
    }));
    try router.route_stream(.put, "/upload/:id", &storage);
    try std.testing.expectError(error.InvalidToolRoute, router.describe(.put, "/upload/:id", &.{
        .mcp = .{},
    }));
    try router.get("/get", handler);
    try std.testing.expectError(error.InvalidToolProcedure, router.describe(.get, "/get", &.{
        .mcp = .{ .procedure = "method" },
    }));
    try router.post("/rpc", handler);
    for ([_][]const u8{ "", "rpc.admin", "method/other", "{method}", "a\x00b" }) |name| {
        try std.testing.expectError(error.InvalidToolProcedure, router.describe(.post, "/rpc", &.{
            .mcp = .{ .procedure = name },
        }));
    }
    const too_long: [1025]u8 = @splat('a');
    try std.testing.expectError(error.MetadataTooLarge, router.describe(.get, "/get", &.{
        .description = &too_long,
    }));
    try std.testing.expectError(error.MetadataTooLarge, router.describe(.get, "/get", &.{
        .mcp = .{ .description = &too_long },
    }));
    try std.testing.expectError(error.InvalidMetadata, router.describe(.get, "/get", &.{
        .summary = "\xff",
    }));
    try std.testing.expectError(error.InvalidToolName, router.describe(.get, "/get", &.{
        .mcp = .{ .name = "not a name" },
    }));
    for ([_][]const u8{
        "file:///tmp/icon.png",
        "https://localhost/icon.png",
        "https://user:password@cdn.example.com/icon.png",
        "https://cdn.example.com/image\n.png",
        "https://cdn.example.com/i.png?token=secret",
    }) |url| {
        try std.testing.expectError(error.InvalidToolIcon, router.describe(.get, "/get", &.{
            .mcp = .{ .icons = &.{.{ .src = url, .mime_type = "image/png" }} },
        }));
    }
    try std.testing.expectError(error.InvalidToolIcon, router.describe(.get, "/get", &.{
        .mcp = .{ .icons = &.{.{
            .src = "https://cdn.example.com/index.html",
            .mime_type = "text/html",
        }} },
    }));
    try router.describe(.get, "/get", &.{ .description = too_long[1..], .mcp = .{} });
}

test "MCP registry checks nested types, bounds, duplicate keys and structured output" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.post("/planet", handler);
    try router.describe(.post, "/planet", &.{
        .input_schema = .{ .object = &.{
            .{ .name = "planets", .schema = .{ .array = &planet_input } },
            .{ .name = "on", .schema = .boolean, .required = false },
            .{
                .name = "ratio",
                .schema = .{ .number = .{ .minimum = -1.5, .maximum = 2 } },
                .required = false,
            },
        } },
        .output_schema = planet_output,
        .mcp = .{},
    });
    var tools = registry.Registry{};
    try tools.build(&router);
    const tool = tools.get("planet").?;
    const valid =
        \\{"planets":[{"id":1},{"i\u0064":42}],"on":true,"ratio":-1.5}
    ;
    const body = try tool.arguments(valid);
    try std.testing.expectEqualStrings(valid, body);
    try std.testing.expect(body.ptr == valid.ptr);
    _ = try tool.arguments("{\"planets\":[]}");
    for ([_][]const u8{
        "{}",
        "[]",
        "null",
        \\{"planets":[{"id":43}]}
        ,
        \\{"planets":[{"id":0}]}
        ,
        \\{"planets":[{"id":1.5}]}
        ,
        \\{"planets":[{"id":123456789123456789123456789}]}
        ,
        \\{"planets":[{"id":"1"}]}
        ,
        \\{"planets":[{"id":1,"i\u0064":2}]}
        ,
        \\{"planets":[],"pla\u006eets":[]}
        ,
        \\{"planets":[],"on":0}
        ,
        \\{"planets":[],"extra":false}
        ,
        \\{"planets":[],"ratio":2.01}
        ,
        \\{"planets":[],"ratio":1e999}
        ,
        \\{"planets":[{}]}
        ,
        \\{"planets":[],"on":
        ,
        \\{"planets":[]}true
        ,
    }) |invalid| {
        try std.testing.expectError(error.InvalidArguments, tool.arguments(invalid));
    }
    try tool.validate_output("{\"name\":\"earth\"}");
    try std.testing.expectError(error.InvalidOutput, tool.validate_output(""));
    try std.testing.expectError(error.InvalidOutput, tool.validate_output("{\"name\":\"\"}"));
    try std.testing.expectError(error.InvalidOutput, tool.validate_output("{\"name\":2}"));
    try std.testing.expectError(
        error.InvalidOutput,
        tool.validate_output("{\"name\":\"one\",\"name\":\"two\"}"),
    );
    try std.testing.expectError(error.InvalidOutput, tool.validate_output("{\"id\":2}"));
}

test "MCP registry wraps non-object inputs and borrows exactly the unwrapped JSON value" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.query("/search", handler);
    try router.describe(.query, "/search", &.{
        .input_schema = .{ .string = .{ .min_length = 1, .max_length = 2 } },
        .mcp = .{},
    });
    try router.put("/many", handler);
    try router.describe(.put, "/many", &.{
        .input_schema = .{ .array = &planet_input },
        .mcp = .{},
    });
    try router.delete("/remove", handler);
    try router.describe(.delete, "/remove", &.{
        .mcp = .{ .annotations = .{ .destructive_hint = false } },
    });
    try router.head("/check", handler);
    try router.describe(.head, "/check", &.{ .mcp = .{} });
    var tools = registry.Registry{};
    try tools.build(&router);
    var bytes: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    const tool = tools.get("search").?;
    try tool.write(&writer);
    const scalar = "\"properties\":{\"input\":{\"type\":\"string\"";
    try std.testing.expect(contains(writer.buffered(), scalar));
    try std.testing.expect(contains(writer.buffered(), "\"required\":[\"input\"]"));
    try std.testing.expect(contains(writer.buffered(), "\"readOnlyHint\":true"));
    const unicode = try tool.arguments(" { \"input\" :  \"éé\" } ");
    try std.testing.expectEqualStrings("\"éé\"", unicode);
    const escaped = try tool.arguments("{\"input\":\"\\u0061\"}");
    try std.testing.expectEqualStrings("\"\\u0061\"", escaped);
    try std.testing.expectError(error.InvalidArguments, tool.arguments("\"a\""));
    try std.testing.expectError(error.InvalidArguments, tool.arguments("{\"input\":\"abc\"}"));
    try std.testing.expectError(
        error.InvalidArguments,
        tool.arguments("{\"input\":\"a\",\"x\":1}"),
    );
    try std.testing.expectError(error.InvalidArguments, tool.arguments("{}"));
    const many = tools.get("many").?;
    try std.testing.expectEqualStrings(
        "[{\"id\":2}]",
        try many.arguments("{\"input\": [{\"id\":2}] }"),
    );
    writer = .fixed(&bytes);
    try many.write(&writer);
    try std.testing.expect(contains(writer.buffered(), "\"idempotentHint\":true"));
    const remove = tools.get("remove").?;
    try std.testing.expect(remove.destructive());
    try std.testing.expectError(error.InvalidArguments, remove.arguments("{\"unknown\":123}"));
    try std.testing.expectEqualStrings("{}", try remove.arguments("{}"));
    try std.testing.expect(!tools.get("check").?.destructive());
}

test "MCP registry rejects contradictory, duplicate or recursive schema declarations" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.post("/add", handler);
    var recursive: Schema = undefined;
    recursive = .{ .array = &recursive };
    for ([_]Schema{
        .{ .integer = .{ .minimum = 2, .maximum = 1 } },
        .{ .number = .{ .maximum = std.math.nan(f64) } },
        .{ .string = .{ .min_length = 2, .max_length = 1 } },
        .{ .object = &.{
            .{ .name = "dup", .schema = .boolean },
            .{ .name = "dup", .schema = .boolean },
        } },
        recursive,
    }) |invalid| {
        try std.testing.expectError(error.InvalidSchema, router.describe(.post, "/add", &.{
            .input_schema = invalid,
            .mcp = .{},
        }));
    }
    try std.testing.expectError(error.InvalidSchema, router.describe(.post, "/add", &.{
        .output_schema = .boolean,
        .mcp = .{},
    }));
}

test "MCP registry keeps internal operation metadata out of public documents" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.get("/internal/review", handler);
    try router.describe(.get, "/internal/review", &.{
        .internal = true,
        .description = "private notes",
        .mcp = .{},
    });
    try router.get("/mixed", handler);
    try router.describe(.get, "/mixed", &.{ .internal = true });
    try router.post("/mixed", handler);
    try router.describe(.post, "/mixed", &.{ .summary = "Public" });
    var buffer: [2048]u8 = undefined;
    const spec = try router.write_openapi(&buffer, .{});
    try std.testing.expect(!contains(spec, "internal"));
    try std.testing.expect(!contains(spec, "private notes"));
    try std.testing.expect(!contains(spec, "\"get\""));
    try std.testing.expect(contains(spec, "Public"));
    try std.testing.expect(try std.json.Scanner.validate(std.testing.allocator, spec));
}

test "MCP registry rejects credential patterns and internal URLs before publication" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.get("/public", handler);
    for ([_][]const u8{
        "Authorization: Bearer abc",
        "cookie: session=abc",
        "api_key=secret",
        "Password=secret",
        "go to http://internal.example/catalog",
        "https://localhost:8443/orders",
        "https://admin.internal/a",
        "https://127.0.0.1/a",
        "https://user:secret@example.com/",
        "secret\r\nX-Bad",
    }) |text| {
        try std.testing.expectError(error.InvalidMetadata, router.describe(.get, "/public", &.{
            .description = text,
        }));
        try std.testing.expectError(error.InvalidMetadata, router.describe(.get, "/public", &.{
            .mcp = .{ .description = text },
        }));
    }
    try router.describe(.get, "/public", &.{ .description = "Check the saved status." });
}

test "MCP registry checks required path parameters and terminal wildcard declarations" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    const path = "/users/:id/files/*name";
    try router.get(path, handler);
    for ([_]?Schema{
        null,
        .{ .string = .{} },
        planet_input,
        .{ .object = &.{
            .{ .name = "id", .schema = .boolean },
            .{ .name = "name", .schema = .{ .string = .{} } },
        } },
        .{ .object = &.{
            .{ .name = "id", .schema = .{ .integer = .{} } },
            .{ .name = "name", .schema = .{ .string = .{} }, .required = false },
        } },
    }) |declared| {
        try std.testing.expectError(error.InvalidSchema, router.describe(.get, path, &.{
            .input_schema = declared,
            .mcp = .{},
        }));
    }
    try router.describe(.get, path, &.{
        .input_schema = .{ .object = &.{
            .{ .name = "id", .schema = .{ .integer = .{} } },
            .{ .name = "name", .schema = .{ .string = .{} } },
        } },
        .mcp = .{},
    });
    var tools = registry.Registry{};
    try tools.build(&router);
    const tool = tools.get("users_id_files_name").?;
    try std.testing.expectEqualStrings(path, tool.path);
    var buffer: [4096]u8 = undefined;
    const document = try router.write_openapi(&buffer, .{});
    try std.testing.expect(contains(document, "\"name\":\"id\",\"in\":\"path\""));
    try std.testing.expect(contains(document, "\"name\":\"name\",\"in\":\"path\""));
    try std.testing.expect(try std.json.Scanner.validate(std.testing.allocator, document));
}

test "MCP registry integer bounds apply exactly to decimal and exponent forms" {
    const integer = Schema{ .integer = .{ .minimum = -12, .maximum = 42 } };
    const good = [_][]const u8{
        "{\"input\":-1.2e1}",
        "{\"input\":4.2e1}",
        "{\"input\":4200e-2}",
        "{\"input\":42.0}",
        "{\"input\":0.00001E+05}",
        "{\"input\":-0.000e999999}",
    };
    for (good) |json| _ = try mcp.schema.arguments(integer, json);
    for ([_][]const u8{
        "{\"input\":42.0000000000000000000000000000000000001}",
        "{\"input\":4.3e1}",
        "{\"input\":-13e0}",
        "{\"input\":1e-9999}",
        "{\"input\":9e9999}",
        "{\"input\":42.5}",
    }) |json| {
        try std.testing.expectError(error.InvalidArguments, mcp.schema.arguments(integer, json));
    }

    const full = Schema{ .integer = .{} };
    _ = try mcp.schema.arguments(full, "{\"input\":-92233720368547758080e-1}");
    _ = try mcp.schema.arguments(full, "{\"input\":9223372036854775807.0}");
    try std.testing.expectError(
        error.InvalidArguments,
        mcp.schema.arguments(full, "{\"input\":9223372036854775808.0}"),
    );
}

test "MCP registry enforces schema bounds before traversing or writing a declaration" {
    var keys: [17][2]u8 = undefined;
    var fields: [17]mcp.schema.Field = undefined;
    for (&fields, &keys, 0..) |*field, *key, index| {
        key.* = .{ 'x', 'a' + @as(u8, @intCast(index)) };
        field.* = .{ .name = key, .schema = .boolean, .required = false };
    }
    const full = Schema{ .object = fields[0..16] };
    try mcp.schema.validate(full);
    _ = try mcp.schema.arguments(full, "{\"xp\":true}");
    try std.testing.expectError(error.InvalidSchema, mcp.schema.validate(.{ .object = &fields }));
    var tree: [4]mcp.schema.Field = undefined;
    for (&tree, 0..) |*item, index| {
        item.* = .{ .name = &keys[index], .schema = full };
    }
    tree[3].schema = .{ .object = fields[0..11] };
    try mcp.schema.validate(.{ .object = &tree });
    tree[3].schema = .{ .object = fields[0..12] };
    try std.testing.expectError(error.InvalidSchema, mcp.schema.validate(.{ .object = &tree }));
    var levels: [9]Schema = undefined;
    levels[0] = .{ .object = &.{} };
    for (1..levels.len) |i| levels[i] = .{ .array = &levels[i - 1] };
    try mcp.schema.validate(levels[7]);
    _ = try mcp.schema.arguments(levels[7], "{\"input\":[[[[[[[{}]]]]]]]}");
    try std.testing.expectError(error.InvalidSchema, mcp.schema.validate(levels[8]));

    const name: [65]u8 = @splat('a');
    const max_key = Schema{ .object = &.{.{ .name = name[0..64], .schema = .boolean }} };
    try mcp.schema.validate(max_key);
    const escaped = "{\"" ++ name[0..63] ++ "\\u0061\":true}";
    _ = try mcp.schema.arguments(max_key, escaped);
    for ([_][]const u8{ &name, "", "url=https://localhost", "token=abc" }) |key| {
        const bad = Schema{ .object = &.{.{ .name = key, .schema = .boolean }} };
        try std.testing.expectError(error.InvalidSchema, mcp.schema.validate(bad));
    }
}

test "MCP registry bounds icon and title metadata and limits serialization" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.patch("/resource", handler);
    const name: [129]u8 = @splat('x');
    try std.testing.expectError(error.InvalidToolName, router.describe(.patch, "/resource", &.{
        .mcp = .{ .name = &name },
    }));
    try std.testing.expectError(error.MetadataTooLarge, router.describe(.patch, "/resource", &.{
        .mcp = .{ .title = &name },
    }));
    const tags: [9][]const u8 = @splat("tag");
    try std.testing.expectError(error.MetadataTooLarge, router.describe(.patch, "/resource", &.{
        .tags = &tags,
    }));
    const icons: [5]mcp.openapi.Icon = @splat(.{
        .src = "https://cdn.example.com/resource.jpg",
        .mime_type = "image/jpeg",
    });
    try std.testing.expectError(error.MetadataTooLarge, router.describe(.patch, "/resource", &.{
        .mcp = .{ .icons = &icons },
    }));
    try router.describe(.patch, "/resource", &.{
        .summary = name[0..128],
        .mcp = .{ .name = name[0..128], .icons = icons[0..4] },
    });
    var tools = registry.Registry{};
    try tools.build(&router);
    const tool = tools.get(name[0..128]).?;
    try std.testing.expect(tool.destructive());
    try std.testing.expect(tools.get(&name) == null);
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.WriteFailed, tool.write(&writer));
}

test "MCP registry explicit write intent tightens policy for a nominally safe operation" {
    var storage = radix.DefaultBundle{};
    var router = try radix.Router.init(storage.storage());
    try router.get("/change", handler);
    try router.describe(.get, "/change", &.{
        .mcp = .{ .annotations = .{ .read_only_hint = false } },
    });
    var tools = registry.Registry{};
    try tools.build(&router);
    const tool = tools.get("change").?;
    try std.testing.expect(tool.destructive());
    var bytes: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try tool.write(&writer);
    try std.testing.expect(contains(writer.buffered(), "\"destructiveHint\":true"));
}
