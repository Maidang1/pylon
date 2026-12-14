import { expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"

const token = "local-mock-client"
function environment() {
  const root = mkdtempSync("/tmp/pylon-a2a-test-")
  const home = join(root, "home")
  const ws = join(root, "workspace")
  mkdirSync(home)
  mkdirSync(ws)
  const env = {
    PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: join(root, "daemon.sock"),
    PYLON_DAEMON_BIN: process.env.PYLON_DAEMON_BIN ?? resolve(cliBinary, "../pylond"),
    PYLON_PYTHON_SCRIPT: process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
  }
  return { root, home, ws, env }
}

function send(text: string, contextId?: string, configuration = {}) {
  return { message: { messageId: crypto.randomUUID(), role: "ROLE_USER", parts: [{ text }], contextId }, configuration }
}

async function fixture(options: { clients?: boolean; mint?: boolean; flags?: string[]; temporary?: boolean }, run: (f: {
  url: string; key: string; file: string; inputs: string[][]; release: () => void
  post: (method: string, params?: object, key?: string) => Promise<Response>
  rpc: (method: string, params?: object, key?: string) => Promise<any>
  stop: () => Promise<number>; stopDaemon: () => Promise<void>; exited: Promise<number>
}) => Promise<void>) {
  const { root, home, ws, env } = environment()
  const inputs: string[][] = []
  const hold = Promise.withResolvers<void>()
  const provider = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: Array<{ role: string; content: string }> }
      const messages = input.filter(x => x.role === "user").map(x => x.content)
      inputs.push(messages)
      const last = messages.at(-1)
      if (last === "fail") return Response.json({ error: { message: "fixture rejected prompt" } }, { status: 400 })
      return new Response(new ReadableStream({
        async start(controller) {
          const emit = (e: object) => controller.enqueue(new TextEncoder().encode("data: " + JSON.stringify(e) + "\n\n"))
          emit({ type: "response.output_text.delta", delta: "reply " })
          if (last === "pause") await hold.promise
          if (req.signal.aborted) return
          emit({ type: "response.output_text.delta", delta: last })
          emit({ type: "response.completed", response: { usage: { input_tokens: 5, output_tokens: 2 } } })
          controller.close()
        },
      }), { headers: { "Content-Type": "text/event-stream" } })
    },
  })
  writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "mock", base_url: provider.url.origin + "/v1", model: "mock" }))
  const args = [cliBinary, ...options.temporary ? ["--no-session"] : [], "--mode", "a2a", "--a2a-host", "127.0.0.1", "--a2a-port", "0", "--daemon-socket", env.PYLON_SOCK, ...options.flags ?? []]
  if (options.clients) {
    const path = join(root, "clients.json")
    writeFileSync(path, JSON.stringify({ alice: token, bob: "second-mock" }))
    args.push("--a2a-clients", path)
  }
  const proc = Bun.spawn(args, {
    cwd: ws, env: options.clients || options.mint ? env : { ...env, PRIME_AGENT_A2A_TOKEN: token },
    stdin: "ignore", stdout: "ignore", stderr: "pipe", timeout: 25_000,
  })
  const stop = async () => {
    if (proc.exitCode === null) proc.kill("SIGTERM")
    return proc.exited
  }
  const stopDaemon = async () => {
    const pidfile = env.PYLON_SOCK + ".pid"
    if (!existsSync(pidfile)) return
    process.kill(Number(readFileSync(pidfile, "utf8")), "SIGTERM")
    for (let i = 0; i < 250 && existsSync(pidfile); i++) await Bun.sleep(20)
    expect(existsSync(pidfile)).toBeFalse()
  }
  let stderr = ""
  try {
    const reader = proc.stderr.getReader()
    const decoder = new TextDecoder()
    while (!stderr.includes("a2a: listening on http://")) {
      const { done, value } = await reader.read()
      if (done) throw Error("A2A exited before ready. " + stderr)
      stderr += decoder.decode(value)
    }
    const url = stderr.match(/listening on (http:\/\/127\.0\.0\.1:\d+)/)![1]!
    const file = stderr.match(/run in (.*) \(send/)?.[1] ?? ""
    const key = options.mint ? readFileSync(file, "utf8").trim() : token
    expect(stderr).not.toContain(key)
    const post = (method: string, params: object = {}, auth = key) => fetch(url, {
      method: "POST", headers: { "Content-Type": "application/json", "A2A-Version": "1.0", Authorization: "bearer " + auth },
      body: JSON.stringify({ id: "call", jsonrpc: "2.0", method, params }), signal: AbortSignal.timeout(12_000),
    })
    const rpc = async (method: string, params: object = {}, auth = key) => {
      const res = await post(method, params, auth)
      expect(res.status).toBe(200)
      return await res.json() as any
    }
    await run({ url, key, file, inputs, post, rpc, release: () => hold.resolve(), stop, stopDaemon, exited: proc.exited })
    if (options.temporary) {
      expect(existsSync(env.PYLON_SOCK)).toBeFalse()
      expect(existsSync(join(home, "sessions"))).toBeFalse()
    }
  } finally {
    hold.resolve()
    await stop()
    await stopDaemon()
    provider.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}

test("A2A --no-session runs a private daemon with a temporary session store", async () => {
  await fixture({ temporary: true }, async ({ rpc, stop }) => {
    expect((await rpc("SendMessage", send("temporary"))).result.task.status.state).toBe("TASK_STATE_COMPLETED")
    expect((await rpc("SendMessage", send("another"))).result.task.status.state).toBe("TASK_STATE_COMPLETED")
    expect(await stop()).toBe(0)
  })
}, 20_000)

async function* frames(res: Response) {
  expect(res.headers.get("content-type")).toStartWith("text/event-stream")
  let buf = ""
  const decoder = new TextDecoder()
  const reader = res.body!.getReader()
  try {
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      buf += decoder.decode(value, { stream: true })
      const lines = buf.split("\n\n")
      buf = lines.pop()!
      for (const line of lines) {
        const obj = JSON.parse(line.slice("data: ".length))
        expect(obj.id).toBe("call")
        yield obj.result
      }
    }
  } finally {
    await reader.cancel()
    reader.releaseLock()
  }
}

test("A2A public discovery, HTTP gates, protocol errors and private per-run token", async () => {
  await fixture({ mint: true, flags: ["--a2a-public-url", "https://front.invalid/a2a"] }, async ({ url, file, key, rpc, stop }) => {
    expect(statSync(file).mode & 0o777).toBe(0o600)
    const card = url + "/.well-known/agent-card.json"
    const got = await fetch(card, { headers: { Host: "front.invalid" } })
    expect(await got.json()).toMatchObject({
      supportedInterfaces: [{ url: "https://front.invalid/a2a", protocolVersion: "1.0", protocolBinding: "JSONRPC" }],
      capabilities: { streaming: true, pushNotifications: false },
      securityRequirements: [{ schemes: { bearer: { list: [] } } }],
    })
    expect((await fetch(card, { headers: { "If-None-Match": got.headers.get("etag")! } })).status).toBe(304)
    expect((await fetch(card, { headers: { Origin: "https://front.invalid" } })).status).toBe(403)
    expect((await fetch(card, { headers: { Host: "foreign.invalid" } })).status).toBe(403)
    const unauth = await fetch(url, { method: "POST" })
    expect(unauth.status).toBe(401)
    expect(unauth.headers.get("www-authenticate")).toBe("Bearer")
    const request = async (body: string, query = "", mime = "application/json") => {
      const r = await fetch(url + query, { method: "POST", headers: { Authorization: "Bearer " + key, "Content-Type": mime }, body })
      return await r.json() as any
    }
    const valid = JSON.stringify({ jsonrpc: "2.0", method: "ListTasks", id: null })
    expect((await request("{")).error.code).toBe(-32700)
    expect((await request("[]")).error.code).toBe(-32600)
    expect((await request(valid)).error.code).toBe(-32009)
    expect((await request(valid, "?A2A-Version=1.0.1")).result.tasks).toEqual([])
    expect((await request(valid, "", "text/plain")).error.code).toBe(-32005)
    expect((await rpc("GetExtendedAgentCard")).error.code).toBe(-32004)
    expect((await rpc("CreateTaskPushNotificationConfig")).error.code).toBe(-32003)
    expect((await rpc("Unknown")).error.code).toBe(-32601)
    expect(await stop()).toBe(0)
    expect(existsSync(file)).toBeFalse()
  })
}, 30_000)

test("A2A client ownership, literal prompts, session continuation, history, pagination and provider failure", async () => {
  await fixture({ clients: true, flags: ["--a2a-max-contexts", "2"] }, async ({ rpc, inputs }) => {
    const bad = send("ignored", "x", { acceptedOutputModes: ["image/png"] })
    expect((await rpc("SendMessage", bad)).error.data[0].metadata.supported).toBe("text/markdown")
    const msg = send("!literal", "shared", { acceptedOutputModes: ["Text/Markdown; charset=utf-8"] })
    msg.message.parts.push({ text: "more" })
    const first = (await rpc("SendMessage", msg)).result.task
    expect(first.status.state).toBe("TASK_STATE_COMPLETED")
    expect(first.artifacts[0].parts[0].text).toBe("reply !literal\nmore")
    expect(first.history[1].role).toBe("ROLE_AGENT")
    for (const method of ["GetTask", "CancelTask", "SubscribeToTask"]) {
      expect((await rpc(method, { id: first.id }, "second-mock")).error.code).toBe(-32001)
    }
    const resume = { message: { ...msg.message, taskId: first.id } }
    expect((await rpc("SendMessage", resume, "second-mock")).error.code).toBe(-32001)
    expect((await rpc("SendMessage", resume)).error.code).toBe(-32004)
    expect((await rpc("SendMessage", { message: { ...resume.message, contextId: "wrong" } })).error.code).toBe(-32602)
    expect((await rpc("ListTasks", {}, "second-mock")).result.totalSize).toBe(0)
    await rpc("SendMessage", send("bob", "shared"), "second-mock")
    const again = (await rpc("SendMessage", send("alice", "shared", { historyLength: 1 }))).result.task
    expect(again.history).toHaveLength(1)
    expect(inputs).toEqual([["!literal\nmore"], ["bob"], ["!literal\nmore", "alice"]])
    expect((await rpc("SendMessage", send("over"))).error.data[0].reason).toBe("CONTEXT_LIMIT_REACHED")
    const page = (await rpc("ListTasks", { pageSize: 1, historyLength: 0 })).result
    expect(page.totalSize).toBe(2)
    expect(page.tasks[0].artifacts).toBeUndefined()
    expect(page.tasks[0].history).toBeUndefined()
    const next = (await rpc("ListTasks", { pageToken: page.nextPageToken, includeArtifacts: true })).result
    expect(next.tasks[0].id).not.toBe(page.tasks[0].id)
    expect(next.tasks[0].artifacts).toHaveLength(1)
    const failed = (await rpc("SendMessage", send("fail", "shared"))).result.task
    expect(failed.status.state).toBe("TASK_STATE_FAILED")
    expect(failed.status.message.parts[0].text).toContain("fixture rejected prompt")
    expect((await rpc("ListTasks", { status: "TASK_STATE_FAILED", statusTimestampAfter: failed.status.timestamp })).result.totalSize).toBe(1)
  })
}, 30_000)

test("A2A streams before completion, queues one context, runs others, survives disconnect, resubscribes and cancels", async () => {
  await fixture({}, async ({ rpc, post, inputs, release }) => {
    const live = frames(await post("SendStreamingMessage", send("pause", "chat")))
    const first = (await live.next()).value.task
    expect(first.status.state).toBe("TASK_STATE_SUBMITTED")
    expect((await live.next()).value.statusUpdate.status.state).toBe("TASK_STATE_WORKING")
    expect((await live.next()).value.artifactUpdate.artifact.parts[0].text).toBe("reply ")
    await live.return(undefined)
    const queued = (await rpc("SendMessage", send("skip", "chat", { returnImmediately: true }))).result.task
    expect(queued.status.state).toBe("TASK_STATE_SUBMITTED")
    expect((await rpc("CancelTask", { id: queued.id })).result.status.state).toBe("TASK_STATE_CANCELED")
    expect((await rpc("CancelTask", { id: queued.id })).error.code).toBe(-32002)
    expect((await rpc("SendMessage", send("parallel", "other"))).result.task.status.state).toBe("TASK_STATE_COMPLETED")
    const next = (await rpc("SendMessage", send("next", "chat", { returnImmediately: true }))).result.task
    const pending = frames(await post("SubscribeToTask", { id: next.id }))
    expect((await pending.next()).value.task.status.state).toBe("TASK_STATE_SUBMITTED")
    const watching = frames(await post("SubscribeToTask", { id: first.id }))
    expect((await watching.next()).value.task.artifacts[0].parts[0].text).toBe("reply ")
    const canceled = (await rpc("CancelTask", { id: first.id })).result
    expect(canceled.status.state).toBe("TASK_STATE_CANCELED")
    release()
    const tail = await Array.fromAsync(watching)
    expect(tail.at(-1).statusUpdate.status.state).toBe("TASK_STATE_CANCELED")
    expect(tail.at(-2).artifactUpdate).toMatchObject({ append: false, lastChunk: true })
    const events = await Array.fromAsync(pending)
    expect(events.at(-1).statusUpdate.status.state).toBe("TASK_STATE_COMPLETED")
    expect(events.at(-2).artifactUpdate.artifact.parts[0].text).toBe("reply next")
    expect((await rpc("SubscribeToTask", { id: first.id })).error.code).toBe(-32004)
    expect(inputs.flat()).not.toContain("skip")
  })
}, 30_000)

test("A2A reports daemon loss and removes its token", async () => {
  await fixture({ mint: true }, async ({ stopDaemon, file, exited }) => {
    await stopDaemon()
    expect(await exited).toBe(1)
    expect(existsSync(file)).toBeFalse()
  })
}, 30_000)

test("A2A rejects invalid clients and flags before spawning a daemon", async () => {
  const { root, ws, env } = environment()
  try {
    const clients = join(root, "clients.json")
    writeFileSync(clients, JSON.stringify({ a: token, b: token }))
    for (const flags of [["--a2a-clients", clients], ["--a2a-port", "65536"], ["--a2a-max-contexts", "0"], ["--resume"]]) {
      const p = Bun.spawn([cliBinary, "--mode", "a2a", ...flags], { cwd: ws, env, stderr: "pipe" })
      expect(await p.exited).toBe(1)
      expect(await new Response(p.stderr).text()).not.toContain(token)
    }
    expect(existsSync(env.PYLON_SOCK)).toBeFalse()
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
}, 10_000)
