const std = @import("std");
const z = @import("zod");

const config = z.Schema{ .object = .{ .fields = &.{
    .{ .name = "name", .schema = &.{ .string = .{ .min = 1 } } },
    .{ .name = "enabled", .schema = &.boolean, .default = .{ .boolean = true } },
} } };

pub fn main(init: std.process.Init) !void {
    var result = try z.safeParse(init.gpa, &config, "{\"name\":\"demo\",\"debug\":true}", .{});
    defer result.deinit();
    switch (result.outcome) {
        .success => |value| {
            const text = try std.json.Stringify.valueAlloc(init.gpa, value, .{});
            defer init.gpa.free(text);
            std.debug.print("{s}\n", .{text});
        },
        .failure => |issue| {
            std.debug.print("Rejected with {s}\n", .{@tagName(issue.code)});
            return error.InvalidConfig;
        },
    }
}
