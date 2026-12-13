import { expect, test } from "bun:test"
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"

const worker = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")

type Cell = { type: string; ok: boolean; error: string; stdout: string; display_images?: string[] }

async function runWorker(cells: string[], env: Record<string, string> = {}): Promise<Cell[]> {
  const cwd = mkdtempSync(join(tmpdir(), "pylon-worker-browser-"))
  try {
    writeFileSync(join(cwd, "local.html"), `<!doctype html><title>Worker</title>
      <input><button onclick="document.querySelector('output').textContent = document.querySelector('input').value">Go</button>
      <output></output>`)
    const child = spawn(Bun.which("python3.12") ?? "python3", ["-B", "-u", worker], {
      cwd, env: { ...process.env, ...env, TMPDIR: cwd }, timeout: 30000,
    })
    const exited = new Promise<number | null>(resolve => child.on("close", resolve))
    let stderr = ""
    child.stderr.on("data", chunk => { stderr += chunk })
    const results: Cell[] = []
    for await (const line of createInterface({ input: child.stdout })) {
      const frame: Cell = JSON.parse(line)
      if (frame.type === "exec_result") results.push(frame)
      if (frame.type !== "ready" && frame.type !== "exec_result") continue
      // The worker treats EOF/shutdown as immediate cancellation of queued cells.
      const code = cells[results.length]
      if (code === undefined) child.stdin.end()
      else child.stdin.write(JSON.stringify({ type: "exec", id: String(results.length), code }) + "\n")
    }
    expect(await exited, stderr).toBe(0)
    expect(results).toHaveLength(cells.length)
    expect(readdirSync(cwd).filter(name => name.startsWith("pylon-browser-"))).toEqual([])
    return results
  } finally {
    rmSync(cwd, { recursive: true, force: true })
  }
}

test("browser is preloaded and missing Chrome leaves the worker usable", async () => {
  const [failed, next] = await runWorker([
    'browser.open("about:blank")',
    'browser.close()\nprint("still running")',
  ], { PYLON_BROWSER_PATH: "/missing/pylon/chrome" })
  expect(failed?.ok).toBe(false)
  expect(failed?.error).toContain("PYLON_BROWSER_PATH")
  expect(next?.stdout).toBe("still running\n")
})

test.if(process.env.PYLON_BROWSER_SMOKE === "1")("Chrome persists across cells and sends one screenshot to display", async () => {
  const results = await runWorker([
    'from pathlib import Path\nbrowser.open(Path("local.html").resolve().as_uri())\nbrowser.fill("input", "saved")',
    'browser.click("button")\nprint(browser.text("output"))\ndisplay.image(browser.screenshot())',
    'print(browser.text("output"))',
  ])
  for (const cell of results) expect(cell.ok, cell.error).toBe(true)
  expect(results[1]?.stdout).toBe("saved\n")
  expect(results[1]?.display_images).toHaveLength(1)
  expect(results[1]?.display_images?.[0]).toStartWith("data:image/png;base64,iVBORw0KGgo")
  expect(results[2]?.stdout).toBe("saved\n")
  expect(results[2]?.display_images).toBeUndefined()
}, 35000)
