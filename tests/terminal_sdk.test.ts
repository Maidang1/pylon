import { expect, test } from "bun:test"
import { existsSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("sh.start keeps a controlling PTY across cells and respects the shell gate and plan sandbox", async () => {
  await withSessionDaemon(async ({ ws, request, snapshot, replay }) => {
    const session_id = "interactive-terminal"
    const session = await snapshot("session.create", { session_id })
    const sandboxed = session.payload.sandbox !== "unavailable"
    if (!sandboxed) await request("mode.set", { mode: "full_access" }, "mode.changed")
    const cell = async (code: string) => {
      const end = await request("prompt.submit", { text: "!" + code }, "ptc.exec_end")
      while ((await snapshot("session.inspect")).payload.busy) await Bun.sleep(10)
      return end.payload
    }

    const first = await cell(`p = await sh.start("test -t 0 && test -t 1 || exit 1; printf 'name? '; read name; echo got-$name")
assert await p.read(timeout=3) == "name? "`)
    expect(first.ok, String(first.error)).toBe(true)
    expect(replay.some(e => e.type === "host.call" && e.payload.tool === "sh.start")).toBe(true)
    const second = await cell(String.raw`await p.write("Pylon\n")
assert await p.wait(timeout=3) == 0
assert "got-Pylon" in await p.read()
pipe = await sh.start("test ! -t 0 && echo pipes >&2", tty=False)
assert await pipe.wait(timeout=3) == 0
assert await pipe.read() == "pipes\n"`)
    expect(second.ok, String(second.error)).toBe(true)

    const outside = await cell('await sh.start("echo outside", cwd="..", tty=False)')
    expect(outside.ok).toBe(false)
    expect(outside.error).toContain("inside the workspace")

    await request("mode.set", { mode: "plan" }, "mode.changed")
    const plan = await cell(`p = await sh.start("touch terminal-plan-write", tty=False)
assert await p.wait(timeout=3) != 0`)
    if (sandboxed) expect(plan.ok, String(plan.error)).toBe(true)
    else {
      expect(plan.ok).toBe(false)
      expect(plan.error).toContain("plan")
    }
    expect(existsSync(join(ws, "terminal-plan-write"))).toBe(false)
  })
}, 30_000)
