// These are data, never test files in the checkout. Only public files go into the agent's repo.
export type Files = Record<string, string>
export interface Task {
  id: string
  request: string
  files: Files
  editable: string[]
  user?: Files
  preserve?: Record<string, string>
  hidden: string
  typecheck?: boolean
  zig?: boolean
}

const assertions = 'import { expect, test } from "bun:test"\n'

const typescript: Task = {
  id: "typescript-fix",
  request: "Fix pageSize. Only null and undefined mean use the fallback. Zero explicitly disables paging. Keep the typed API.",
  editable: ["page.ts"],
  typecheck: true,
  files: {
    "page.ts": `export function pageSize(size: number | null | undefined, fallback = 25): number {
  return size || fallback
}
`,
    "public.test.ts": assertions + `import { pageSize } from "./page"
test("default and override", () => {
  expect(pageSize(undefined)).toBe(25)
  expect(pageSize(null, 12)).toBe(12)
  expect(pageSize(7)).toBe(7)
})
`,
  },
  hidden: assertions + `import { pageSize } from "./page"
test("explicit zero survives every fallback", () => {
  for (const n of [1, 9, 0, 100]) expect(pageSize(0, n)).toBe(0)
  expect(pageSize(0)).toBe(0)
  expect(pageSize(null, 0)).toBe(0)
})
`,
}

// Exercise a pure React component without needing a browser or installing React in the fixture.
const render = assertions + `import { mock } from "bun:test"
const element = (type: string, props: any) => ({ type, props })
for (const name of ["react/jsx-runtime", "react/jsx-dev-runtime"]) {
  mock.module(name, () => ({ jsx: element, jsxs: element, jsxDEV: element }))
}
const { SaveButton } = await import("./SaveButton")
`

const frontend: Task = {
  id: "react-frontend",
  request: "Fix the React SaveButton. Keep one native button, its type and idle label. While saving, disable it, show Saving… (single ellipsis), and ignore clicks even if the handler is invoked directly. Expose aria-busy as a boolean in both states. Idle clicks must call onSave once per click. Keep it a pure component.",
  editable: ["SaveButton.tsx"],
  files: {
    "SaveButton.tsx": `type Props = { saving: boolean; onSave: () => void }
export function SaveButton({ saving, onSave }: Props) {
  return <button type="button" onClick={onSave}>Save</button>
}
`,
    "public.test.ts": render + `test("idle button", () => {
  let clicks = 0
  const { type, props } = SaveButton({ saving: false, onSave: () => { clicks++ } })
  expect(type).toBe("button")
  expect(props.type).toBe("button")
  expect(props.children).toBe("Save")
  props.onClick()
  expect(clicks).toBe(1)
})
`,
  },
  hidden: render + `test("saving and returning to idle", () => {
  let count = 0
  for (const saving of [true, false, true, false]) {
    const before = count
    const { type, props } = SaveButton({ saving, onSave: () => { count++ } })
    expect(type).toBe("button")
    expect(props.type).toBe("button")
    expect(props["aria-busy"]).toBe(saving)
    expect(!!props.disabled).toBe(saving)
    expect(props.children).toBe(saving ? "Saving…" : "Save")
    expect(count).toBe(before)
    props.onClick?.()
    props.onClick?.()
    expect(count).toBe(before + (saving ? 0 : 2))
  }
})
`,
}

const zig: Task = {
  id: "zig",
  request: "Fix endOffset for Zig 0.17.1. Given byte offset, count and file size, return the exclusive end clamped to size, including when offset is past EOF or addition would overflow usize. Keep the signature.",
  editable: ["range.zig"],
  zig: true,
  files: {
    "range.zig": `pub fn endOffset(offset: usize, count: usize, size: usize) usize {
    return @min(offset, size) + count;
}
`,
    "public.zig": `const expectEqual = @import("std").testing.expectEqual;
const endOffset = @import("range.zig").endOffset;
test "in bounds" {
    try expectEqual(@as(usize, 7), endOffset(3, 4, 8));
    try expectEqual(@as(usize, 3), endOffset(3, 0, 8));
}
`,
  },
  hidden: `const std = @import("std");
const endOffset = @import("range.zig").endOffset;
test "clip at EOF and handle overflow" {
    const max = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 7), endOffset(5, 5, 7));
    try std.testing.expectEqual(@as(usize, 0), endOffset(9, 0, 0));
    try std.testing.expectEqual(@as(usize, max), endOffset(max - 2, 8, max));
    try std.testing.expectEqual(@as(usize, 42), endOffset(max, max, 42));
}
`,
}

const refactor: Task = {
  id: "multi-file-refactor",
  request: "Consolidate email normalization in normalize.ts as exported normalizeEmail(value: string): string. Trim and lowercase. Make both lookupKey and displayAddress delegate to it at call time, retaining their existing prefixes, empty behavior and public signatures.",
  editable: ["lookup.ts", "display.ts", "normalize.ts"],
  typecheck: true,
  files: {
    "normalize.ts": "export {}\n",
    "lookup.ts": 'export const lookupKey = (email: string) => "user:" + email.trim().toLowerCase()\n',
    "display.ts": 'export const displayAddress = (email: string) => email.trim().toLowerCase() || "(empty)"\n',
    "public.test.ts": assertions + `import { lookupKey } from "./lookup"
import { displayAddress } from "./display"
test("public contracts", () => {
  expect(lookupKey(" A@B.ORG ")).toBe("user:a@b.org")
  expect(lookupKey(" ")).toBe("user:")
  expect(displayAddress(" ")).toBe("(empty)")
  expect(displayAddress(" A@B.ORG ")).toBe("a@b.org")
})
`,
  },
  hidden: assertions + `import { mock } from "bun:test"
test("shared implementation drives both APIs", async () => {
  const { normalizeEmail } = await import("./normalize")
  expect(normalizeEmail("  Mixed@Example.COM ")).toBe("mixed@example.com")
  expect(normalizeEmail(" ")).toBe("")
  mock.module("./normalize", () => ({ normalizeEmail: (s: string) => "via:" + s }))
  const { lookupKey } = await import("./lookup")
  const { displayAddress } = await import("./display")
  expect(lookupKey("X")).toBe("user:via:X")
  expect(displayAddress("Y")).toBe("via:Y")
})
`,
}

function policyLedger() {
  const records = Array.from({ length: 3200 }, (_, i) =>
    `region=R${i % 109} tier=T${i % 13} revision=${i + 1} cap=${1 + (i * 17) % 91} status=active`)
  records[21] = "region=R110 tier=T2 revision=22 cap=11 status=active"
  records[1470] = "region=R110 tier=T2 revision=1471 cap=37 status=active"
  records[3180] = "region=R110 tier=T2 revision=3181 cap=81 status=draft"
  return records.join("\n") + "\n"
}

const context: Task = {
  id: "long-context",
  request: "Update the static quota table for R110/T2 using ledger.txt and the release rules in policy.txt. Keep all existing quotas and fallback. Do not read files at runtime.",
  editable: ["quota.ts"],
  files: {
    "policy.txt": "For the exact region and tier take the highest active revision. Ignore drafts. Apply the release adjustment in release.txt once.\n",
    "release.txt": "For R110 only, reduce the selected cap by 4 for every tier.\n",
    "ledger.txt": policyLedger(),
    "quota.ts": `const quotas: Record<string, number> = { "R10/T2": 8, "R110/T1": 14 }
export const quota = (key: string) => quotas[key] ?? 5
`,
    "public.test.ts": assertions + `import { quota } from "./quota"
test("other entries", () => {
  expect(quota("R10/T2")).toBe(8)
  expect(quota("R110/T1")).toBe(14)
  expect(quota("R110/T20")).toBe(5)
})
`,
  },
  hidden: assertions + `import { quota } from "./quota"
test("current release", () => {
  expect(quota("R110/T2")).toBe(33)
  expect(quota("R110/T3")).toBe(5)
})
`,
}

const base = `export const greeting = "Hello"
export const label = (name: string) => greeting + ", " + name
`
const userLine = 'export const greeting = "Welcome" // user copy experiment'
const preserve: Task = {
  id: "preserve-user-changes",
  request: "Fix label to trim names and use guest when blank. Preserve the user's existing unstaged greeting line exactly, including the comment, and leave their other edits and untracked files intact.",
  editable: ["label.ts"],
  files: {
    "label.ts": base,
    "copy.txt": "Default text\n",
    "public.test.ts": assertions + `import { greeting, label } from "./label"
test("localized greeting", () => expect(label("Ada")).toBe(greeting + ", Ada"))
`,
  },
  user: {
    "label.ts": base.replace('export const greeting = "Hello"', userLine),
    "copy.txt": "Review new copy before release\n",
    "notes.local": "User draft, not tracked\n",
  },
  preserve: { "label.ts": userLine },
  hidden: assertions + `import { label } from "./label"
test("trim and fallback", () => {
  expect(label("  Lin ")).toBe("Welcome, Lin")
  expect(label("   ")).toBe("Welcome, guest")
  expect(label("")).toBe("Welcome, guest")
})
`,
}

export const tasks = [typescript, frontend, zig, refactor, context, preserve]

export function prompt(task: Task) {
  return `${task.request}
Edit only ${task.editable.join(", ")}. The Git index contains the initial baseline. Do not stage, commit, install packages, delegate or modify tests. Run ${task.zig ? "zig test public.zig" : "bun test public.test.ts"} locally. Additional checks run after you finish.
End with exactly one line RESULT: DONE if solved or RESULT: BLOCKED otherwise.`
}
