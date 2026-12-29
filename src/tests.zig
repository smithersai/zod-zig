const std = @import("std");
const z = @import("root.zig");
const t = std.testing;
const fields = [_]z.Field{
    .{ .name = "name", .schema = &.{ .string = .{ .min = 1, .max = 4 } } },
    .{ .name = "count", .schema = &.{ .number = .{ .integer = true } }, .default = .{ .number = 5 } },
    .{ .name = "tags", .schema = &.{ .array = .{ .item = &.{ .string = .{} } } }, .optional = true },
};
const schema = z.Schema{ .object = .{ .fields = &fields } };

test "strip extras, materialize default and preserve ownership" {
    var input = "{\"name\":\"🚀\",\"extra\":true}".*;
    var result = try z.safeParse(t.allocator, &schema, &input, .{});
    defer result.deinit();
    @memset(&input, 0);
    const obj = result.outcome.success.object;
    try t.expectEqual(2, obj.count());
    try t.expectEqualStrings("🚀", obj.get("name").?.string);
    try t.expectEqual(5.0, obj.get("count").?.float);
}

test "nested validation path keeps the array index numeric" {
    var result = try z.safeParse(t.allocator, &schema, "{\"name\":\"a\",\"tags\":[\"ok\",4]}", .{});
    defer result.deinit();
    const issue = result.outcome.failure;
    try t.expectEqual(z.Code.invalid_type, issue.code);
    try t.expectEqualStrings("tags", issue.path[0].key);
    try t.expectEqual(1, issue.path[1].index);
}

const Text = []const u8;

fn accepts(s: *const z.Schema, input: Text) !void {
    var result = try z.safeParse(t.allocator, s, input, .{});
    defer result.deinit();
    try t.expect(result.outcome == .success);
}

fn rejects(s: *const z.Schema, input: Text, code: z.Code) !void {
    var result = try z.safeParse(t.allocator, s, input, .{});
    defer result.deinit();
    try t.expect(result.outcome == .failure);
    try t.expectEqual(code, result.outcome.failure.code);
}

test "length counts scalar values rather than bytes or grapheme clusters" {
    const one = z.Schema{ .string = .{ .min = 1, .max = 1 } };
    try accepts(&one, "\"😀\"");
    try rejects(&one, "\"a\\u0301\"", .too_big);
    try rejects(&one, "\"\"", .too_small);
    try rejects(&one, "false", .invalid_type);
}

test "safe integers, decimal exponents, and exclusive bounds" {
    const int = z.Schema{ .number = .{ .integer = true } };
    for ([_]Text{ "-9007199254740991", "9007199254740991", "1.0", "1e2" }) |v| try accepts(&int, v);
    try rejects(&int, "9007199254740992", .too_big);
    try rejects(&int, "-9007199254740992", .too_small);
    try rejects(&int, "-1.25", .invalid_type);
    try rejects(&int, "1e999", .invalid_type);
    try rejects(&int, "\"1\"", .invalid_type);
    const interval = z.Schema{ .number = .{ .min = 0, .max = 1, .exclusive_min = true, .exclusive_max = true } };
    try rejects(&interval, "0", .too_small);
    try rejects(&interval, "1", .too_big);
    try accepts(&interval, "0.5");
    try accepts(&.{ .number = .{} }, "123456789012345678901");
}

test "extra key policy only changes unrecognized input" {
    const input = "{\"name\":\"a\",\"tags\":[],\"extra\":true}";
    const strict = z.Schema{ .object = .{ .fields = &fields, .extra = .strict } };
    try rejects(&strict, input, .unrecognized_keys);
    try rejects(&strict, "{\"extra\":true}", .invalid_type);
    try rejects(&strict, "[]", .invalid_type);
    const loose = z.Schema{ .object = .{ .fields = &fields, .extra = .loose } };
    var result = try z.safeParse(t.allocator, &loose, input, .{});
    defer result.deinit();
    const obj = result.outcome.success.object;
    try t.expect(obj.get("extra").?.bool);
    try t.expectEqual(4, obj.count());
    try t.expectEqual(5.0, obj.get("count").?.float);
}

test "optional fields can be absent but explicit null needs nullable" {
    const s = z.Schema{ .object = .{ .fields = &.{
        .{ .name = "key", .schema = &.{ .nullable = &.boolean }, .optional = true },
        .{ .name = "flag", .schema = &.boolean, .optional = true },
        .{ .name = "mode", .schema = &.{ .enumeration = &.{ "fast", "safe" } }, .default = .{ .string = "safe" } },
        .{ .name = "required", .schema = &.{ .literal = .{ .number = 3 } }, .default = .{ .number = 3 } },
        .{ .name = "cache", .schema = &.boolean, .default = .{ .boolean = false } },
        .{ .name = "empty", .schema = &.nil, .default = .nil },
    } } };
    var result = try z.safeParse(t.allocator, &s, "{\"key\":null}", .{});
    defer result.deinit();
    const data = result.outcome.success.object;
    try t.expect(data.get("key").? == .null);
    try t.expect(!data.contains("flag"));
    try t.expectEqualStrings("safe", data.get("mode").?.string);
    try t.expect(data.get("empty").? == .null);
    try t.expect(!data.get("cache").?.bool);
    try accepts(&s, "{\"key\":false,\"flag\":true,\"mode\":\"fast\",\"required\":3}");
    try rejects(&s, "{\"flag\":null}", .invalid_type);
    try rejects(&s, "{\"mode\":\"tiny\"}", .invalid_value);
    try rejects(&s, "{\"mode\":1}", .invalid_value);
    try rejects(&s, "{\"required\":\"3\"}", .invalid_value);
}

test "missing constrained fields report the expected issue and own the path" {
    var key = "mode".*;
    const item = z.Schema{ .nullable = &.{ .enumeration = &.{ "fast", "safe" } } };
    const spec = z.Schema{ .object = .{ .fields = &.{.{ .name = &key, .schema = &item }} } };
    var result = try z.safeParse(t.allocator, &spec, "{}", .{});
    defer result.deinit();
    @memset(&key, 0);
    try t.expectEqual(z.Code.invalid_value, result.outcome.failure.code);
    try t.expectEqualStrings("mode", result.outcome.failure.path[0].key);
}

test "tuple and array lengths take precedence over element errors" {
    const pair = z.Schema{ .tuple = &.{ .boolean, .nil } };
    try accepts(&pair, "[true,null]");
    try rejects(&pair, "[1]", .too_small);
    try rejects(&pair, "[1,null,0]", .too_big);
    try rejects(&pair, "[true,false]", .invalid_type);
    try rejects(&pair, "{}", .invalid_type);
    const items = z.Schema{ .array = .{ .item = &.boolean, .length = .{ .max = 1 } } };
    try rejects(&items, "[1,2]", .too_big);
    try accepts(&items, "[true]");
}

test "union restores the path for later branches, propagates hard errors" {
    const choice = z.Schema{ .alternatives = &.{ schema, .{ .record = &.boolean } } };
    try accepts(&choice, "{\"name\":false}");
    try rejects(&choice, "42", .invalid_union);
    try rejects(&.{ .object = .{ .fields = &.{.{ .name = "x", .schema = &choice }} } }, "{}", .invalid_union);
    var result = try z.safeParse(t.allocator, &choice, "{\"name\":42}", .{});
    defer result.deinit();
    try t.expectEqual(0, result.outcome.failure.path.len);
    try t.expectError(error.VisitLimit, z.safeParse(t.allocator, &choice, "{}", .{ .max_visits = 1 }));
    try t.expectError(error.DepthLimit, z.safeParse(t.allocator, &choice, "{}", .{ .max_depth = 0 }));
}

test "JSON syntax, schema validation and depth limits are distinct" {
    try t.expectError(error.InvalidJson, z.safeParse(t.allocator, &schema, "{", .{}));
    try t.expectError(error.DepthLimit, z.safeParse(t.allocator, &schema, "{}", .{ .max_depth = 0 }));
    try accepts(&.unknown, "{\"anything\":[1,null]}");
    try accepts(&.{ .literal = .{ .string = "ok" } }, "\"ok\"");
    try accepts(&.{ .literal = .{ .boolean = true } }, "true");
    try accepts(&.{ .literal = .nil }, "null");
    try rejects(&.{ .literal = .{ .string = "ok" } }, "\"no\"", .invalid_value);
    try rejects(&.{ .record = &.boolean }, "null", .invalid_type);
}

fn allocations(allocator: std.mem.Allocator) !void {
    for ([_]Text{ "{\"name\":\"🚀\",\"tags\":[\"a\",\"b\"]}", "{\"name\":\"a\",\"tags\":[1]}" }) |input| {
        var result = try z.safeParse(allocator, &schema, input, .{});
        defer result.deinit();
    }
}

test "successful outputs and nested failure paths release every allocation" {
    try t.checkAllAllocationFailures(t.allocator, allocations, .{});
}

test "a single union member retains the branch's issue" {
    const single = z.Schema{ .alternatives = &.{.{ .enumeration = &.{"ok"} }} };
    try rejects(&single, "null", .invalid_value);
    try rejects(&.{ .object = .{ .fields = &.{.{ .name = "x", .schema = &single }} } }, "{}", .invalid_value);
    const permissive = z.Schema{ .alternatives = &.{ .boolean, .unknown } };
    try rejects(&.{ .object = .{ .fields = &.{.{ .name = "x", .schema = &permissive }} } }, "{}", .invalid_type);
    try accepts(&permissive, "42");
}

test "default collections are independent and own their storage" {
    const config = z.Schema{ .object = .{ .fields = &.{
        .{ .name = "list", .schema = &.{ .array = .{ .item = &.boolean } }, .default = .empty_array },
        .{ .name = "bag", .schema = &.{ .record = &.unknown }, .default = .empty_object },
    } } };
    var result = try z.safeParse(t.allocator, &config, "{}", .{});
    defer result.deinit();
    var items = result.outcome.success.object.get("list").?.array;
    try items.append(.{ .bool = true });
    try t.expect(items.items[0].bool);
    try t.expectEqual(0, result.outcome.success.object.get("bag").?.object.count());
}

test "record first issue follows JavaScript ordering for index-like keys" {
    const record = z.Schema{ .record = &.boolean };
    for ([_]Text{
        "{\"b\":null,\"2\":\"a\",\"1\":\"b\"}",
        "{\"100\":1,\"2\":2,\"1\":\"a\"}",
        "{\"4294967296\":null,\"01\":null,\"\":null,\"1\":null}",
    }) |source| {
        var result = try z.safeParse(t.allocator, &record, source, .{});
        defer result.deinit();
        try t.expectEqualStrings("1", result.outcome.failure.path[0].key);
    }
    var result = try z.safeParse(t.allocator, &record, "{\"foo\":true,\"1\":false,\"01\":true,\"2\":true}", .{});
    defer result.deinit();
    const keys = result.outcome.success.object.keys();
    for (keys, [_]Text{ "1", "2", "foo", "01" }) |key, expected| try t.expectEqualStrings(expected, key);
}

test "a short list retains the path to a rejected member" {
    const arr = z.Schema{ .array = .{ .item = &schema, .length = .{ .min = 2, .max = 2 } } };
    var result = try z.safeParse(t.allocator, &arr, "[{}]", .{});
    defer result.deinit();
    const issue = result.outcome.failure;
    try t.expectEqual(z.Code.invalid_type, issue.code);
    try t.expectEqual(0, issue.path[0].index);
    try t.expectEqualStrings("name", issue.path[1].key);
    try rejects(&arr, "[]", .too_small);
}

test "UTF-16 length is explicit per string and preserves nested issue paths" {
    const one = z.Schema{ .string = .{ .min = 1, .max = 1, .string_unit = .utf16 } };
    const two = z.Schema{ .string = .{ .min = 2, .max = 2, .string_unit = .utf16 } };
    try accepts(&one, "\"é\"");
    try accepts(&one, "\"\\uffff\"");
    try rejects(&one, "\"🚀\"", .too_big);
    try rejects(&two, "\"a\"", .too_small);
    try accepts(&two, "\"\\ud800\\udc00\"");
    try accepts(&two, "\"e\\u0301\"");
    try accepts(&two, "\"🚀\"");
    try rejects(&two, "\"a🚀\"", .too_big);
    const list = z.Schema{ .array = .{ .item = &one, .length = .{ .max = 2 } } };
    var result = try z.safeParse(t.allocator, &list, "[\"x\",\"🚀\"]", .{});
    defer result.deinit();
    try t.expectEqual(z.Code.too_big, result.outcome.failure.code);
    try t.expectEqual(1, result.outcome.failure.path[0].index);
    try accepts(&.{ .string = .{ .max = 1 } }, "\"🚀\"");
}

const start_event: z.Schema = .{ .object = .{ .fields = &.{
    fields[0],
    .{ .name = "kind", .schema = &.{ .literal = .{ .string = "start" } } },
} } };
const stop_event: z.Schema = .{ .object = .{ .fields = &.{
    .{ .name = "kind", .schema = &.{ .literal = .{ .string = "stop" } } },
    fields[1],
} } };
const event: z.Schema = .{ .discriminated = .{ .key = "kind", .members = &.{ &start_event, &stop_event } } };

test "selection validates only the matched object and applies its defaults" {
    var result = try z.safeParse(t.allocator, &event, "{\"kind\":\"stop\",\"name\":0}", .{ .max_visits = 3 });
    defer result.deinit();
    const obj = result.outcome.success.object;
    try t.expectEqual(2, obj.count());
    try t.expectEqual(5.0, obj.get("count").?.float);
    try t.expect(obj.get("name") == null);
    try t.expectError(error.VisitLimit, z.safeParse(t.allocator, &event, "{\"kind\":\"stop\"}", .{ .max_visits = 2 }));
    try t.expectError(error.DepthLimit, z.safeParse(t.allocator, &event, "{}", .{ .max_depth = 0 }));
}

test "an unknown tag and a bad field have distinct, owned paths" {
    const list: z.Schema = .{ .array = .{ .item = &event } };
    const sources = [_]Text{ "{}", "{\"kind\":false}", "{\"kind\":\"other\"}", "{\"kind\":\"start\"}" };
    for (sources, 0..) |item, i| {
        var result = blk: {
            const input = try std.fmt.allocPrint(t.allocator, "[{{\"kind\":\"stop\"}},{s}]", .{item});
            defer t.allocator.free(input);
            break :blk try z.safeParse(t.allocator, &list, input, .{});
        };
        defer result.deinit();
        const issue = result.outcome.failure;
        try t.expectEqual(if (i == 3) z.Code.invalid_type else z.Code.invalid_union, issue.code);
        try t.expectEqual(2, issue.path.len);
        try t.expectEqual(1, issue.path[0].index);
        try t.expectEqualStrings(if (i == 3) "name" else "kind", issue.path[1].key);
    }
    try rejects(&event, "null", .invalid_type);
}

test "malformed member declarations cannot silently select the first matching tag" {
    const tag = z.Discriminated.tag;
    try t.expect(tag("kind", &.boolean) == null);
    try t.expect(tag("unknown", &start_event) == null);
    try t.expect(tag("name", &start_event) == null);
    try t.expect(tag("name", &.{ .object = .{ .fields = &.{.{
        .name = "name",
        .schema = &.{ .literal = .{ .number = 1 } },
    }} } }) == null);
    try t.expect(event.discriminated.select(.null) == null);
    const duplicate: z.Schema = .{ .discriminated = .{ .key = "kind", .members = &.{ &stop_event, &stop_event } } };
    try rejects(&duplicate, "{\"kind\":\"stop\"}", .invalid_union);
    const wrong: z.Schema = .{ .discriminated = .{ .key = "kind", .members = &.{ &stop_event, &.boolean } } };
    try rejects(&wrong, "{\"kind\":\"stop\"}", .invalid_union);
}
