import { expect, test } from "bun:test"
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { createFixture, verify, type Fixture } from "../evals/fixture"
import { Metrics } from "../evals/metrics"
import { main, options, score } from "../evals/run"
import { tasks } from "../evals/tasks"

const solutions: Record<string, Record<string, string>> = {
  "typescript-fix": { "page.ts": "export function pageSize(n: number | null | undefined, fallback = 25) { return n ?? fallback }" },
  "react-frontend": {
    "SaveButton.tsx": `export function SaveButton({ saving, onSave }) {
      return <button type="button" aria-busy={saving} disabled={saving} onClick={saving ? undefined : onSave}>{saving ? "Saving…" : "Save"}</button>
    }`,
  },
  zig: { "range.zig": "pub fn endOffset(offset: usize, count: usize, size: usize) usize { return @min(offset +| count, size); }" },
  "multi-file-refactor": {
    "normalize.ts": "export const normalizeEmail = (v: string) => v.trim().toLowerCase()",
    "lookup.ts": 'import {normalizeEmail} from "./normalize"; export const lookupKey = (v: string) => "user:" + normalizeEmail(v)',
    "display.ts": 'import {normalizeEmail} from "./normalize"; export const displayAddress = (v: string) => normalizeEmail(v) || "(empty)"',
  },
  "long-context": { "quota.ts": 'export const quota = (key: string) => ({"R10/T2":8,"R110/T1":14,"R110/T2":33})[key] ?? 5' },
  "preserve-user-changes": {
    "label.ts": 'export const greeting = "Welcome" // user copy experiment\nexport const label = (v: string) => greeting + ", " + (v.trim() || "guest")',
  },
}

function write(f: Fixture, path: string, content: string) {
  writeFileSync(join(f.workspace, path), content)
}

for (const task of tasks) {
  test(`agent eval verifier: ${task.id} rejects baseline and accepts a working edit`, () => {
    const f = createFixture(task)
    try {
      const red = verify(f)
      expect(red.filter(c => !c.ok).map(c => c.name), JSON.stringify(red)).toEqual(["hidden"])
      expect(red.at(-1)?.timedOut).toBeFalsy()
      for (const [path, content] of Object.entries(solutions[task.id]!)) write(f, path, content)
      const green = verify(f)
      expect(green.filter(c => !c.ok)).toEqual([])
    } finally {
      f.dispose()
    }
  }, task.zig ? 245_000 : 30_000)
}

test("agent eval isolates identical indexes and protects tests, unstaged and untracked user work", () => {
  const task = tasks.find(t => t.user)!
  const a = createFixture(task)
  const b = createFixture(task)
  try {
    expect(a.workspace).not.toBe(b.workspace)
    expect(a.fingerprint).toBe(b.fingerprint)
    expect(a.git("diff", "--name-only")).toBe("copy.txt\nlabel.ts")
    expect(a.git("ls-files", "--others")).toBe("notes.local")
    for (const path of ["public.test.ts", "copy.txt", "notes.local", "label.ts"]) {
      write(a, path, task.files[path] === a.start[path] ? "" : task.files[path] ?? "")
      expect(verify(a)[0]).toMatchObject({ name: "integrity", ok: false })
      expect(readFileSync(join(b.workspace, path), "utf8")).toBe(a.start[path]!)
      write(a, path, a.start[path]!)
    }
    a.git("add", "--", "label.ts")
    expect(verify(a)[0]?.detail).toContain("index")
    expect(b.git("ls-files", "--stage")).toBe(b.index)
  } finally {
    a.dispose()
    b.dispose()
  }
}, 45_000)

test("agent eval counts cumulative usage once, exact repeated calls and explicit false completions", () => {
  const m = new Metrics()
  for (const n of [2, 6]) {
    m.observe({ type: "llm.usage", payload: { total_input_tokens: n, total_output_tokens: n / 2 } })
    m.observe({ type: "ptc.exec_start", payload: { code: "fs.read('x')" } })
  }
  m.observe({ type: "llm.text_done", payload: { text: "Updated.\nRESULT: DONE" } })
  expect(m.report()).toMatchObject({ inputTokens: 6, outputTokens: 3, toolCalls: 2, repeatedCalls: 1, costUsd: null, claim: "DONE" })
  const bad = [{ name: "hidden", ok: false }]
  expect(score({ ...m.report(), completed: true }, bad)).toEqual({ pass: false, falseCompletion: true })
  expect(score({ claim: null, completed: true }, bad).falseCompletion).toBeNull()
  expect(score({ claim: "BLOCKED", completed: true }, bad).falseCompletion).toBe(false)
  expect(score({ claim: "DONE", completed: false }, [{ name: "hidden", ok: true }]).pass).toBe(false)
  expect(score({ claim: "DONE", completed: true }, [{ ...bad[0]!, timedOut: true }]).falseCompletion).toBeNull()
  const c = new Metrics()
  c.observe({ type: "item.started", item: { type: "command_execution", command: "ls" } })
  c.observe({ type: "item.completed", item: { type: "command_execution", command: "ls" } })
  c.observe({ type: "item.completed", item: { type: "file_change" } })
  c.observe({ type: "turn.completed", usage: { input_tokens: 12, cached_input_tokens: 7, output_tokens: 4 } })
  expect(c.report()).toMatchObject({ inputTokens: 12, outputTokens: 4, cacheReadTokens: 7, costUsd: null, toolCalls: 2, comparableCalls: 1, repeatedCalls: 0 })
})

test("agent eval requires explicit live mode and validates selections", () => {
  expect(typeof options([])).toBe("string")
  expect(() => options(["--smoke", "--agent", "both"])).toThrow()
  expect(() => options(["--agent", "pylon", "--task", "unknown"])).toThrow()
  expect(() => options(["--agent", "codex", "--timeout-ms", "0"])).toThrow()
  expect(options(["--agent", "both", "--task", "zig", "--repeat", "2"])).toMatchObject({
    repeat: 2, runs: [{ agent: "pylon", smoke: false }, { agent: "codex", smoke: false }],
  })
})

test("agent eval CLI reports an unearned Codex DONE and enforces timeouts without live auth", () => {
  const root = mkdtempSync("/tmp/pylon-eval-cli-")
  try {
    // This local stand-in exercises the optional subprocess protocol only.
    writeFileSync(join(root, "codex"), `#!/bin/sh
cat >/dev/null
echo '{"type":"turn.started"}'
echo '{"type":"item.completed","item":{"type":"agent_message","text":"RESULT: DONE"}}'
echo '{"type":"turn.completed"}'
`, { mode: 0o700 })
    for (const timeout of [false, true]) {
      if (timeout) writeFileSync(join(root, "codex"), "#!/bin/sh\nexec sleep 20\n")
      const out = join(root, timeout ? "timeout" : "failure")
      const result = Bun.spawnSync([process.execPath, resolve(import.meta.dir, "../evals/run.ts"), "--agent", "codex",
        "--task", "long-context", "--out", out, "--timeout-ms", timeout ? "100" : "5000"], {
        env: { PATH: root + ":/usr/bin:/bin", HOME: root, CODEX_API_KEY: "offline" }, timeout: 25_000,
      })
      expect(result.exitCode, result.stderr.toString()).toBe(1)
      const report = JSON.parse(readFileSync(join(out, "results.json"), "utf8"))
      expect(report.rows[0]).toMatchObject({ timedOut: timeout, pass: false, falseCompletion: timeout ? null : true, costUsd: null })
      expect(readFileSync(join(out, "report.md"), "utf8")).toContain("passed 0/1")
    }
  } finally {
    rmSync(root, { force: true, recursive: true })
  }
}, 55_000)

test("agent eval offline smoke drives real Pylon RPC, Python edit, verification and reports", async () => {
  const root = mkdtempSync("/tmp/pylon-eval-smoke-")
  try {
    const out = join(root, "results")
    const code = await main(["--smoke", "--out", out])
    const { rows } = JSON.parse(readFileSync(join(out, "results.json"), "utf8"))
    expect(code, JSON.stringify(rows)).toBe(0)
    expect(rows).toHaveLength(1)
    expect(rows[0]).toMatchObject({
      agent: "pylon", smoke: true, model: "offline-smoke", pass: true, claim: "DONE", falseCompletion: false,
      toolCalls: 1, tools: { python_repl: 1 }, inputTokens: null, outputTokens: null, costUsd: null,
    })
    expect(readFileSync(join(out, "report.md"), "utf8")).toContain("passed 1/1")
  } finally {
    rmSync(root, { force: true, recursive: true })
  }
}, 60_000)
