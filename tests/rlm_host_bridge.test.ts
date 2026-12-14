import { expect, test } from "bun:test"
import { writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("Prime skill host bridge keeps cell ownership, child handles and MIME output", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "host-bridge" })
    const run = async (source: string) => {
      const [, event] = await Promise.all([
        f.waitForIdle(20_000),
        f.request("prompt.submit", { text: "!" + source }, "ptc.exec_end"),
      ])
      expect(event.payload.error || event.payload.ok).toBeTrue()
      return event.payload
    }
    const skill = join(f.ws, "bridge_skill.py")
    writeFileSync(skill, `from rlm import host_request, emit, rlm
from rlm.board import board
async def check():
    assert board is rlm.board
    assert (await host_request("rlm.inbox.count"))["count"] == 0
    emit({"text/plain":"skill loaded"})
`)
    const imported = await run(`import importlib.util
spec = importlib.util.spec_from_file_location("bridge_skill", ${JSON.stringify(skill)})
skill = importlib.util.module_from_spec(spec)
spec.loader.exec_module(skill)
await skill.check()`)
    expect(imported.stdout).toBe("skill loaded\n")
    const result = await run(`
import rlm
h = await rlm.host_request("rlm.run", {"prompt":"check parser", "kwargs":{"name":"parser"}})
assert h["rlm_child_id"] == h["id"]
result = await rlm.host_request("rlm.collect", {"targets":[h], "timeout_ms":10000})
child = result["results"][0]
assert child["status"] == "done", child
assert child["answer_text"] == "answer: check parser", child
registry = rlm.host_request_sync("rlm.list_subagents")
assert registry["subagents"][0]["session_name"] == "parser"
assert rlm.host_request_sync("rlm.collect", {"targets":[]})["results"][0]["rlm_child_id"] == h["id"]
assert rlm.host_request_sync("rlm.inbox.count")["count"] == 0
rlm.emit({"image/gif":"R0lGODlh", "text/plain":"alternative representation"})
rlm.emit({"text/markdown":"**checked**", "text/plain":"plain"})
rlm.emit({"application/json":{"result":child["answer_text"]}})`)
    expect(result.image_count).toBe(1)
    expect(result.display_images).toBeUndefined()
    expect(result.stdout).toBe('**checked**\n{"result": "answer: check parser"}\n')
    const next = await run(`
assert (await rlm.host_request("rlm.inbox.read", {"class":"agent-message"}))["messages"] == []
rlm.emit({"text/plain":"next"})`)
    expect(next.image_count).toBeUndefined()
    expect(next.stdout).toBe("next\n")
  })
}, 35_000)
