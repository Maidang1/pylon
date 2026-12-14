import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"
import { cliBinary } from "./helpers/cli"

const daemon = ["rpc", "--prime", "--daemon"]
const edge = (type: string, source_request_id: string, target_request_id: string) =>
  ({ type, source_request_id, target_request_id })

test("fork before the second prompt shares only the first committed request", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(daemon)
    const prompt = async (message: string) => {
      await c.request("prompt", { message })
      await c.until("agent_end")
    }
    await prompt("common")
    await prompt("original")
    const { sessionId } = (await c.request("get_state")).data
    const original = (await c.request("get_semantic_edges")).data.edges
    expect(original).toHaveLength(1)
    const entries = (await c.request("get_fork_messages")).data.messages
    await c.request("fork", { entryId: entries[1].entryId })
    expect((await c.request("get_semantic_edges")).data.edges).toEqual([])
    await prompt("alternate")
    const branch = (await c.request("get_semantic_edges")).data.edges
    expect(branch).toHaveLength(1)
    expect(branch[0].source_request_id).toBe(original[0].source_request_id)
    expect(branch[0].target_request_id).not.toBe(original[0].target_request_id)
    expect((await c.request("get_semantic_edges", { activeSessionId: sessionId })).data.edges).toEqual(original)
  })
}, 45_000)

test("semantic edges use wire IDs, ignore failures, claim compaction once and survive a restart", async () => {
  await isolated(async ({ home, ws, env, connect, origin }) => {
    const calls: { id: string, session: string, key: string }[] = []
    const proxy = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      async fetch(req) {
        const path = new URL(req.url).pathname
        if (req.method === "POST") calls.push({
          id: req.headers.get("x-acp-model-request-id") ?? "",
          session: req.headers.get("x-acp-agent-session-id") ?? "",
          key: req.headers.get("idempotency-key") ?? "",
        })
        return fetch(origin + path, { method: req.method, body: req.method === "POST" ? await req.text() : undefined })
      },
    })
    try {
      const config = join(home, "config.json")
      writeFileSync(config, JSON.stringify({ ...JSON.parse(readFileSync(config, "utf8")), base_url: proxy.url.origin + "/v1" }))
      const c = connect(daemon)
      const { sessionId } = (await c.request("get_state")).data
      const edges = async () => (await c.request("get_semantic_edges")).data.edges
      const prompt = async (message: string) => {
        await c.request("prompt", { message })
        await c.until("agent_end")
      }
      expect(await edges()).toEqual([])
      await prompt("first")
      await prompt("503")
      expect(calls).toHaveLength(3)
      expect(calls[1]!.id).toBe(calls[2]!.id)
      await c.request("compact", { customInstructions: "summarize" })
      await prompt("fail")
      await prompt("after")
      expect(calls).toHaveLength(6)
      for (const call of calls) {
        expect(call.id).toMatch(/^[0-9a-f]{32}$/)
        expect(call.session).toBe(sessionId)
        expect(call.key).toBe(call.id)
      }
      const ids = calls.map(c => c.id)
      const expected = [
        edge("continuation", ids[0]!, ids[1]!),
        edge("compaction_attempt", ids[1]!, ids[3]!),
        edge("compaction", ids[3]!, ids[5]!),
      ]
      expect(await edges()).toEqual(expected)
      expect(await c.end()).toBe(0)
      const shutdown = Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env })
      expect(await shutdown.exited).toBe(0)
      const reopened = connect([...daemon, "--session", sessionId])
      expect((await reopened.request("get_semantic_edges")).data).toEqual({ edges: expected })
    } finally {
      proxy.stop(true)
    }
  })
}, 45_000)

test("a model-spawned child links its real first and last requests to the correct parent", async () => {
  await isolated(async ({ home, connect }) => {
    const calls: { id: string, session: string }[] = []
    const model = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      async fetch(req) {
        if (req.method !== "POST") return Response.json({ data: [{ id: "first" }] })
        const body = await req.json() as Frame
        calls.push({ id: req.headers.get("x-acp-model-request-id") ?? "", session: req.headers.get("x-acp-agent-session-id") ?? "" })
        const item = { type: "function_call", id: "fc_one", call_id: "call_one", name: "python_repl", arguments: "" }
        const code = 'print(await rlm.spawn("report", background=False))'
        const events: Frame[] = calls.length === 1 && body.input ? [
          { type: "response.output_item.added", item },
          { type: "response.output_item.done", item: { ...item, arguments: JSON.stringify({ code }) } },
        ] : [{ type: "response.output_text.delta", delta: "done" }]
        events.push({ type: "response.completed", response: { usage: { input_tokens: 5, output_tokens: 2 } } })
        return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), {
          headers: { "content-type": "text/event-stream" },
        })
      },
    })
    try {
      const config = join(home, "config.json")
      writeFileSync(config, JSON.stringify({ ...JSON.parse(readFileSync(config, "utf8")), base_url: model.url.origin + "/v1" }))
      const c = connect(daemon)
      await c.request("prompt", { message: "delegate" })
      await c.until("agent_end")
      expect(calls).toHaveLength(3)
      const parent = calls[0]!, child = calls[1]!, next = calls[2]!
      expect(child.session).not.toBe(parent.session)
      expect(next.session).toBe(parent.session)
      expect((await c.request("get_semantic_edges")).data.edges).toEqual([
        edge("continuation", parent.id, next.id),
        edge("subagent_return", child.id, next.id),
        edge("subagent_call", parent.id, child.id),
      ])
    } finally {
      model.stop(true)
    }
  })
}, 45_000)
