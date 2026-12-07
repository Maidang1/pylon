import { expect, test } from "bun:test"
import { readFileSync, readdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { handleSessionEvent, runSessionCommand, SESSION_COMMANDS } from "../src/client/session-actions"

test("session slash commands keep full titles and paths and distinguish the two clipboard actions", () => {
  const sent: unknown[] = []
  const notices: string[] = []
  const client = { send: (type: string, payload?: unknown) => sent.push([type, payload]) }
  const notice = (message: string) => notices.push(message)
  for (const text of ['/import "my file.md"', "/fork alternative answer", "/copy", "/copy all", "/rename", "/copy missing"]) {
    expect(runSessionCommand(text, client, notice)).toBe(true)
  }
  expect(runSessionCommand("/btw question", client, notice)).toBe(false)
  expect(sent).toEqual([
    ["session.import", { path: "my file.md" }],
    ["session.fork", { title: "alternative answer" }],
    ["session.copy", { scope: "last" }],
    ["session.copy", { scope: "all" }],
  ])
  expect(notices).toEqual(["Usage: /rename <title>", "Usage: /copy [all]"])
  expect(SESSION_COMMANDS.filter(c => c.takesArgs).map(c => c.cmd).sort()).toEqual(["/clone", "/copy", "/export", "/fork", "/import", "/rename", "/tree"])
  let clipboard = ""
  handleSessionEvent({ type: "session.copied", seq: 0, session_id: "s", payload: { text: "hello", scope: "last" } }, notice, text => {
    clipboard = text
    return true
  })
  expect(clipboard).toBe("hello")
  expect(notices.at(-1)).toBe("Copied last assistant reply.")
})

test("daemon forks only the active conversation and opens independent local archives", async () => {
  await withSessionDaemon(async ({ undo, home, ws, snapshot, request, prompt, modelInputs, replay, restart }) => {
    await snapshot("session.create", { session_id: "original" })
    expect((await request("session.copy", {}, "error")).payload.message).toContain("NoAssistantReply")
    await request("session.rename", { title: "First title" }, "session.renamed")
    await prompt("kept\n## User\n> quoted")
    await prompt("discarded")
    await undo()
    const fork = await snapshot("session.fork", { title: "Independent copy" })
    const id = fork.session_id!
    expect(fork.payload).toMatchObject({ title: "Independent copy", parent_id: null, turn_count: 1, kernel_alive: false })
    expect(id).not.toBe("original")
    const original = readFileSync(join(home, "sessions/original.jsonl"), "utf8")
    const last = (await request("session.copy", {}, "session.copied")).payload.text
    expect(last).toBe("answer: kept\n## User\n> quoted")
    await prompt("only on fork")
    const context = modelInputs.at(-1)!.map(item => item.content)
    expect(context).toContain(last)
    expect(context).not.toContain("discarded")
    expect(readFileSync(join(home, "sessions/original.jsonl"), "utf8")).toBe(original)
    const transcript = (await request("session.copy", { scope: "all" }, "session.copied")).payload.text
    for (const path of ["transcript file.md", "archive.jsonl"]) {
      expect((await request("session.export", { path }, "session.exported")).payload.path).toBe(join(ws, path))
      expect((await request("session.export", { path }, "error")).payload.message).toContain("PathAlreadyExists")
    }
    expect(readFileSync(join(ws, "transcript file.md"), "utf8")).toBe(transcript)
    expect(transcript).toContain("> ## User")
    const prior = readdirSync(join(home, "sessions")).sort()
    writeFileSync(join(ws, "bad.jsonl"), '{"format":"pylon-session","version":1,"title":"invalid"}\n{"garbage":3}\n')
    await request("session.import", { path: "bad.jsonl" }, "error")
    expect(readdirSync(join(home, "sessions")).sort()).toEqual(prior)
    for (const path of ["transcript file.md", "archive.jsonl"]) {
      const imported = await snapshot("session.import", { path })
      expect(imported.session_id).not.toBe(id)
      expect((await request("session.copy", { scope: "all" }, "session.copied")).payload.text).toBe(transcript)
      expect((await request("session.copy", {}, "session.copied")).payload.text).toBe("answer: only on fork")
    }
    writeFileSync(join(ws, "notes.md"), "# Release notes\n")
    const notes = await snapshot("session.import", { path: "notes.md" })
    expect(notes.payload.turn_count).toBe(1)
    expect((await request("session.copy", { scope: "all" }, "session.copied")).payload.text).toContain("> # Release notes")

    const archive = readFileSync(join(ws, "archive.jsonl"), "utf8")
    const extraRows = [
      { compaction: "earlier summary" },
      { item: { type: "function_call", name: "python_repl", arguments: "{}", call_id: "call_1" } },
      { item: { type: "function_call_output", output: "a tool result", call_id: "call_1" } },
      { event: { name: "ptc.exec_end", payload: { id: "exec-1", ok: true, stdout: "a tool result", vars: [{ name: "stale" }] } } },
    ]
    writeFileSync(join(ws, "tools.jsonl"), archive + extraRows.map(row => JSON.stringify(row)).join("\n"))
    await snapshot("session.import", { path: "tools.jsonl" })
    const toolFork = await snapshot("session.fork")
    const journal = readFileSync(join(home, "sessions", toolFork.session_id + ".jsonl"), "utf8")
    expect(journal).not.toContain('"stale"')
    expect((await request("session.copy", { scope: "all" }, "session.copied")).payload.text).toContain("a tool result")
    await prompt("continue with tools")
    expect(modelInputs.at(-1)).toContainEqual(extraRows[2]!.item)
    expect(modelInputs.at(-1)![0]!.content).toContain("earlier summary")
    await snapshot("session.attach", { session_id: "original" })
    expect((await request("session.info", {}, "session.info_result")).payload.title).toBe("First title")
    const list = await request("session.list", { query: "kept" }, "session.list_result")
    expect(list.payload.sessions.map((s: { id: string }) => s.id)).toContain("original")

    await restart()
    expect((await snapshot("session.attach", { session_id: id })).payload.title).toBe("Independent copy")
    expect(replay.filter(e => e.type === "llm.text_done").map(e => e.payload.text)).toEqual([last, "answer: only on fork"])
    expect((await snapshot("session.attach", { session_id: "original" })).payload.title).toBe("First title")
  })
}, 30_000)

test("default HTML export escapes transcript text and the subagent depth survives restart", async () => {
  await withSessionDaemon(async ({ snapshot, prompt, request, restart, ws }) => {
    await snapshot("session.create", { session_id: "settings" })
    await prompt("<b>release & main</b>")
    expect((await request("session.export", {}, "session.exported")).payload.path).toBe(join(ws, "settings.html"))
    const html = readFileSync(join(ws, "settings.html"), "utf8")
    expect(html).toContain("&lt;b&gt;release &amp; main&lt;/b&gt;")
    expect(html).not.toContain("<b>release")
    expect((await request("rlm.depth", { depth: 9 }, "error")).payload.message).toContain("DepthMustBeZeroToEight")
    await request("rlm.depth", { depth: 0 }, "rlm.depth_result")
    await restart()
    expect((await snapshot("session.attach", { session_id: "settings" })).payload.max_depth).toBe(0)
  })
}, 30000)
