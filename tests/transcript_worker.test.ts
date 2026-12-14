import { expect, test } from "bun:test"
import { writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("a windowed snapshot streams the last 512 messages and supports bounded backfill without duplicates", async () => {
  await isolated(async ({ ws, connect }) => {
    const path = join(ws, "history.jsonl")
    const entries = Array.from({ length: 522 }, (_, i) => ({
      type: "message", id: "e" + i, parentId: i ? "e" + (i - 1) : null,
      message: { role: i % 2 ? "assistant" : "user", content: [{ type: "text", text: "row-" + i + "-" + "z".repeat(1120) }] },
    }))
    writeFileSync(path, [{ type: "session", id: "source", version: 3, cwd: ws }, ...entries].map(entry => JSON.stringify(entry)).join("\n") + "\n")
    const c = connect(daemon)
    await c.request("create", { sessionPath: path })
    const { data } = await c.request("attach", { capabilities: ["slim_attach", "chunked_snapshot", "windowed_snapshot"] })
    expect(data.snapshot.summary.messageCount).toBe(522)
    expect(data.snapshot.messages).toEqual([])
    expect(data.snapshot.lastUserPromptMs).toBeGreaterThan(0)
    expect(data.snapshotStream).toMatchObject({ messageCount: 512, targetChunkBytes: 524288 })
    const { frame, seen } = await c.until("session_snapshot_end")
    expect(seen[0]).toMatchObject({ type: "session_snapshot_begin", purpose: "attach", snapshotId: data.snapshotStream.id, snapshot: data.snapshot })
    const chunks = seen.slice(1)
    expect(chunks.length).toBeGreaterThan(1)
    for (const [index, chunk] of chunks.entries()) {
      expect(chunk).toMatchObject({ type: "session_snapshot_chunk", snapshotId: data.snapshotStream.id, index })
      expect(Buffer.byteLength(JSON.stringify(chunk.messages))).toBeLessThanOrEqual(data.snapshotStream.targetChunkBytes + 2)
    }
    expect(frame).toMatchObject({ chunkCount: chunks.length, snapshotId: data.snapshotStream.id, lastEventCursor: data.lastEventCursor })
    const before = data.snapshot.historyBeforeEntryId
    const historyLeafId = data.snapshot.state.leafId
    const prior = (await c.request("get_messages", { page: { from: "end", before, limit: 20 }, historyLeafId })).data
    expect(prior).toMatchObject({ more: false, historyLeafId })
    expect(prior.messages).toHaveLength(10)
    const all = [...prior.messages, ...chunks.flatMap(chunk => chunk.messages)]
    expect(all.map(row => row.content[0].text)).toEqual(entries.map(row => row.message.content[0]!.text))
    const head = (await c.request("get_messages", { page: { from: "start", until: before, limit: 4 } })).data
    expect(head.messages).toEqual(prior.messages.slice(0, 4))
    expect(head.more).toBeTrue()
    const rest = (await c.request("get_messages", { page: { from: "start", after: head.lastEntryId, until: before, limit: 12 } })).data
    expect(rest.messages).toEqual(prior.messages.slice(4))
    expect(rest.more).toBeFalse()
    await c.request("get_messages", { page: { from: "end", before: "another-session", limit: 1 } }, false)
    await c.request("get_messages", { page: { from: "end", limit: 1 }, historyLeafId: "stale" }, false)
  })
}, 45_000)

test("page boundaries retain tool pairs, custom rows and older messages across compaction", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(daemon)
    const { data } = await c.request("attach", { capabilities: ["chunked_snapshot"] })
    expect(data.messages).toEqual([])
    expect((await c.until("session_snapshot_end")).frame.chunkCount).toBe(0)
    await c.request("prompt_and_wait", { message: "use-tool" })
    const page = async (params: Frame) => (await c.request("get_messages", { page: params })).data
    const head = await page({ from: "start", limit: 2 })
    expect(head.messages.map((m: Frame) => m.role)).toEqual(["user"])
    const pair = await page({ from: "end", limit: 2 })
    expect(pair.messages.map((m: Frame) => m.role)).toEqual(["assistant", "toolResult", "assistant"])
    const leaf = pair.historyLeafId
    await c.request("append_custom_message", { message: { customType: "note", content: "extra" } })
    const tail = (await c.request("get_messages", { page: { from: "end", limit: 1 }, historyLeafId: leaf })).data
    expect(tail.messages.map((m: Frame) => m.role)).toEqual(["assistant", "custom"])
    await c.request("compact")
    const older = await page({ from: "start", limit: 32 })
    expect(older.messages.map((m: Frame) => m.role)).toEqual(["user", "assistant", "toolResult", "assistant", "custom", "compactionSummary"])
    expect((await c.request("get_session_context")).data.context.messages[0].role).toBe("compactionSummary")
  })
}, 35_000)

test("live tool images reach the RPC stream and can be elided without changing the original result", async () => {
  await isolated(async ({ connect, ws }) => {
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    writeFileSync(join(ws, "pixel.png"), Buffer.from(png, "base64"))
    const c = connect(daemon)
    await c.request("prompt", { message: "show-image" })
    await c.until("tool_execution_start")
    expect((await c.request("get_connection_state")).data.activeToolNames).toEqual(["python_repl"])
    const { frame } = await c.until("tool_execution_end")
    const image = { type: "image", data: png, mimeType: "image/png" }
    expect(frame.result.content).toContainEqual(image)
    await c.until("agent_end")
    const { data } = await c.request("attach", { capabilities: ["elide_snapshot_images"] })
    expect(data.snapshot.state.activeToolNames).toEqual([])
    const parts = (rows: Frame[]) => rows.find(r => r.role === "toolResult")!.content
    expect(parts(data.messages)[1]).toEqual({ ...image, data: "", elidedBytes: png.length, widthPx: 1, heightPx: 1 })
    expect(parts((await c.request("get_messages")).data.messages)[1]).toEqual(image)
  })
}, 35_000)
