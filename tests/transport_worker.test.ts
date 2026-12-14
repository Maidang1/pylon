import { expect, test } from "bun:test"
import { join } from "node:path"
import { readFileSync, writeFileSync } from "node:fs"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("Prime worker validates and persists transport without changing ordinary Responses", async () => {
  await isolated(async ({ home, connect, calls }) => {
    const file = join(home, "settings.json")
    writeFileSync(file, JSON.stringify({ transport: "sse", keep: 7 }))
    const c = connect(daemon)
    const state = async () => (await c.request("get_connection_state")).data.transport
    expect(await state()).toBe("sse")
    await c.request("set_transport", { transport: "auto", activeSessionId: "missing" }, false)
    for (const transport of [null, 1, "ws", "WebSocket", undefined]) {
      expect((await c.request("set_transport", { transport }, false)).frame.error).toBe("set_transport requires a transport")
    }
    for (const transport of ["auto", "sse", "websocket-cached", "websocket"]) {
      expect((await c.request("set_transport", { transport })).frame).not.toHaveProperty("data")
      expect(await state()).toBe(transport)
      expect(JSON.parse(readFileSync(file, "utf8"))).toMatchObject({ transport, keep: 7 })
    }
    await c.request("prompt", { message: "ordinary" })
    await c.until("agent_end")
    expect(calls).toHaveLength(1)
    expect(calls[0]).not.toHaveProperty("prompt_cache_key")
    writeFileSync(file, "{")
    await c.request("set_transport", { transport: "auto" }, false)
    expect(await state()).toBe("websocket")
    expect(readFileSync(file, "utf8")).toBe("{")
  })
}, 45_000)

function gateway(home: string) {
  const upgrades: Request[] = []
  const frames: { socket: number; body: Frame }[] = []
  const posts: Frame[] = []
  let refused = false
  const completed = (text: string, id: string) => ({ type: "response.done", response: {
    id, status: "completed", usage: { input_tokens: 10, output_tokens: 2 },
    output: [{ role: "assistant", type: "message", content: [{ type: "output_text", text }] }],
  } })
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req, server) {
      if (req.method === "GET") {
        upgrades.push(req)
        if (!refused && server.upgrade(req, { data: upgrades.length })) return
        return new Response(null, { status: 426 })
      }
      posts.push(await req.json() as Frame)
      return new Response("data: " + JSON.stringify(completed("HTTP", "http")) + "\n\n", {
        headers: { "content-type": "text/event-stream" },
      })
    },
    websocket: {
      data: 0,
      message(ws, data) {
        const body = JSON.parse(data.toString())
        frames.push({ socket: ws.data, body })
        const last = body.input.at(-1).content
        if (last === "cold" && body.previous_response_id) {
          ws.send(JSON.stringify({ type: "error", error: { code: "previous_response_not_found" } }))
          return
        }
        if (last === "early") return ws.close()
        if (last === "bad") return void ws.send("not JSON")
        ws.send(JSON.stringify({ type: "response.output_text.delta", delta: "WS" }))
        if (last === "hold") return
        if (last === "late") return ws.close()
        ws.send(JSON.stringify(completed("WS", "resp_" + frames.length)))
      },
    },
  })
  const claims = { "https://api.openai.com/auth": { chatgpt_account_id: "account" } }
  const access = "local." + Buffer.from(JSON.stringify(claims)).toString("base64url") + ".fixture"
  writeFileSync(join(home, "provider-auth.json"), JSON.stringify({ selected: "local", credentials: { local: {
    type: "oauth", provider: "responses", transport: "codex", model: "gpt-5.2",
    base_url: server.url.origin + "/backend-api/codex", grant: { access, client_id: "test" },
  } } }))
  return { upgrades, frames, posts, access, refuse: () => { refused = true }, close: () => server.stop(true) }
}

test("Codex streams real response.create frames and uses only a matching connection's continuation", async () => {
  await isolated(async ({ connect, home }) => {
    const g = gateway(home)
    try {
      const c = connect(daemon)
      const session = (await c.request("get_state")).data.sessionId
      const prompt = async (message: string) => {
        await c.request("prompt", { message })
        return (await c.until("agent_end")).frame.messages.at(-1).stopReason
      }
      await c.request("set_transport", { transport: "websocket-cached" })
      expect(await prompt("first")).toBe("stop")
      expect(g.frames[0]?.body).toMatchObject({ type: "response.create", store: false, prompt_cache_key: session })
      const req = g.upgrades[0]!
      expect(new URL(req.url).pathname).toBe("/backend-api/codex/responses")
      expect(req.headers.get("openai-beta")).toBe("responses_websockets=2026-02-06")
      expect(req.headers.get("authorization")).toBe("Bearer " + g.access)
      expect(req.headers.get("chatgpt-account-id")).toBe("account")
      expect(req.headers.get("session_id")).toBe(session)
      expect(await prompt("next")).toBe("stop")
      expect(g.frames[1]).toMatchObject({ socket: 1, body: { previous_response_id: "resp_1" } })
      expect(g.frames[1]?.body.input).toHaveLength(1)
      expect(await prompt("cold")).toBe("stop")
      expect(g.frames[2]?.body.previous_response_id).toBe("resp_2")
      expect(g.frames[3]?.socket).toBe(2)
      expect(g.frames[3]?.body.previous_response_id).toBeUndefined()
      expect(g.frames[3]?.body.input.length).toBeGreaterThan(1)
      await c.request("set_transport", { transport: "websocket" })
      expect(await prompt("full")).toBe("stop")
      expect(g.frames.at(-1)?.body.previous_response_id).toBeUndefined()
      expect(await prompt("late")).toBe("error")
      expect(await prompt("bad")).toBe("error")
      expect(g.posts).toHaveLength(0)
      expect(await prompt("early")).toBe("stop")
      expect(g.posts).toHaveLength(1)
      expect(g.posts[0]).not.toHaveProperty("type")
      await c.request("set_transport", { transport: "sse" })
      const before = g.upgrades.length
      expect(await prompt("http")).toBe("stop")
      expect(g.upgrades).toHaveLength(before)
      g.refuse()
      await c.request("set_transport", { transport: "auto" })
      expect(await prompt("auto")).toBe("stop")
      expect(g.upgrades).toHaveLength(before + 1)
      expect(g.posts).toHaveLength(3)
    } finally { g.close() }
  })
}, 45_000)

test("aborting a blocked Codex socket leaves another session streaming and never falls back", async () => {
  await isolated(async ({ connect, home }) => {
    const g = gateway(home)
    try {
      const a = connect(daemon), b = connect(daemon)
      await a.request("prompt", { message: "hold" })
      await a.until("message_update")
      await b.request("prompt", { message: "hi" })
      await b.until("agent_end")
      await a.request("abort")
      await b.request("prompt", { message: "again" })
      await b.until("agent_end")
      expect(g.frames.map(f => f.socket)).toEqual([1, 2, 2])
      expect(g.frames[0]?.body.prompt_cache_key).not.toBe(g.frames[1]?.body.prompt_cache_key)
      expect(g.frames[1]?.body.previous_response_id).toBeUndefined()
      expect(g.posts).toHaveLength(0)
    } finally { g.close() }
  })
}, 45_000)
