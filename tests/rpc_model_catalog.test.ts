import { expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"

type Frame = Record<string, any>
const savedKey = crypto.randomUUID()
const openCatalog = { type: "get_model_catalog", id: "catalog" }
const request = { ...openCatalog, waitForRefresh: true }

async function fixture(run: (f: ReturnType<typeof setup>) => Promise<void>) {
  const f = setup()
  try { await run(f) } finally { await f.close() }
}

function setup() {
  const root = mkdtempSync("/tmp/pylon-rpc-catalog-")
  const home = join(root, "home")
  const ws = join(root, "ws")
  mkdirSync(home)
  mkdirSync(ws)
  const env = {
    HOME: root, PATH: process.env.PATH, PYLON_HOME: home, PYLON_SOCK: join(root, "pylond.sock"),
    PYLON_DAEMON_BIN: process.env.PYLON_DAEMON_BIN ?? resolve(cliBinary, "../pylond"),
    PYLON_PYTHON_SCRIPT: resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
  }
  const calls: { path: string, authorization: string | null, key: string | null }[] = []
  const control = { hold: null as Promise<void> | null, deny: false }
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname
      calls.push({ path, authorization: req.headers.get("authorization"), key: req.headers.get("x-goog-api-key") })
      if (control.hold) await control.hold
      if (control.deny) return new Response("denied", { status: 403 })
      if (path === "/v1/models") return Response.json({ data: [
        { id: "z-live", reasoning_levels: ["none", "medium", "high"] },
        { id: "shared/model", reasoning: false }, { id: "z-live" }, { id: "" },
      ] })
      if (path === "/google/models") return Response.json({ models: [
        { name: "models/shared/model", supportedGenerationMethods: ["generateContent"] },
        { name: "models/research-only", supportedGenerationMethods: ["generateContent"] },
        { name: "models/embed", supportedGenerationMethods: ["embedContent"] },
      ] })
      return Response.json({ error: "do not echo catalog-profile-secret" }, { status: 403 })
    },
  })
  const origin = server.url.origin
  function save(name: string, obj: Frame) {
    writeFileSync(join(home, name), JSON.stringify(obj))
  }
  save("config.json", {
    provider: "responses", model: "shared/model", base_url: origin + "/v1", api_key: savedKey,
    model_prices: { responses: { "z-live": { input: 2, output: 9, cache_read: 0.2, cache_write: 3, base_url: origin + "/v1" } } },
  })
  save("provider-auth.json", { credentials: {
    research: { provider: "google", type: "api_key", base_url: origin + "/google", model: "shared/model", grant: { access: "catalog-profile-secret" } },
  } })
  save("models.json", { providers: {
    responses: { apiKey: "catalog-metadata-secret", models: [
      { id: "shared/model", name: "Local alias", input: ["text", "image"], contextWindow: 64000, maxTokens: 4096,
        headers: { Authorization: "catalog-header-secret" }, baseUrl: origin + "/ignore?token=catalog-query-secret" },
      { id: "a-local", thinkingLevelMap: { low: "low", high: null }, cost: { input: 1, output: 2, cacheRead: 0.1, cacheWrite: 0.5 } },
    ] },
    research: { baseUrl: origin + "/not-used", models: [{ id: "shared/model", name: "Research alias", input: ["text", "image", "video"] }] },
    anthropic: { models: [{ id: "claude-sonnet-4-6" }] },
  } })
  async function rpc(commands: Frame[], args: string[] = [], daemon = true) {
    const proc = Bun.spawn([cliBinary, "rpc", "--prime", ...(daemon ? ["--daemon"] : []), ...args], {
      cwd: ws, env, stdin: "pipe", stdout: "pipe", stderr: "pipe", timeout: 20_000,
    })
    const stdout = new Response(proc.stdout).text()
    const stderr = new Response(proc.stderr).text()
    for (const cmd of commands) proc.stdin.write(JSON.stringify(cmd) + "\n")
    await proc.stdin.end()
    const [exit, out, err] = await Promise.all([proc.exited, stdout, stderr])
    expect(exit, err).toBe(0)
    expect(out + err).not.toContain(savedKey)
    expect(out + err).not.toMatch(/catalog-(profile|launch|metadata|header|query)-secret/)
    return out.trim().split("\n").map(line => JSON.parse(line) as Frame).filter(f => f.type === "response")
  }
  async function close() {
    if (existsSync(env.PYLON_SOCK + ".pid")) {
      const stop = Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env, stdout: "ignore", stderr: "ignore" })
      await stop.exited
    }
    server.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
  return { rpc, calls, origin, save, close, control, ws, env }
}

test("Prime daemon catalog merges live models and public metadata with provider-qualified identity", async () => {
  await fixture(async ({ rpc, calls, origin }) => {
    const [state, result, wrong, after] = await rpc([
      { type: "get_state", id: "before" },
      { type: "command", protocol: { name: "prime-agent.daemon", version: 7 }, id: "outer", command: request },
      { ...request, activeSessionId: "different" },
      { type: "get_state", id: "after" },
    ])
    expect(result).toMatchObject({ type: "response", command: request.type, id: "outer", success: true })
    expect(wrong?.success).toBe(false)
    expect(after?.data.sessionId).toBe(state?.data.sessionId)
    expect(after?.data.model).toEqual(state?.data.model)
    const { models, configuredProviders } = result!.data
    expect(configuredProviders).toEqual(["research", "responses"])
    expect(models.map((m: Frame) => [m.provider, m.id])).toEqual([
      ["anthropic", "claude-sonnet-4-6"], ["research", "shared/model"],
      ["responses", "a-local"], ["responses", "shared/model"], ["responses", "z-live"],
    ])
    expect(models[0].cost).toMatchObject({ input: 3, output: 15 })
    expect(models[1]).toMatchObject({ name: "Research alias", api: "google-generative-ai", baseUrl: origin + "/google", input: ["text", "image", "video"] })
    expect(models[2]).toMatchObject({ thinkingLevelMap: { low: "low", high: null }, cost: { input: 1, output: 2, cacheRead: 0.1, cacheWrite: 0.5 } })
    expect(models[3]).toMatchObject({ name: "Local alias", api: "openai-responses", baseUrl: origin + "/v1", input: ["text", "image"],
      reasoning: false, contextWindow: 64000, maxTokens: 4096, maxTokensExplicit: true })
    expect(models[3]).not.toHaveProperty("headers")
    expect(models[4]).toMatchObject({ name: "z-live", reasoning: true, thinkingLevelMap: { off: "none", low: null, medium: "medium", high: "high" },
      input: ["text"], contextWindow: 128000, maxTokens: 16384, cost: { input: 2, output: 9, cacheRead: 0.2, cacheWrite: 3 } })
    expect(calls).toEqual([{ path: "/v1/models", authorization: "Bearer " + savedKey, key: null }])
  })
}, 30_000)

test("Prime daemon catalog uses the selected profile and scopes overrides to the current endpoint", async () => {
  await fixture(async ({ rpc, calls }) => {
    const [profile] = await rpc([request], ["--provider", "research"])
    expect(profile?.success).toBe(true)
    expect(profile?.data.models.some((m: Frame) => m.id === "embed")).toBe(false)
    const [launched] = await rpc([{ ...request, provider: "research", api_key: "ignored", base_url: "http://127.0.0.1:1" }], ["--api-key", "catalog-launch-secret"])
    expect(launched?.success).toBe(true)
    expect(calls).toEqual([
      { path: "/google/models", key: "catalog-profile-secret", authorization: null },
      { path: "/v1/models", key: null, authorization: "Bearer catalog-launch-secret" },
    ])
  })
}, 30_000)

test("Prime daemon offline model catalog stays local and ordinary Prime stdio stays separate", async () => {
  await fixture(async ({ rpc, calls, save, origin }) => {
    save("config.json", { provider: "responses", model: "manual", base_url: origin + "/v1?key=catalog-query-secret" })
    const [offline] = await rpc([openCatalog], ["--offline"])
    expect(offline?.success).toBe(true)
    expect(offline?.data.configuredProviders).toEqual(["research"])
    expect(offline?.data.models.find((m: Frame) => m.id === "manual")).toMatchObject({ provider: "responses", baseUrl: origin + "/v1" })
    expect((await rpc([request], [], false))[0]?.success).toBe(false)
    expect(calls).toHaveLength(0)
  })
}, 30_000)

test("Prime picker opens during discovery, refreshes all configured profiles once and keeps good data on failure", async () => {
  await fixture(async ({ ws, env, calls, control, save, origin }) => {
    const gate = Promise.withResolvers<void>()
    control.hold = gate.promise
    const proc = Bun.spawn([cliBinary, "rpc", "--prime", "--daemon", "--api-key", "catalog-launch-secret"], {
      cwd: ws, env, stdin: "pipe", stdout: "pipe", stderr: "pipe", timeout: 20_000,
    })
    const stderr = new Response(proc.stderr).text()
    const reader = proc.stdout.pipeThrough(new TextDecoderStream()).getReader()
    let buffer = ""
    const send = (cmd: Frame) => {
      proc.stdin.write(JSON.stringify(cmd) + "\n")
      proc.stdin.flush()
    }
    const next = async (): Promise<Frame> => {
      while (!buffer.includes("\n")) {
        const chunk = await reader.read()
        if (chunk.done) throw new Error("unexpected EOF: " + await stderr)
        buffer += chunk.value
      }
      const end = buffer.indexOf("\n")
      const line = buffer.slice(0, end)
      buffer = buffer.slice(end + 1)
      expect(line).not.toMatch(/catalog-(profile|launch|metadata|header|query)-secret/)
      return JSON.parse(line)
    }
    const ids = (frame: Frame) => frame.data.models.map((m: Frame) => m.id)
    try {
      send(openCatalog)
      send(openCatalog)
      send({ type: "get_state", id: "ping" })
      expect(ids(await next())).not.toContain("z-live")
      expect(ids(await next())).toContain("a-local")
      expect(await next()).toMatchObject({ id: "ping", success: true })
      gate.resolve()
      expect(await next()).toEqual({ type: "model_catalog_changed" })
      send(openCatalog)
      const fresh = ids(await next())
      expect(fresh).toContain("z-live")
      expect(fresh).toContain("research-only")
      expect(calls.sort((a, b) => a.path.localeCompare(b.path))).toEqual([
        { path: "/google/models", key: "catalog-profile-secret", authorization: null },
        { path: "/v1/models", key: null, authorization: "Bearer catalog-launch-secret" },
      ])
      control.deny = true
      send({ ...openCatalog, refresh: true })
      expect(ids(await next())).toEqual(fresh)
      // A synchronous lookup has its own request ID, even with a refresh in flight.
      send(request)
      expect(await next()).toMatchObject({ id: request.id, success: false })
      send(openCatalog)
      expect(ids(await next())).toEqual(fresh)
      expect(calls).toHaveLength(5)
      save("provider-auth.json", { credentials: {} })
      send(openCatalog)
      const revoked = await next()
      expect(revoked.data.configuredProviders).toEqual(["responses"])
      expect(ids(revoked)).not.toContain("research-only")
    } finally {
      gate.resolve()
      await proc.stdin.end()
      await proc.exited
    }
  })
}, 30_000)

test("Prime daemon reports a denied live catalog without reflecting the provider response", async () => {
  await fixture(async ({ rpc, calls, save, origin }) => {
    save("config.json", { model: "manual", base_url: origin + "/denied", api_key: savedKey })
    const [failed, alive] = await rpc([request, { type: "get_state", id: "state" }])
    expect(failed).toMatchObject({ command: request.type, id: request.id, success: false })
    expect(failed?.error).toContain("HTTP")
    expect(alive?.success).toBe(true)
    expect(calls.map(c => c.path)).toEqual(["/denied/models"])
  })
}, 30_000)
