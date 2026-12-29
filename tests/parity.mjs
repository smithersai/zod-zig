// Run from the repository root with Zod 4.6.7 installed in tests/.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { z } from "zod";

const text = z.string().min(1).max(4);
const integer = z.number().int().min(-3).max(100);
const fields = {
  name: text,
  count: integer.default(5),
  active: z.boolean().optional(),
  note: z.string().nullable().optional(),
  tags: z.array(z.string()).optional(),
};
const strip = z.object(fields);
const event = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("start"), name: text }),
  z.strictObject({ count: integer.default(5), kind: z.literal("stop") }),
]);
const schemas = {
  event,
  events: z.object({ rows: z.array(event) }),
  text,
  integer,
  safe: z.number().int(),
  positive: z.number().positive(),
  mode: z.enum(["fast", "safe"]),
  list: z.array(z.number().int().min(0)).min(1).max(4),
  bag: z.record(z.string(), z.boolean()),
  choice: z.union([z.string(), z.number()]),
  tuple: z.tuple([z.string(), z.boolean()]),
  strip,
  strict: z.strictObject(fields),
  loose: z.looseObject(fields),
  nested: z.object({ rows: z.array(strip) }),
};

const inputs = [];
function add(name, value) {
  inputs.push({ name, source: JSON.stringify(value) });
}

// Every schema sees each JSON type, including empty containers.
for (const name of Object.keys(schemas)) {
  for (const value of [null, false, true, 0, 1.5, "", "0", [], [null], {}, { x: 1 }]) {
    add(name, value);
  }
}

// Zod 4.6.7 counts code points. Include strings whose UTF-16 length,
// grapheme count and byte length disagree at the four-code-point limit.
for (const unit of ["a", "é", "中", "😀", "a\u030a", "🇺🇸", "👩‍💻", "\n", '"', "\\"]) {
  for (let size = 1; size <= 5; size++) add("text", unit.repeat(size));
}
for (const value of ["abc😀", "abc😀d", "x👩‍💻", "a\u0000bc", "  ", "a\tb\r"]) {
  add("text", value);
}
for (const value of ["fast", "safe", "FAST", "Safe", "fast ", " safe", "f\u0430st", "fast\u0000"]) {
  add("mode", value);
}
for (const value of [
  -Number.MAX_VALUE, -1e20, Number.MIN_SAFE_INTEGER - 1, Number.MIN_SAFE_INTEGER,
  -4, -3.5, -3, -2.9999999999999996, -1, -Number.MIN_VALUE, Number.MIN_VALUE,
  Number.EPSILON, 0.1, 1, 1 + Number.EPSILON, 2, 99, 99.99999999999999, 100,
  100.00000000000001, 101, 2 ** 31, 2 ** 32, Number.MAX_SAFE_INTEGER,
  Number.MAX_SAFE_INTEGER + 1, 1e20, Number.MAX_VALUE,
]) {
  for (const name of ["integer", "safe", "positive", "choice"]) add(name, value);
}

// Exercise index paths and issue ordering when both length and items fail.
for (let length = 1; length <= 6; length++) {
  const list = Array.from({ length }, (_, i) => i + 1);
  add("list", list);
  for (let i = 0; i < length; i++) {
    for (const value of [0, -1, 0.5, Number.MAX_SAFE_INTEGER, 2 ** 53, "1", false, {}, []]) {
      const items = list.slice();
      items[i] = value;
      add("list", items);
    }
  }
}
for (const first of ["", "ok", "😀", null, 1, false, {}, []]) {
  if (first !== null) add("tuple", [first]);
  for (const second of [true, false, null, 0, "false", [], {}]) {
    add("tuple", [first, second]);
    add("tuple", [first, second, 0]);
  }
}
for (const key of ["ready", "x.y", "space key", "名", "😀"]) {
  for (const value of [true, false, null, 1, "true", [], {}]) {
    add("bag", { before: true, [key]: value, after: false });
  }
}
add("bag", { z: 0, a: null });

// JSON.stringify omits undefined fields, keeping absence distinct from null.
// Cross default insertion, false/empty values and nested unknown-key data.
const extra = { extra: { id: 9, flags: [false, null] }, other: "preserve me" };
const rows = [];
for (const count of [undefined, -3, 0, 100]) {
  for (const active of [undefined, false, true]) {
    for (const note of [undefined, null, "", "é"]) {
      for (const tags of [undefined, [], ["", "🌊"]]) {
        rows.push({ name: "abc😀", count, active, note, tags });
      }
    }
  }
}

const invalid = [
  { count: 0 }, { name: null }, { name: "" }, { name: "😀😀😀😀😀" },
  ...[null, "5", false, -4, 1.5, 101, 2 ** 53].map(count => ({ name: "n", count })),
  ...[null, 0, "true"].map(active => ({ name: "n", active })),
  ...[false, 0, []].map(note => ({ name: "n", note })),
  ...[null, {}, [1], ["a", false], ["a", "", null]].map(tags => ({ name: "n", tags })),
  // Input key order deliberately differs from the schema's field order.
  { tags: [0], note: 0, active: null, count: null, name: "" },
  { tags: [0], note: 0, active: null, count: -4, name: "n" },
];
for (const name of ["strip", "strict", "loose"]) {
  for (const row of [...rows, ...invalid]) {
    add(name, row);
    add(name, { ...extra, ...row });
  }
}

const valid = { name: "ok", ...extra };
for (const rows of [null, "bad", {}, [], [valid], [valid, { name: "x", note: null }]]) {
  add("nested", { rows, ...extra });
}
for (const bad of [null, [], 0, ...invalid]) {
  for (let index = 0; index <= 3; index++) {
    add("nested", { rows: [...Array(index).fill(valid), bad, { name: "" }] });
  }
}

const good = { name: "ok", kind: "start" };
for (const kind of [undefined, null, true, 0, "", "Start", "start", "stop", "other"]) {
  for (const value of [undefined, null, "x", "hello", 0, 100, 101, {}, []]) {
    for (const item of [{ kind, name: value }, { count: value, kind }, { kind, name: value, count: value }]) {
      add("event", item);
      add("events", { rows: [good, item] });
    }
  }
}

function reference({ name, source }) {
  const result = z.safeParse(schemas[name], JSON.parse(source));
  if (result.success) return { ok: true, data: result.data };
  const { code, path } = result.error.issues[0];
  return { ok: false, code, path };
}

const expected = inputs.map(reference);
mkdirSync(".zig-cache", { recursive: true });
writeFileSync(".zig-cache/inputs.json", JSON.stringify(inputs));
const output = execFileSync("zig", [
  "run", "--dep", "zod", "-Mroot=tests/parity.zig", "-Mzod=src/root.zig",
], { encoding: "utf8", maxBuffer: 8 * 1024 * 1024 });
const lines = output.replace(/\n$/, "").split("\n");
assert.equal(lines.length, inputs.length, "expected one response per input");
for (const [i, { name, source }] of inputs.entries()) {
  assert.deepStrictEqual(JSON.parse(lines[i]), expected[i], `case ${i} (${name}) ${source}`);
}
console.log(`Zod parity passed for ${inputs.length} inputs across ${Object.keys(schemas).length} schemas`);
