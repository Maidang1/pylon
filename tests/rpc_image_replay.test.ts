import { expect, test } from "bun:test"
import { readFileSync, unlinkSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"
import { cliBinary } from "./helpers/cli"

const worker = ["rpc", "--prime", "--daemon"]
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
const pixel = { type: "image", mimeType: "image/png", data: png }
const gif = { type: "image", mimeType: "image/gif", data: "R0lGODlh" }
const tool = (rows: Frame[]) => rows.find(row => row.role === "toolResult")!

test("native replay gates images and a cold Prime attach restores both sides across replay batches", async () => {
  await isolated(async ({ connect, home, ws, env, calls }) => {
    const original = join(ws, "pixel.png")
    writeFileSync(original, Buffer.from(png, "base64"))
    const owner = connect(worker)
    const { sessionId, sessionFile } = (await owner.request("create")).data
    // A model item larger than the native 256 KiB batch separates the two
    // image events. The fixture only executes a real Python cell for show-image.
    const large = { ...pixel, data: Buffer.concat([Buffer.from(png, "base64"), Buffer.alloc(205_000)]).toString("base64") }
    await owner.request("prompt_and_wait", { message: "before", images: [{ ...large, path: original }, gif] })
    await owner.request("prompt_and_wait", { message: "show-image" })
    await owner.request("prompt_and_wait", { message: "[Images: 1] after", images: [gif] })
    const live = (await owner.request("get_messages")).data.messages
    expect(live[0].content.slice(1)).toEqual([large, gif])
    expect(tool(live).content[1]).toEqual(pixel)
    expect(await owner.end()).toBe(0)
    unlinkSync(original)
    const events = readFileSync(sessionFile, "utf8").trim().split("\n").map(line => JSON.parse(line))
      .filter(e => e.type === "event" && e.payload.image_count)
    expect(events.map(e => [e.event, e.payload.image_count])).toEqual([["user.message", 2], ["ptc.exec_end", 1], ["user.message", 1]])
    for (const e of events) {
      expect(JSON.stringify(e)).not.toContain("data:image/")
      expect(JSON.stringify(e)).not.toContain(original)
      expect(JSON.stringify(e)).not.toContain("session-artifacts")
      const urls = JSON.parse(readFileSync(join(home, "session-artifacts", sessionId, "attachments", e.id + ".json"), "utf8"))
      expect(urls).toHaveLength(e.payload.image_count)
    }
    const shutdown = Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env })
    expect(await shutdown.exited).toBe(0)

    const native = async (enabled: boolean) => {
      const c = connect(["rpc"])
      if (enabled) {
        c.send({ type: "workspace.select", payload: { path: ws, tool_images: true } })
        await c.until("workspace.selected")
      }
      c.send({ type: "session.attach", payload: { session_id: sessionId } })
      const { seen } = await c.until("session.snapshot")
      c.send({ type: "session.trace", payload: { session_id: sessionId } })
      expect(JSON.stringify((await c.until("session.trace_result")).frame)).not.toContain("data:image/")
      expect(await c.end()).toBe(0)
      return seen.filter(e => e.payload.image_count)
    }
    const plain = await native(false)
    expect(plain.map(e => e.seq)).toEqual(events.map(e => e.id))
    expect(plain.every(e => e.payload.images === undefined)).toBeTrue()
    const enabled = await native(true)
    expect(enabled.map(e => e.seq)).toEqual(plain.map(e => e.seq))
    expect(enabled.map(e => e.payload.images)).toEqual([
      ["data:image/png;base64," + large.data, "data:image/gif;base64," + gif.data],
      ["data:image/png;base64," + png], ["data:image/gif;base64," + gif.data],
    ])

    const reader = connect(worker)
    await reader.request("create", { sessionPath: sessionFile })
    const elide = ["elide_snapshot_images"]
    await reader.request("attach", { capabilities: [...elide, "chunked_snapshot"] })
    const chunks = (await reader.until("session_snapshot_end")).seen.filter(e => e.type === "session_snapshot_chunk")
    const snapshot = chunks.flatMap(e => e.messages)
    expect(snapshot[0].content.slice(1)).toEqual([large, gif])
    expect(tool(snapshot).content[1]).toEqual({ ...pixel, data: "", elidedBytes: png.length, widthPx: 1, heightPx: 1 })
    const tail = (await reader.request("get_messages", { page: { from: "end", limit: 2 } })).data
    expect(tail.messages[0].content[0].text).toBe("[Images: 1] after")
    const pair = (await reader.request("get_messages", { page: { from: "end", before: tail.firstEntryId, limit: 2 } })).data
    expect(tool(pair.messages).toolCallId).toBe(tool(live).toolCallId)
    expect(tool(pair.messages).content).toEqual(tool(live).content)
    const head = (await reader.request("get_messages", { page: { from: "start", until: pair.firstEntryId, limit: 20 } })).data
    const restored = [...head.messages, ...pair.messages, ...tail.messages]
    expect(restored.map(row => row.content)).toEqual(live.map((row: Frame) => row.content))
    expect(JSON.stringify(restored)).not.toContain(original)
    expect(JSON.stringify(restored)).not.toContain("session-artifacts")
    expect(tool((await reader.request("get_messages", { capabilities: elide })).data.messages).content[1]).toEqual(tool(snapshot).content[1])
    expect(tool((await reader.request("get_messages")).data.messages).content[1]).toEqual(pixel)
    expect(calls).toHaveLength(4)
  })
}, 60_000)

test("missing attachments preserve the caption, cell output and call identity without guessing image data", async () => {
  await isolated(async ({ connect, home, ws }) => {
    writeFileSync(join(ws, "pixel.png"), Buffer.from(png, "base64"))
    const c = connect(worker)
    const { sessionId, sessionFile } = (await c.request("create")).data
    await c.request("prompt_and_wait", { message: "show-image" })
    await c.request("prompt_and_wait", { message: "caption", images: [gif] })
    const before = (await c.request("get_messages")).data.messages
    await c.end()
    for (const line of readFileSync(sessionFile, "utf8").trim().split("\n")) {
      const entry = JSON.parse(line)
      if (entry.type === "event" && entry.payload.image_count) {
        // A missing tool sidecar has the same event as an old count-only log.
        unlinkSync(join(home, "session-artifacts", sessionId, "attachments", entry.id + ".json"))
      }
    }
    const reader = connect([...worker, "--session", sessionId])
    const rows = (await reader.request("get_messages")).data.messages
    expect(tool(rows).toolCallId).toBe(tool(before).toolCallId)
    expect(tool(rows).content[0]).toEqual(tool(before).content[0])
    expect(rows.at(-2).content[0].text).toBe("caption")
    for (const row of [tool(rows), rows.at(-2)]) {
      expect(row.content[1]).toEqual({ type: "text", text: "[1 saved image unavailable]" })
      expect(row.content.some((part: Frame) => part.type === "image")).toBeFalse()
    }
  })
}, 40_000)

test("a local fork owns the selected user and tool attachments and keeps custom context after restart", async () => {
  await isolated(async ({ connect, home, ws, env, calls }) => {
    writeFileSync(join(ws, "pixel.png"), Buffer.from(png, "base64"))
    const c = connect(worker)
    const source = (await c.request("create")).data
    await c.request("append_custom_message", { message: { customType: "note", content: "fork context", display: false } })
    await c.request("prompt_and_wait", { message: "retain", images: [gif] })
    await c.request("prompt_and_wait", { message: "show-image" })
    await c.request("prompt_and_wait", { message: "discard", images: [pixel] })
    const turns = (await c.request("get_fork_messages")).data.messages
    await c.request("fork", { entryId: turns.at(-1).entryId })
    const fork = (await c.request("get_state")).data
    expect(fork.sessionId).not.toBe(source.sessionId)
    await c.end()
    expect(await Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env }).exited).toBe(0)
    unlinkSync(join(ws, "pixel.png"))
    for (const line of readFileSync(source.sessionFile, "utf8").trim().split("\n")) {
      const entry = JSON.parse(line)
      if (entry.type === "event" && entry.payload.image_count) {
        unlinkSync(join(home, "session-artifacts", source.sessionId, "attachments", entry.id + ".json"))
      }
    }
    const copy = connect([...worker, "--session", fork.sessionId])
    const rows = (await copy.request("get_messages")).data.messages
    expect(rows[0]).toMatchObject({ role: "custom", customType: "note", content: "fork context", display: false })
    expect(rows.find((r: Frame) => r.role === "user").content).toEqual([{ type: "text", text: "retain" }, gif])
    expect(tool(rows).content[1]).toEqual(pixel)
    expect(JSON.stringify(rows)).not.toContain("discard")
    await copy.request("prompt_and_wait", { message: "continue here" })
    expect(calls.at(-1)!.input.filter((r: Frame) => r.content === "fork context")).toHaveLength(1)
  })
}, 45_000)
