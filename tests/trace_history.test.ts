import { expect, test } from "bun:test"
import { fileURLToPath } from "node:url"

// The frozen JSON oracle lives beside the native implementation. This test runs
// that public buildTrace seam, including exact fixture parity, without loading
// any production TypeScript (the installed CLI is entirely native).
test("native trace history: fixture parity, branches, context and problem classification", async () => {
  const root = fileURLToPath(new URL("../zig/", import.meta.url))
  const child = Bun.spawn(["zig", "build", "test-cli", "-Dcli-only=true"], {
    cwd: root,
    stdout: "pipe",
    stderr: "pipe",
  })
  const [exitCode, stdout, stderr] = await Promise.all([
    child.exited,
    new Response(child.stdout).text(),
    new Response(child.stderr).text(),
  ])
  expect({ exitCode, diagnostics: exitCode === 0 ? "" : stdout + stderr }).toEqual({ exitCode: 0, diagnostics: "" })
}, 120_000)
