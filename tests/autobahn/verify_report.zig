const std = @import("std");

const log = std.log.scoped(.autobahn_verify);

const agent_name = "uWebZockets";
const schema_version: i64 = 1;
const pinned_image =
    "crossbario/autobahn-testsuite:0.8.2@sha256:519915fb568b04c9383f70a1c405ae3ff44ab9e35835b085239c258b6fac3074";
const expected_total: usize = 517;
const expected_ok: usize = 514;
const expected_informational: usize = 3;
const max_case_id_len: usize = 32;
const max_report_bytes: usize = 32 * 1024 * 1024;

const baseline_json = @embedFile("baseline.json");

const Classification = enum {
    ok,
    informational,

    fn from_string(value: []const u8) ?Classification {
        if (std.mem.eql(u8, value, "OK")) return .ok;
        if (std.mem.eql(u8, value, "INFORMATIONAL")) return .informational;
        return null;
    }

    fn text(self: Classification) []const u8 {
        return switch (self) {
            .ok => "OK",
            .informational => "INFORMATIONAL",
        };
    }
};

const Outcome = struct {
    behavior: Classification,
    behavior_close: Classification,
};

const Totals = struct {
    total: usize,
    ok: usize,
    informational: usize,
};

const BaselineCase = struct {
    id_buf: [max_case_id_len]u8 = undefined,
    id_len: u8 = 0,
    outcome: Outcome,

    fn id(self: *const BaselineCase) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

const Baseline = struct {
    cases: [expected_total]BaselineCase = undefined,
    len: usize = 0,
    totals: Totals,
};

const BaselineError = error{
    InvalidBaseline,
    UnsupportedSchemaVersion,
    ImageMismatch,
    InvalidTotals,
    InvalidOutcome,
    InvalidRange,
    DuplicateCase,
    UnknownOverride,
    CaseCountMismatch,
    ClassificationMismatch,
};

const ReportError = error{
    InvalidReport,
    AgentMissing,
    ExtraCase,
    MissingCase,
    DuplicateReportCase,
    ReclassifiedCase,
};

const MergeState = struct {
    seen: std.StaticBitSet(expected_total) = std.StaticBitSet(expected_total).initEmpty(),
    case_count: usize = 0,
};

const ReportDocument = struct {
    parsed: std.json.Parsed(std.json.Value),
};

const Cli = struct {
    output: ?[]const u8,
    paths: []const [:0]const u8,
};

fn parse_args(args: []const [:0]const u8) error{InvalidArguments}!Cli {
    if (args.len < 2) return error.InvalidArguments;

    var index: usize = 1;
    var output: ?[]const u8 = null;
    if (std.mem.eql(u8, args[index], "--output")) {
        if (index + 1 >= args.len) return error.InvalidArguments;
        output = args[index + 1];
        index += 2;
    }
    if (index >= args.len) return error.InvalidArguments;

    return .{ .output = output, .paths = args[index..] };
}

fn non_negative_integer(
    value: ?std.json.Value,
    comptime invalid: BaselineError,
) BaselineError!usize {
    const present = value orelse return invalid;
    const integer = switch (present) {
        .integer => |integer| integer,
        else => return invalid,
    };
    if (integer < 0) return invalid;
    return @intCast(integer);
}

fn positive_integer(
    value: ?std.json.Value,
    comptime invalid: BaselineError,
) BaselineError!usize {
    const integer = try non_negative_integer(value, invalid);
    if (integer == 0) return invalid;
    return integer;
}

fn valid_prefix(prefix: []const u8) bool {
    if (prefix.len == 0) return false;

    var component_len: usize = 0;
    for (prefix) |byte| {
        if (byte == '.') {
            if (component_len == 0) return false;
            component_len = 0;
            continue;
        }
        if (byte < '0' or byte > '9') return false;
        if (component_len == 0 and byte == '0') return false;
        component_len += 1;
    }
    return component_len != 0;
}

fn parse_outcome(value: std.json.Value) error{InvalidOutcome}!Outcome {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidOutcome,
    };
    return .{
        .behavior = classification_field(object, "behavior") orelse return error.InvalidOutcome,
        .behavior_close = classification_field(object, "behaviorClose") orelse return error.InvalidOutcome,
    };
}

fn classification_field(object: std.json.ObjectMap, key: []const u8) ?Classification {
    const value = object.get(key) orelse return null;
    const text = switch (value) {
        .string => |text| text,
        else => return null,
    };
    return Classification.from_string(text);
}

fn find_case(baseline: *const Baseline, id: []const u8) ?usize {
    for (baseline.cases[0..baseline.len], 0..) |*case, index| {
        if (std.mem.eql(u8, case.id(), id)) return index;
    }
    return null;
}

fn parse_baseline(document: std.json.Value, baseline: *Baseline) BaselineError!void {
    const root = switch (document) {
        .object => |object| object,
        else => return error.InvalidBaseline,
    };

    const version = switch (root.get("schema_version") orelse return error.InvalidBaseline) {
        .integer => |version| version,
        else => return error.InvalidBaseline,
    };
    if (version != schema_version) return error.UnsupportedSchemaVersion;

    const suite = switch (root.get("suite") orelse return error.InvalidBaseline) {
        .object => |suite| suite,
        else => return error.InvalidBaseline,
    };
    const image = switch (suite.get("image") orelse return error.InvalidBaseline) {
        .string => |image| image,
        else => return error.InvalidBaseline,
    };
    if (!std.mem.eql(u8, image, pinned_image)) return error.ImageMismatch;

    const totals_value = switch (root.get("totals") orelse return error.InvalidBaseline) {
        .object => |totals| totals,
        else => return error.InvalidTotals,
    };
    const total = try positive_integer(totals_value.get("total"), error.InvalidTotals);
    const ok = try non_negative_integer(totals_value.get("ok"), error.InvalidTotals);
    const informational = try non_negative_integer(totals_value.get("informational"), error.InvalidTotals);
    if (ok + informational != total) return error.InvalidTotals;
    if (total != expected_total or ok != expected_ok or informational != expected_informational) {
        return error.InvalidTotals;
    }
    baseline.totals = .{
        .total = total,
        .ok = ok,
        .informational = informational,
    };

    const default_outcome = try parse_outcome(root.get("default_outcome") orelse return error.InvalidBaseline);

    const ranges = switch (root.get("case_ranges") orelse return error.InvalidBaseline) {
        .array => |ranges| ranges,
        else => return error.InvalidRange,
    };
    baseline.len = 0;
    for (ranges.items) |range_value| {
        const range = switch (range_value) {
            .object => |range| range,
            else => return error.InvalidRange,
        };
        const prefix = switch (range.get("prefix") orelse return error.InvalidRange) {
            .string => |prefix| prefix,
            else => return error.InvalidRange,
        };
        if (!valid_prefix(prefix)) return error.InvalidRange;

        const first = try positive_integer(range.get("first"), error.InvalidRange);
        const last = try positive_integer(range.get("last"), error.InvalidRange);
        if (last < first or last > expected_total) return error.InvalidRange;

        var number = first;
        while (number <= last) : (number += 1) {
            if (baseline.len >= expected_total) return error.CaseCountMismatch;
            const case = &baseline.cases[baseline.len];
            const id = std.fmt.bufPrint(&case.id_buf, "{s}.{d}", .{ prefix, number }) catch {
                return error.InvalidRange;
            };
            case.id_len = @intCast(id.len);
            case.outcome = default_outcome;
            baseline.len += 1;
        }
    }
    if (baseline.len != total) return error.CaseCountMismatch;

    for (baseline.cases[0..baseline.len], 0..) |*case, index| {
        for (baseline.cases[0..index]) |*previous| {
            if (std.mem.eql(u8, case.id(), previous.id())) return error.DuplicateCase;
        }
    }

    const overrides = switch (root.get("outcome_overrides") orelse return error.InvalidBaseline) {
        .object => |overrides| overrides,
        else => return error.InvalidOutcome,
    };
    var iterator = overrides.iterator();
    while (iterator.next()) |entry| {
        const case_index = find_case(baseline, entry.key_ptr.*) orelse return error.UnknownOverride;
        baseline.cases[case_index].outcome = try parse_outcome(entry.value_ptr.*);
    }

    var behavior_ok: usize = 0;
    var behavior_informational: usize = 0;
    var close_ok: usize = 0;
    var close_informational: usize = 0;
    for (baseline.cases[0..baseline.len]) |*case| {
        switch (case.outcome.behavior) {
            .ok => behavior_ok += 1,
            .informational => behavior_informational += 1,
        }
        switch (case.outcome.behavior_close) {
            .ok => close_ok += 1,
            .informational => close_informational += 1,
        }
    }
    if (behavior_ok != ok or behavior_informational != informational) {
        return error.ClassificationMismatch;
    }
    if (close_ok != ok or close_informational != informational) {
        return error.ClassificationMismatch;
    }
}

fn merge_report(state: *MergeState, baseline: *const Baseline, document: std.json.Value) ReportError!void {
    const root = switch (document) {
        .object => |object| object,
        else => return error.InvalidReport,
    };
    const agent = switch (root.get(agent_name) orelse return error.AgentMissing) {
        .object => |agent| agent,
        else => return error.InvalidReport,
    };

    var iterator = agent.iterator();
    while (iterator.next()) |entry| {
        const case_index = find_case(baseline, entry.key_ptr.*) orelse return error.ExtraCase;
        if (state.seen.isSet(case_index)) return error.DuplicateReportCase;

        const actual = parse_outcome(entry.value_ptr.*) catch return error.InvalidReport;
        const expected = baseline.cases[case_index].outcome;
        if (actual.behavior != expected.behavior or actual.behavior_close != expected.behavior_close) {
            return error.ReclassifiedCase;
        }

        state.seen.set(case_index);
        state.case_count += 1;
    }
}

fn finish_merge(state: *const MergeState) ReportError!void {
    if (state.case_count != expected_total) return error.MissingCase;
}

fn write_merged_index(
    dir: std.Io.Dir,
    io: std.Io,
    output_path: []const u8,
    reports: []const ReportDocument,
) !void {
    if (std.fs.path.dirname(output_path)) |parent| {
        if (parent.len != 0) try dir.createDirPath(io, parent);
    }

    var file = try dir.createFile(io, output_path, .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const writer = &file_writer.interface;
    var stringify: std.json.Stringify = .{
        .writer = writer,
        .options = .{ .whitespace = .indent_2 },
    };

    try stringify.beginObject();
    try stringify.objectField(agent_name);
    try stringify.beginObject();
    for (reports) |report| {
        const root = switch (report.parsed.value) {
            .object => |object| object,
            else => return error.InvalidReport,
        };
        const agent = switch (root.get(agent_name) orelse return error.AgentMissing) {
            .object => |agent| agent,
            else => return error.InvalidReport,
        };
        var iterator = agent.iterator();
        while (iterator.next()) |entry| {
            try stringify.objectField(entry.key_ptr.*);
            try stringify.write(entry.value_ptr.*);
        }
    }
    try stringify.endObject();
    try stringify.endObject();
    try writer.writeByte('\n');
    try writer.flush();
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cli = parse_args(args) catch |err| {
        log.err("usage: autobahn_verify [--output <merged-index>] <index-path>...", .{});
        return err;
    };

    var baseline_document = try std.json.parseFromSlice(std.json.Value, init.gpa, baseline_json, .{
        .allocate = .alloc_always,
    });
    defer baseline_document.deinit();

    var baseline: Baseline = undefined;
    parse_baseline(baseline_document.value, &baseline) catch |err| {
        log.err("embedded Autobahn baseline is invalid: {s}", .{@errorName(err)});
        return err;
    };

    var reports: std.ArrayList(ReportDocument) = .empty;
    defer {
        for (reports.items) |*report| report.parsed.deinit();
        reports.deinit(init.gpa);
    }

    var merge_state: MergeState = .{};
    for (cli.paths) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            init.io,
            path,
            init.gpa,
            .limited(max_report_bytes),
        ) catch |err| {
            log.err("cannot read Autobahn report {s}: {s}", .{ path, @errorName(err) });
            return err;
        };
        defer init.gpa.free(bytes);

        const parsed = std.json.parseFromSlice(std.json.Value, init.gpa, bytes, .{
            .allocate = .alloc_always,
        }) catch |err| {
            log.err("cannot parse Autobahn report {s}: {s}", .{ path, @errorName(err) });
            return err;
        };
        reports.append(init.gpa, .{ .parsed = parsed }) catch |err| {
            parsed.deinit();
            return err;
        };

        merge_report(&merge_state, &baseline, parsed.value) catch |err| {
            log.err("Autobahn report {s}: {s}", .{ path, @errorName(err) });
            return err;
        };
    }

    finish_merge(&merge_state) catch |err| {
        log.err(
            "Autobahn reports do not match the {d}-case baseline: {s}",
            .{ expected_total, @errorName(err) },
        );
        return err;
    };

    if (cli.output) |output_path| {
        write_merged_index(std.Io.Dir.cwd(), init.io, output_path, reports.items) catch |err| {
            log.err("cannot write merged Autobahn index {s}: {s}", .{ output_path, @errorName(err) });
            return err;
        };
        log.info("wrote merged Autobahn index to {s}", .{output_path});
    }

    log.info("{d} / {d} cases match the baseline", .{ merge_state.case_count, expected_total });
    log.info(
        "protocol: {d} OK, {d} INFORMATIONAL; close: {d} OK, {d} INFORMATIONAL",
        .{ expected_ok, expected_informational, expected_ok, expected_informational },
    );
}

fn parse_embedded_baseline(allocator: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, baseline_json, .{
        .allocate = .alloc_always,
    });
}

fn build_exact_report(allocator: std.mem.Allocator, baseline: *const Baseline) !std.json.Value {
    var agent: std.json.ObjectMap = .empty;
    for (baseline.cases[0..baseline.len]) |*case| {
        var outcome: std.json.ObjectMap = .empty;
        try outcome.put(allocator, "behavior", .{ .string = case.outcome.behavior.text() });
        try outcome.put(allocator, "behaviorClose", .{ .string = case.outcome.behavior_close.text() });
        try agent.put(allocator, case.id(), .{ .object = outcome });
    }
    var root: std.json.ObjectMap = .empty;
    try root.put(allocator, agent_name, .{ .object = agent });
    return .{ .object = root };
}

fn build_report(
    allocator: std.mem.Allocator,
    case_id: []const u8,
    outcome: Outcome,
) !std.json.Value {
    var result: std.json.ObjectMap = .empty;
    try result.put(allocator, "behavior", .{ .string = outcome.behavior.text() });
    try result.put(allocator, "behaviorClose", .{ .string = outcome.behavior_close.text() });
    var agent: std.json.ObjectMap = .empty;
    try agent.put(allocator, case_id, .{ .object = result });
    var root: std.json.ObjectMap = .empty;
    try root.put(allocator, agent_name, .{ .object = agent });
    return .{ .object = root };
}

test "embedded baseline expands to 517 cases with 514 OK and 3 INFORMATIONAL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parse_embedded_baseline(arena.allocator());
    var baseline: Baseline = undefined;
    try parse_baseline(parsed.value, &baseline);

    try std.testing.expectEqual(@as(usize, 517), baseline.len);
    try std.testing.expectEqual(@as(usize, 517), baseline.totals.total);
    try std.testing.expectEqual(@as(usize, 514), baseline.totals.ok);
    try std.testing.expectEqual(@as(usize, 3), baseline.totals.informational);

    var behavior_ok: usize = 0;
    var behavior_informational: usize = 0;
    var close_ok: usize = 0;
    var close_informational: usize = 0;
    for (baseline.cases[0..baseline.len]) |*case| {
        switch (case.outcome.behavior) {
            .ok => behavior_ok += 1,
            .informational => behavior_informational += 1,
        }
        switch (case.outcome.behavior_close) {
            .ok => close_ok += 1,
            .informational => close_informational += 1,
        }
    }
    try std.testing.expectEqual(@as(usize, 514), behavior_ok);
    try std.testing.expectEqual(@as(usize, 3), behavior_informational);
    try std.testing.expectEqual(@as(usize, 514), close_ok);
    try std.testing.expectEqual(@as(usize, 3), close_informational);
}

test "baseline rejects an unsupported schema version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var parsed = try parse_embedded_baseline(arena.allocator());
    parsed.value.object.getPtr("schema_version").?.* = .{ .integer = 2 };

    var baseline: Baseline = undefined;
    try std.testing.expectError(
        error.UnsupportedSchemaVersion,
        parse_baseline(parsed.value, &baseline),
    );
}

test "baseline rejects a different pinned image digest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var parsed = try parse_embedded_baseline(arena.allocator());
    const suite = &parsed.value.object.getPtr("suite").?.object;
    suite.getPtr("image").?.* = .{ .string = "crossbario/autobahn-testsuite:0.8.2@sha256:deadbeef" };

    var baseline: Baseline = undefined;
    try std.testing.expectError(error.ImageMismatch, parse_baseline(parsed.value, &baseline));
}

test "baseline rejects totals that do not add up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var parsed = try parse_embedded_baseline(arena.allocator());
    const totals = &parsed.value.object.getPtr("totals").?.object;
    totals.getPtr("total").?.* = .{ .integer = 518 };

    var baseline: Baseline = undefined;
    try std.testing.expectError(error.InvalidTotals, parse_baseline(parsed.value, &baseline));
}

test "baseline rejects totals that add up but differ from the pinned counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var parsed = try parse_embedded_baseline(arena.allocator());
    const totals = &parsed.value.object.getPtr("totals").?.object;
    totals.getPtr("total").?.* = .{ .integer = 516 };
    totals.getPtr("ok").?.* = .{ .integer = 513 };
    totals.getPtr("informational").?.* = .{ .integer = 3 };

    var baseline: Baseline = undefined;
    try std.testing.expectError(error.InvalidTotals, parse_baseline(parsed.value, &baseline));
}

test "baseline rejects a reversed case range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var parsed = try parse_embedded_baseline(arena.allocator());
    const ranges = &parsed.value.object.getPtr("case_ranges").?.array;
    const range = &ranges.items[0].object;
    range.getPtr("first").?.* = .{ .integer = 2 };
    range.getPtr("last").?.* = .{ .integer = 1 };

    var baseline: Baseline = undefined;
    try std.testing.expectError(error.InvalidRange, parse_baseline(parsed.value, &baseline));
}

test "baseline rejects duplicate cases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var parsed = try parse_embedded_baseline(arena.allocator());
    const ranges = &parsed.value.object.getPtr("case_ranges").?.array;
    const first = &ranges.items[0].object;
    const second = &ranges.items[1].object;
    second.getPtr("prefix").?.* = first.get("prefix").?;
    second.getPtr("first").?.* = first.get("first").?;
    second.getPtr("last").?.* = first.get("last").?;

    var baseline: Baseline = undefined;
    try std.testing.expectError(error.DuplicateCase, parse_baseline(parsed.value, &baseline));
}

test "baseline rejects an override for an unknown case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parsed = try parse_embedded_baseline(allocator);
    var outcome: std.json.ObjectMap = .empty;
    try outcome.put(allocator, "behavior", .{ .string = "OK" });
    try outcome.put(allocator, "behaviorClose", .{ .string = "OK" });
    try parsed.value.object.getPtr("outcome_overrides").?.object.put(
        allocator,
        "99.99.99",
        .{ .object = outcome },
    );

    var baseline: Baseline = undefined;
    try std.testing.expectError(error.UnknownOverride, parse_baseline(parsed.value, &baseline));
}

test "merge accepts the exact baseline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parse_embedded_baseline(allocator);
    var baseline: Baseline = undefined;
    try parse_baseline(parsed.value, &baseline);

    const report = try build_exact_report(allocator, &baseline);
    var state: MergeState = .{};
    try merge_report(&state, &baseline, report);
    try finish_merge(&state);
    try std.testing.expectEqual(@as(usize, 517), state.case_count);
}

test "merge rejects a duplicate case across reports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parse_embedded_baseline(allocator);
    var baseline: Baseline = undefined;
    try parse_baseline(parsed.value, &baseline);

    const case = &baseline.cases[0];
    const report = try build_report(allocator, case.id(), case.outcome);
    var state: MergeState = .{};
    try merge_report(&state, &baseline, report);
    try std.testing.expectError(
        error.DuplicateReportCase,
        merge_report(&state, &baseline, report),
    );
}

test "merge rejects a missing case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parse_embedded_baseline(allocator);
    var baseline: Baseline = undefined;
    try parse_baseline(parsed.value, &baseline);

    const case = &baseline.cases[0];
    const report = try build_report(allocator, case.id(), case.outcome);
    var state: MergeState = .{};
    try merge_report(&state, &baseline, report);
    try std.testing.expectError(error.MissingCase, finish_merge(&state));
}

test "merge rejects an extra case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parse_embedded_baseline(allocator);
    var baseline: Baseline = undefined;
    try parse_baseline(parsed.value, &baseline);

    const report = try build_report(allocator, "99.99.99", .{
        .behavior = .ok,
        .behavior_close = .ok,
    });
    var state: MergeState = .{};
    try std.testing.expectError(
        error.ExtraCase,
        merge_report(&state, &baseline, report),
    );
}

test "merge rejects a reclassified behavior" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parse_embedded_baseline(allocator);
    var baseline: Baseline = undefined;
    try parse_baseline(parsed.value, &baseline);

    const case = &baseline.cases[0];
    try std.testing.expectEqual(Classification.ok, case.outcome.behavior);
    const report = try build_report(allocator, case.id(), .{
        .behavior = .informational,
        .behavior_close = case.outcome.behavior_close,
    });
    var state: MergeState = .{};
    try std.testing.expectError(
        error.ReclassifiedCase,
        merge_report(&state, &baseline, report),
    );
}

test "merge rejects a reclassified close behavior" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try parse_embedded_baseline(allocator);
    var baseline: Baseline = undefined;
    try parse_baseline(parsed.value, &baseline);

    const case = &baseline.cases[0];
    try std.testing.expectEqual(Classification.ok, case.outcome.behavior_close);
    const report = try build_report(allocator, case.id(), .{
        .behavior = case.outcome.behavior,
        .behavior_close = .informational,
    });
    var state: MergeState = .{};
    try std.testing.expectError(
        error.ReclassifiedCase,
        merge_report(&state, &baseline, report),
    );
}
