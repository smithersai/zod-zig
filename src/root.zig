//! JSON input schemas for native Zig callers. Return the parsed value or
//! one structured issue. No global allocator or retained schema registry.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Json = std.json.Value;

pub const Length = struct {
    min: usize = 0,
    max: usize = std.math.maxInt(usize),
    /// Zod 4.6.7 counts code points. Adapters for JavaScript .length
    /// checks can opt into UTF-16 units per string. Arrays count items.
    string_unit: enum { code_point, utf16 } = .code_point,
};

pub const Numeric = struct {
    integer: bool = false,
    min: ?f64 = null,
    max: ?f64 = null,
    exclusive_min: bool = false,
    exclusive_max: bool = false,
};

pub const Field = struct {
    name: Text,
    schema: *const Schema,
    optional: bool = false,
    /// As in Zod 4, defaults supply an output without going through validation.
    default: ?Default = null,
};

pub const Object = struct {
    fields: []const Field,
    extra: enum { strip, strict, loose } = .strip,
};

pub const Default = union(enum) {
    string: Text,
    number: f64,
    boolean: bool,
    nil,
    empty_array,
    empty_object,

    fn toJson(l: Default, a: Allocator) !Json {
        return switch (l) {
            .string => |s| .{ .string = try a.dupe(u8, s) },
            .number => |n| .{ .float = n },
            .boolean => |b| .{ .bool = b },
            .nil => .null,
            .empty_array => .{ .array = std.json.Array.init(a) },
            .empty_object => .{ .object = .empty },
        };
    }
};

pub const Literal = union(enum) {
    string: Text,
    number: f64,
    boolean: bool,
    nil,

    fn matches(l: Literal, value: Json) bool {
        return switch (l) {
            .string => |s| value == .string and std.mem.eql(u8, s, value.string),
            .number => |n| if (numeric(value)) |v| n == v else false,
            .boolean => |b| value == .bool and value.bool == b,
            .nil => value == .null,
        };
    }
};

/// A set of object schemas with distinct, required string literal tags.
/// Only the selected object is decoded. Members borrow their declarations.
pub const Discriminated = struct {
    key: Text,
    members: []const *const Schema,

    /// Return the tag of a compatible member, independent of field order.
    pub fn tag(key: Text, member: *const Schema) ?Text {
        if (member.* != .object) return null;
        for (member.object.fields) |field| {
            if (!std.mem.eql(u8, key, field.name)) continue;
            if (field.optional or field.default != null or field.schema.* != .literal) return null;
            const value = field.schema.literal;
            return if (value == .string) value.string else null;
        }
        return null;
    }

    /// Missing, unknown and ambiguous tags do not select a member.
    pub fn select(self: Discriminated, input: Json) ?*const Schema {
        if (input != .object) return null;
        const value = input.object.get(self.key) orelse return null;
        if (value != .string) return null;
        var selected: ?*const Schema = null;
        for (self.members) |member| {
            const expected = tag(self.key, member) orelse return null;
            if (!std.mem.eql(u8, value.string, expected)) continue;
            if (selected != null) return null;
            selected = member;
        }
        return selected;
    }
};

pub const Schema = union(enum) {
    string: Length,
    number: Numeric,
    boolean,
    nil,
    unknown,
    literal: Literal,
    enumeration: []const Text,
    nullable: *const Schema,
    object: Object,
    array: struct { item: *const Schema, length: Length = .{} },
    tuple: []const Schema,
    record: *const Schema,
    /// First successful branch wins. Nested union diagnostics are summarized.
    alternatives: []const Schema,
    discriminated: Discriminated,
};

pub const Code = enum {
    invalid_type,
    invalid_value,
    too_small,
    too_big,
    unrecognized_keys,
    invalid_union,
};

pub const Segment = union(enum) {
    key: Text,
    index: usize,
};

pub const Issue = struct {
    code: Code,
    path: []const Segment,
};

pub const Outcome = union(enum) {
    success: Json,
    failure: Issue,
};

pub const Result = struct {
    arena: *std.heap.ArenaAllocator,
    outcome: Outcome,

    pub fn deinit(self: *Result) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const Options = struct {
    max_depth: usize = 128,
    /// Upper bound on schema visits, including failed union alternatives.
    max_visits: usize = 100_000,
};
pub const Error = error{ OutOfMemory, InvalidJson, DepthLimit, VisitLimit };
const WalkError = Error || error{Invalid};

/// Parse one JSON document. Syntax and resource errors are distinct from schema
/// rejections. The result owns its keys, strings, containers and issue path.
pub fn safeParse(allocator: Allocator, schema: *const Schema, source: Text, options: Options) Error!Result {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const input = std.json.parseFromSliceLeaky(Json, a, source, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    var ctx = Context{ .a = a, .limits = options };
    const output = ctx.walk(schema, input, 0) catch |err| switch (err) {
        error.Invalid => {
            const issue = try ctx.issue();
            return .{ .arena = arena, .outcome = .{ .failure = issue } };
        },
        else => |other| return other,
    };
    return .{ .arena = arena, .outcome = .{ .success = output } };
}

fn utf16Length(text: Text) error{InvalidJson}!usize {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidJson;
    var it = view.iterator();
    var units: usize = 0;
    while (it.nextCodepoint()) |cp| {
        units += if (cp > 0xffff) @as(usize, 2) else 1;
    }
    return units;
}

fn numeric(v: Json) ?f64 {
    const x: f64 = switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(x)) x else null;
}

// JavaScript visits canonical array-index keys before other string keys.
// Non-index keys retain their insertion order, including "01" and "4294967295".
fn keyRank(key: Text) u32 {
    const last = std.math.maxInt(u32);
    if (key.len == 0 or key.len > 10 or (key.len > 1 and key[0] == '0')) return last;
    for (key) |c| if (!std.ascii.isDigit(c)) return last;
    return std.fmt.parseInt(u32, key, 10) catch last;
}

fn earlierKey(_: void, lhs: Text, rhs: Text) bool {
    return keyRank(lhs) < keyRank(rhs);
}

fn recordKeys(a: Allocator, keys: []const Text) Allocator.Error![]const Text {
    var previous: u32 = 0;
    for (keys) |key| {
        const rank = keyRank(key);
        if (rank < previous) {
            const ordered = try a.dupe(Text, keys);
            std.mem.sort(Text, ordered, {}, earlierKey);
            return ordered;
        }
        previous = rank;
    }
    return keys;
}

const Context = struct {
    a: Allocator,
    limits: Options,
    visits: usize = 0,
    path: [128]Segment = undefined,
    len: usize = 0,
    failure: Code = undefined,

    fn issue(ctx: *Context) !Issue {
        const path = try ctx.a.dupe(Segment, ctx.path[0..ctx.len]);
        for (path) |*segment| if (segment.* == .key) {
            segment.key = try ctx.a.dupe(u8, segment.key);
        };
        return .{ .code = ctx.failure, .path = path };
    }

    fn fail(ctx: *Context, code: Code) error{Invalid} {
        ctx.failure = code;
        return error.Invalid;
    }

    fn length(ctx: *Context, n: usize, bounds: Length) WalkError!void {
        if (n < bounds.min) return ctx.fail(.too_small);
        if (n > bounds.max) return ctx.fail(.too_big);
    }

    fn descend(ctx: *Context, segment: Segment) WalkError!void {
        if (ctx.len == ctx.path.len or ctx.len >= ctx.limits.max_depth) return error.DepthLimit;
        ctx.path[ctx.len] = segment;
        ctx.len += 1;
    }

    fn child(ctx: *Context, segment: Segment, s: *const Schema, input: Json, depth: usize) WalkError!Json {
        try ctx.descend(segment);
        const v = try ctx.walk(s, input, depth + 1);
        ctx.len -= 1;
        return v;
    }

    fn object(ctx: *Context, spec: Object, input: Json, depth: usize) WalkError!Json {
        if (input != .object) return ctx.fail(.invalid_type);
        var out: Json = .{ .object = .empty };
        for (spec.fields) |field| {
            const value = if (input.object.get(field.name)) |v|
                try ctx.child(.{ .key = field.name }, field.schema, v, depth)
            else if (field.default) |d| try d.toJson(ctx.a) else if (field.optional) continue else {
                try ctx.descend(.{ .key = field.name });
                return ctx.fail((try ctx.missing(field.schema, depth + 1)) orelse .invalid_type);
            };
            try out.object.put(ctx.a, try ctx.a.dupe(u8, field.name), value);
        }
        if (spec.extra != .strip) {
            var it = input.object.iterator();
            while (it.next()) |e| {
                if (out.object.contains(e.key_ptr.*)) continue;
                if (spec.extra == .strict) return ctx.fail(.unrecognized_keys);
                try out.object.put(ctx.a, e.key_ptr.*, e.value_ptr.*);
            }
        }
        return out;
    }

    // Missing keys have no JSON representation. A branch accepting an
    // absent value still fails the enclosing required field check.
    fn missing(ctx: *Context, s: *const Schema, depth: usize) WalkError!?Code {
        try ctx.visit(depth);
        switch (s.*) {
            .unknown => return null,
            .literal, .enumeration => return .invalid_value,
            .alternatives => |branches| {
                if (branches.len == 1) return ctx.missing(&branches[0], depth + 1);
                for (branches) |*branch| if (try ctx.missing(branch, depth + 1) == null) return null;
                return .invalid_union;
            },
            .nullable => |inner| return ctx.missing(inner, depth + 1),
            else => return .invalid_type,
        }
    }

    fn visit(ctx: *Context, depth: usize) WalkError!void {
        if (depth > ctx.limits.max_depth or depth > ctx.path.len) return error.DepthLimit;
        if (ctx.visits >= ctx.limits.max_visits) return error.VisitLimit;
        ctx.visits += 1;
    }

    fn walk(ctx: *Context, s: *const Schema, v: Json, depth: usize) WalkError!Json {
        try ctx.visit(depth);
        switch (s.*) {
            .unknown => {},
            .boolean => if (v != .bool) return ctx.fail(.invalid_type),
            .nil => if (v != .null) return ctx.fail(.invalid_type),
            .literal => |l| if (!l.matches(v)) return ctx.fail(.invalid_value),
            .enumeration => |choices| {
                if (v != .string) return ctx.fail(.invalid_value);
                for (choices) |choice| {
                    if (std.mem.eql(u8, v.string, choice)) return v;
                }
                return ctx.fail(.invalid_value);
            },
            .nullable => |inner| if (v != .null) return ctx.walk(inner, v, depth + 1),
            .string => |bounds| {
                if (v != .string) return ctx.fail(.invalid_type);
                const n = switch (bounds.string_unit) {
                    .code_point => std.unicode.utf8CountCodepoints(v.string) catch return error.InvalidJson,
                    .utf16 => try utf16Length(v.string),
                };
                try ctx.length(n, bounds);
            },
            .number => |spec| {
                const x = numeric(v) orelse return ctx.fail(.invalid_type);
                if (spec.integer) {
                    if (@trunc(x) != x) return ctx.fail(.invalid_type);
                    if (x < -9007199254740991.0) return ctx.fail(.too_small);
                    if (x > 9007199254740991.0) return ctx.fail(.too_big);
                }
                if (spec.min) |lo| if (x < lo or (spec.exclusive_min and x == lo)) return ctx.fail(.too_small);
                if (spec.max) |hi| if (x > hi or (spec.exclusive_max and x == hi)) return ctx.fail(.too_big);
                if (v == .number_string or (v == .integer and @abs(v.integer) > 9007199254740991)) return .{ .float = x };
            },
            .object => |spec| return ctx.object(spec, v, depth),
            .record => |item| {
                if (v != .object) return ctx.fail(.invalid_type);
                var out: Json = .{ .object = .empty };
                for (try recordKeys(ctx.a, v.object.keys())) |key| {
                    const mapped = try ctx.child(.{ .key = key }, item, v.object.get(key).?, depth);
                    try out.object.put(ctx.a, key, mapped);
                }
                return out;
            },
            .array, .tuple => {
                if (v != .array) return ctx.fail(.invalid_type);
                // Tuple arity and oversized arrays report length first. An
                // undersized array can still fail validation of a present item.
                if (s.* == .tuple) {
                    try ctx.length(v.array.items.len, .{ .min = s.tuple.len, .max = s.tuple.len });
                } else if (v.array.items.len > s.array.length.max) return ctx.fail(.too_big);
                var out = std.json.Array.init(ctx.a);
                for (v.array.items, 0..) |item, i| {
                    const sub = if (s.* == .array) s.array.item else &s.tuple[i];
                    try out.append(try ctx.child(.{ .index = i }, sub, item, depth));
                }
                if (s.* == .array and out.items.len < s.array.length.min) return ctx.fail(.too_small);
                return .{ .array = out };
            },
            .discriminated => |group| {
                if (v != .object) return ctx.fail(.invalid_type);
                const member = group.select(v) orelse {
                    try ctx.descend(.{ .key = group.key });
                    return ctx.fail(.invalid_union);
                };
                return ctx.walk(member, v, depth + 1);
            },
            .alternatives => |possibilities| {
                if (possibilities.len == 1) return ctx.walk(&possibilities[0], v, depth + 1);
                const old = ctx.len;
                for (possibilities) |*branch| {
                    return ctx.walk(branch, v, depth + 1) catch |err| switch (err) {
                        error.Invalid => {
                            ctx.len = old;
                            continue;
                        },
                        else => return err,
                    };
                }
                return ctx.fail(.invalid_union);
            },
        }
        return v;
    }
};

test {
    _ = @import("tests.zig");
}
