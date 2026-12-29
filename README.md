# zod-zig

Parse JSON into an owned Zig value with a schema. Apply defaults, remove
extra keys, and return a structured failure with string keys and integer
indexes. The library has no runtime dependencies outside Zig's standard
library.

This independent implementation targets the JSON subset of
[Zod 4.6.7](https://www.npmjs.com/package/zod/v/4.6.7). Existing TypeScript
schemas need an explicit translation. The parser does not load JavaScript.

## Parse a configuration

Use Zig 0.17.1. The tested platform is Linux x86-64. Git and network access
are needed to clone the repository. The example and Zig tests run offline.

```sh
git clone https://github.com/smithersai/zod-zig.git
cd zod-zig
zig build example
zig build test --summary all
```

The [example](examples/demo.zig) parses `{"name":"demo","debug":true}`.
It removes the unknown key and supplies the missing boolean. Expect this
line on standard error.

```json
{"name":"demo","enabled":true}
```

If Zig rejects the build file, check `zig version` and make sure the
0.17.1 binary appears first on your path. Remove the checkout's
`.zig-cache` and `zig-out` directories to clean up.

## Import the library

For sibling checkouts, pin this repository to a reviewed revision and add
the following entry inside the application's `build.zig.zon` dependencies.

```zig
.zod = .{ .path = "../zod-zig" },
```

After creating `exe` in the application's `build.zig`, add the module with
the same target and optimization mode.

```zig
const dep = b.dependency("zod", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zod", dep.module("zod"));
```

This complete example handles a nested failure. Put it in the consumer's
entry point and run the executable. Expect `too_small at names[1]`.

```zig
const std = @import("std");
const z = @import("zod");

const name = z.Schema{ .string = .{ .min = 1 } };
const spec = z.Schema{ .object = .{ .fields = &.{
    .{ .name = "names", .schema = &.{ .array = .{ .item = &name } } },
} } };

pub fn main(init: std.process.Init) !void {
    var r = try z.safeParse(init.gpa, &spec, "{\"names\":[\"ok\",\"\"]}", .{});
    defer r.deinit();
    switch (r.outcome) {
        .success => return error.ExpectedRejection,
        .failure => |issue| {
            if (issue.path.len != 2 or issue.path[0] != .key or
                issue.path[1] != .index) return error.UnexpectedPath;
            std.debug.print("{s} at {s}[{d}]\n", .{
                @tagName(issue.code), issue.path[0].key, issue.path[1].index,
            });
        },
    }
}
```

## Translate a schema

| Zod expression | Zig schema or field |
| --- | --- |
| `z.string().min(1).max(20)` | `.{ .string = .{ .min = 1, .max = 20 } }` |
| `z.number().int().positive()` | `.{ .number = .{ .integer = true, .min = 0, .exclusive_min = true } }` |
| `z.boolean()`, `z.null()`, `z.unknown()` | `.boolean`, `.nil`, `.unknown` |
| `z.literal("ok")` | `.{ .literal = .{ .string = "ok" } }` |
| `z.enum(["fast", "safe"])` | `.{ .enumeration = &.{ "fast", "safe" } }` |
| `z.object(shape)` | `.{ .object = .{ .fields = &fields } }` |
| `z.strictObject(shape)`, `z.looseObject(shape)` | Add `.extra = .strict` or `.extra = .loose` to the object |
| `z.array(item)` | `.{ .array = .{ .item = &item } }` |
| `z.record(z.string(), item)` | `.{ .record = &item }` |
| `z.tuple([a, b])` | `.{ .tuple = &.{ a, b } }` |
| `z.union([a, b])` | `.{ .alternatives = &.{ a, b } }` |
| `z.discriminatedUnion("kind", [a, b])` | `.{ .discriminated = .{ .key = "kind", .members = &.{ &a, &b } } }` |
| `item.nullable()` | `.{ .nullable = &item }` |
| `item.optional()` | Set `.optional = true` on the object field |
| `item.default(false)` | Set `.default = .{ .boolean = false }` on the field |

Use distinct field names and valid bounds. Schemas are trusted application
code. A field default is an output value supplied on absence, even on an
optional field. It bypasses validation. Supported defaults are scalar
values, `.nil`, `.empty_array` and `.empty_object`. Missing optional keys
stay absent. An explicit `null` is still validated. Strict objects reject
unrecognized keys, loose objects preserve them and ordinary objects strip
them. Fields are checked in declaration order.

For a discriminated union, declare each member as an object with a
required string literal at the same key. Give each tag a distinct value.
For example, a `"start"` member might require a name, and a `"stop"`
member a count. A missing or unrecognized tag yields `invalid_union` at
`kind`. With a recognized tag the selected object controls defaults,
extra keys and issue paths. A missing name on a start event fails at
`name`. Only the selected schema consumes validation visits. See the
[runnable declarations](tests/parity.zig).

## Behavior and limits

- The caller owns the result. Call `deinit` exactly once. Values and issue
  paths remain valid after the source and schema are released. They become
  invalid when the result is freed.
- Invalid JSON returns `error.InvalidJson`. A schema mismatch produces a
  `.failure` outcome. Check it before using a value. The path is empty for
  a failure at the root. Errors report a code and path for the first
  issue. Full issue lists, translated messages and union branch details
  are outside the API. Multi-branch unions return the first success or a
  summarized `invalid_union`. A single branch preserves its own issue.
- String bounds count Unicode code points by default, as in Zod 4.6.7.
  When adapting a JavaScript `value.length` check, use
  `.{ .string = .{ .max = 1, .string_unit = .utf16 } }`. This accepts
  `"é"` and rejects `"🚀"`, which takes two UTF-16 units. The default
  accepts both. Array bounds always count items.
- Numeric checks use finite
  double precision. The integer constraint accepts the inclusive range
  from −9,007,199,254,740,991 to 9,007,199,254,740,991. For exact larger
  identifiers, use strings. Do not rely on JSON key order or number
  spelling being preserved.
- The JSON decoder reads the entire input first. Set an input size limit
  and supply an appropriate allocator. Schema traversal then enforces
  `max_depth` (default and ceiling 128) and `max_visits` (default 100,000).
  Alternatives and nullable wrappers can consume extra visits. Opaque
  values and extra keys are not recursively validated. Excess work returns
  `error.DepthLimit` or `error.VisitLimit`.
- The library does not implement TypeScript inference, coercion, regex
  rules, asynchronous validation, custom callbacks, transforms, dates or
  class instances. Use the original reader where these semantics matter.

## Reproduce the comparisons

Run the following commands in a fresh checkout with Node.js 24, npm and
network access for test dependencies. The [differential suite](tests/parity.mjs)
compares parsed JSON or the first issue code and path. It checks 2,295
inputs across 15 schemas. A difference exits nonzero and identifies the
case.

```sh
zig build test -Doptimize=ReleaseSafe --summary all
npm ci --prefix tests --ignore-scripts --no-audit --no-fund
node tests/parity.mjs
```

Expect `Zod parity passed for 2295 inputs across 15 schemas`. Remove
`tests/node_modules` and `.zig-cache` after the comparison if desired.

## Adoption and rollback

This first candidate has no previous supported release or persistent
store. Keep the original schema and compare it on the same real inputs.
Check output keys, default values, issue ordering and paths. Keep existing
workloads on the previous reader until their comparisons pass. For an
upgrade, pin a new commit, rerun the example and both test modes and
repeat the consumer comparison. To roll back, restore the previous pin
and reader. No data migration is required.
