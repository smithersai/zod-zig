const std = @import("std");
const z = @import("zod");
const Json = std.json.Value;

const text = z.Schema{ .string = .{ .min = 1, .max = 4 } };
const integer = z.Schema{ .number = .{ .integer = true, .min = -3, .max = 100 } };
const fields = [_]z.Field{
    .{ .name = "name", .schema = &text },
    .{ .name = "count", .schema = &integer, .default = .{ .number = 5 } },
    .{ .name = "active", .schema = &.boolean, .optional = true },
    .{ .name = "note", .schema = &.{ .nullable = &.{ .string = .{} } }, .optional = true },
    .{ .name = "tags", .schema = &.{ .array = .{ .item = &.{ .string = .{} } } }, .optional = true },
};
const strip = z.Schema{ .object = .{ .fields = &fields } };

const event = z.Schema{ .discriminated = .{ .key = "kind", .members = &.{
    &.{ .object = .{ .fields = &.{
        .{ .name = "kind", .schema = &.{ .literal = .{ .string = "start" } } },
        fields[0],
    } } },
    &.{ .object = .{ .extra = .strict, .fields = &.{
        fields[1],
        .{ .name = "kind", .schema = &.{ .literal = .{ .string = "stop" } } },
    } } },
} } };

const cases = std.StaticStringMap(z.Schema).initComptime(.{
    .{ "event", event },
    .{ "events", z.Schema{ .object = .{ .fields = &.{.{ .name = "rows", .schema = &.{ .array = .{ .item = &event } } }} } } },
    .{ "text", text },
    .{ "integer", integer },
    .{ "safe", z.Schema{ .number = .{ .integer = true } } },
    .{ "positive", z.Schema{ .number = .{ .min = 0, .exclusive_min = true } } },
    .{ "mode", z.Schema{ .enumeration = &.{ "fast", "safe" } } },
    .{ "list", z.Schema{ .array = .{ .item = &.{ .number = .{ .integer = true, .min = 0 } }, .length = .{ .min = 1, .max = 4 } } } },
    .{ "bag", z.Schema{ .record = &.boolean } },
    .{ "choice", z.Schema{ .alternatives = &.{ .{ .string = .{} }, .{ .number = .{} } } } },
    .{ "tuple", z.Schema{ .tuple = &.{ .{ .string = .{} }, .boolean } } },
    .{ "strip", strip },
    .{ "strict", z.Schema{ .object = .{ .fields = &fields, .extra = .strict } } },
    .{ "loose", z.Schema{ .object = .{ .fields = &fields, .extra = .loose } } },
    .{ "nested", z.Schema{ .object = .{ .fields = &.{.{ .name = "rows", .schema = &.{ .array = .{ .item = &strip } } }} } } },
});

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, ".zig-cache/inputs.json", a, .limited(32 << 20));
    const Row = struct { name: []const u8, source: []const u8 };
    const rows = try std.json.parseFromSliceLeaky([]Row, a, bytes, .{});
    var buffer: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const w = &output.interface;
    for (rows) |row| {
        const schema = cases.get(row.name) orelse return error.UnknownCase;
        var result = try z.safeParse(init.gpa, &schema, row.source, .{});
        defer result.deinit();
        switch (result.outcome) {
            .success => |data| try std.json.Stringify.value(.{ .ok = true, .data = data }, .{}, w),
            .failure => |issue| {
                var path = std.json.Array.init(a);
                for (issue.path) |seg| try path.append(switch (seg) {
                    .index => |i| .{ .integer = @intCast(i) },
                    .key => |k| .{ .string = k },
                });
                try std.json.Stringify.value(.{ .ok = false, .code = @tagName(issue.code), .path = Json{ .array = path } }, .{}, w);
            },
        }
        try w.writeByte('\n');
    }
    try w.flush();
}
