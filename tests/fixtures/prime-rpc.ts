import { expect } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "../helpers/cli"

export type Frame = Record<string, any>
export async function isolated(run: (f: ReturnType<typeof setup>) => Promise<void>) {
  const f = setup()
  try { await run(f) } finally { await f.close() }
}

function setup() {
  const root = mkdtempSync("/tmp/pylon-prpc-")
  const home = join(root, "home")
  const ws = join(root, "ws")
  mkdirSync(home)
  mkdirSync(ws)
  const env = {
    PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: join(root, "daemon.sock"),
    PYLON_DAEMON_BIN: process.env.PYLON_DAEMON_BIN ?? resolve(cliBinary, "../pylond"),
    PYLON_PYTHON_SCRIPT: process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../../python/ptc_worker/runtime.py"),
  }
  const calls: Frame[] = []
  const endpoints: { path: string; auth: string | null; google: string | null }[] = []
  const auth: (string | null)[] = []
  const clients: { proc: Bun.Subprocess; end: () => Promise<number> }[] = []
  const hold = Promise.withResolvers<void>()
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      auth.push(req.headers.get("authorization"))
      const path = new URL(req.url).pathname
      endpoints.push({ path, auth: req.headers.get("authorization"), google: req.headers.get("x-goog-api-key") })
      if (path === "/google/models") return Response.json({ models: [
        { name: "models/gemini-2.5-flash", supportedGenerationMethods: ["generateContent"] },
        { name: "models/gemini-2.5-pro", supportedGenerationMethods: ["streamGenerateContent"] },
        { name: "models/embed", supportedGenerationMethods: ["embedContent"] },
      ] })
      if (path === "/chat/models") return Response.json({ data: [{ id: "gpt-4o-mini" }, { id: "gpt-4o" }] })
      if (path.endsWith("/models")) return Response.json({ data: [{ id: "first" }, { id: "second" }] })
      const body = await req.json() as Frame
      calls.push(body)
      const sse = { headers: { "content-type": "text/event-stream" } }
      if (path.startsWith("/google/models/")) return new Response("data: " + JSON.stringify({
        candidates: [{ index: 0, content: { role: "model", parts: [{ text: "Gemini reply" }] }, finishReason: "STOP" }],
        usageMetadata: { promptTokenCount: 3, candidatesTokenCount: 2, totalTokenCount: 5 },
      }) + "\n\n", sse)
      if (path === "/chat/chat/completions") return new Response("data: " + JSON.stringify({
        choices: [{ index: 0, delta: { content: "Chat reply" }, finish_reason: "stop" }],
      }) + "\n\ndata: [DONE]\n\n", sse)
      const last = body.input.filter((row: Frame) => row.role === "user").at(-1)?.content
      if (last === "fail") return Response.json({ error: { message: "fixture rejected" } }, { status: 400 })
      if (last === "503" && calls.filter(x => x.input.at(-1)?.content === "503").length === 1) {
        return Response.json({ error: { message: "fixture transient" } }, { status: 503 })
      }
      return new Response(new ReadableStream({
        async start(controller) {
          const emit = (frame: Frame) => controller.enqueue(new TextEncoder().encode("data: " + JSON.stringify(frame) + "\n\n"))
          if (body.instructions?.includes("Review the trajectory")) {
            const edits = last.includes("Requested refinement scope: global") ? [] : [
              { action: "create", kind: "prompt", id: "rpc-review", title: "Review first", content: "RPC-REVIEW-PENDING" },
            ]
            emit({ type: "response.output_text.delta", delta: JSON.stringify({
              summary: "Review policy", rationale: "Repeated request", expectedOutcome: "Consistent response", edits,
            }) })
            emit({ type: "response.completed", response: { usage: { input_tokens: 10, output_tokens: 4 } } })
            controller.close()
            return
          }
          if ((last === "use-tool" || last === "show-image") && !body.input.some((x: Frame) => x.type === "function_call_output")) {
            const item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "python_repl", arguments: "" }
            emit({ type: "response.output_item.added", item })
            emit({ type: "response.output_item.done", item: { ...item, arguments: JSON.stringify({
              code: last === "show-image" ? 'import time; time.sleep(0.6); display.image("pixel.png"); print("preview")' : "print(6 * 7)",
            }) } })
            emit({ type: "response.completed", response: { usage: { input_tokens: 4, output_tokens: 2 } } })
            controller.close()
            return
          }
          emit({ type: "response.output_text.delta", delta: "mock " })
          if (last === "wait" || (typeof last === "string" && last.includes("HOLD-ACTIVE-GOAL")) || (body.instructions?.startsWith("Summarize a previous conversation branch") && last.includes("HOLD-BRANCH"))) await hold.promise
          if (req.signal.aborted) return
          emit({ type: "response.output_text.delta", delta: "reply" })
          emit({ type: "response.completed", response: { usage: { input_tokens: 6, output_tokens: 3 } } })
          controller.close()
        },
      }), { headers: { "content-type": "text/event-stream" } })
    },
  })
  writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "rpc-fixture-key", base_url: server.url.origin + "/v1", model: "first" }))
  function connect(args = ["--mode", "rpc"]) {
    const proc = Bun.spawn([cliBinary, ...args], { cwd: ws, env, stdin: "pipe", stdout: "pipe", stderr: "pipe", timeout: 40_000 })
    const err = new Response(proc.stderr).text()
    const reader = proc.stdout.getReader()
    const decode = new TextDecoder()
    let buffer = ""
    let id = 0
    async function next(): Promise<Frame> {
      while (!buffer.includes("\n")) {
        const { value, done } = await reader.read()
        if (done) throw Error("Unexpected EOF " + (await proc.exited) + ": " + await err)
        buffer += decode.decode(value, { stream: true })
      }
      const end = buffer.indexOf("\n")
      const line = buffer.slice(0, end)
      buffer = buffer.slice(end + 1)
      expect(line).not.toContain("rpc-fixture-key")
      return JSON.parse(line)
    }
    function send(data: Frame | string) {
      proc.stdin.write((typeof data === "string" ? data : JSON.stringify(data)) + "\n")
      void proc.stdin.flush()
    }
    async function until(type: string, key?: string) {
      const seen: Frame[] = []
      while (true) {
        const frame = await next()
        if (frame.type === type && (key === undefined || frame.id === key)) return { frame, seen }
        seen.push(frame)
      }
    }
    async function request(type: string, fields: Frame = {}, success = true) {
      const key = "request-" + (++id)
      send({ type, id: key, ...fields })
      const result = await until("response", key)
      expect(result.frame, JSON.stringify(result.frame)).toMatchObject({ type: "response", command: type, id: key, success })
      return { ...result, data: result.frame.data }
    }
    async function end() {
      if (proc.exitCode === null && proc.signalCode === null) await proc.stdin.end()
      return await proc.exited
    }
    const c = { request, send, next, until, end, proc, err }
    clients.push(c)
    return c
  }
  async function close() {
    hold.resolve()
    for (const c of clients) {
      if (c.proc.exitCode === null && c.proc.signalCode === null) await c.end()
    }
    if (existsSync(env.PYLON_SOCK + ".pid")) {
      const result = Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env })
      expect(await result.exited).toBe(0)
    }
    server.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
  async function print(mode: "json" | "text", prompts: string[]) {
    const proc = Bun.spawn([cliBinary, "--mode", mode, "--prime", "--no-session", "-p", ...prompts], {
      cwd: ws, env, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 15_000,
    })
    const [code, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
    return { code, out, err }
  }
  return { home, ws, env, calls, connect, close, print, origin: server.url.origin, auth, endpoints, release: () => hold.resolve() }
}
