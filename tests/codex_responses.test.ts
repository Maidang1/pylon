import { expect, test } from "bun:test"
import { createHash } from "node:crypto"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"

type Data = Record<string, any>
type Log = { path: string; headers: Headers; body: Data }
const clientId = "loopback-test-app"
const account = "local-account-one"
const nextAccount = "local-account-two"
function grant(accountId?: string) {
  const data = { "https://api.openai.com/auth": { chatgpt_account_id: accountId } }
  return "fixture." + Buffer.from(JSON.stringify(data)).toString("base64url") + ".local"
}
const sse = (...events: Data[]) => new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""),
  { headers: { "content-type": "text/event-stream" } })
const done = (text: string) => sse({ type: "response.done", response: {
  status: "completed", output: [{ type: "message", role: "assistant", content: [{ type: "output_text", text }] }],
  usage: { input_tokens: 10, output_tokens: 3 },
} })

function fixture(respond: (n: number) => Response) {
  const root = mkdtempSync("/tmp/pylon-cdx-")
  const home = join(root, "home"), cwd = join(root, "work"), socket = join(root, "s")
  mkdirSync(home)
  mkdirSync(cwd)
  const file = join(home, "provider-auth.json")
  const requests: Log[] = []
  const upgrades: Request[] = []
  let token = grant(account), challenge = "", exchanges = 0
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const url = new URL(req.url)
      if (url.pathname === "/token") {
        const body = new URLSearchParams(await req.text())
        if (body.get("client_id") !== clientId) return new Response(null, { status: 401 })
        if (body.get("grant_type") === "authorization_code") {
          const digest = createHash("sha256").update(body.get("code_verifier") ?? "").digest("base64url")
          if (body.get("code") !== "local-code" || digest !== challenge) return new Response(null, { status: 400 })
        } else if (body.get("grant_type") !== "refresh_token" || body.get("refresh_token") !== "local-refresh") {
          return new Response(null, { status: 400 })
        }
        exchanges++
        return Response.json({ access_token: token, refresh_token: "local-refresh", expires_in: 3600 })
      }
      // This fixture serves SSE only. Decline a WebSocket handshake
      // explicitly so the client can retry the original POST before output.
      if (req.method === "GET" && req.headers.get("upgrade")?.toLowerCase() === "websocket") {
        upgrades.push(req)
        return new Response(null, { status: 426 })
      }
      requests.push({ path: url.pathname + url.search, headers: req.headers, body: await req.json() as Data })
      return respond(requests.length)
    },
  })
  const origin = server.url.origin
  const env = {
    PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: socket,
    PYLON_DAEMON_BIN: process.env.PYLON_DAEMON_BIN ?? join(dirname(cliBinary), "pylond"),
    PYLON_PYTHON_SCRIPT: process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
    OPENAI_BASE_URL: origin + "/plain", PYTHONDONTWRITEBYTECODE: "1",
  }
  const profile = {
    provider: "responses", transport: "codex", model: "gpt-6.2-local", base_url: origin + "/backend-api/codex/responses/",
    client_id: clientId, scope: "local-test", authorization_endpoint: origin + "/authorize", token_endpoint: origin + "/token",
  }
  writeFileSync(join(home, "providers.json"), JSON.stringify({
    dedicated: profile, unregistered: { ...profile, client_id: null },
    ordinary: { ...profile, transport: undefined, base_url: origin + "/backend-api/codex" },
  }))
  function start(args: string[], input?: string) {
    return Bun.spawn([cliBinary, ...args], { cwd, env, stdin: input == null ? "ignore" : new Blob([input]),
      stdout: "pipe", stderr: "pipe", timeout: 25_000 })
  }
  function clean(text: string) {
    expect(text).not.toMatch(/fixture\.[\w-]+\.local|local-account-(one|two)|local-refresh/)
  }
  async function run(args: string[], success = true, input?: string) {
    const p = start(args, input)
    const [out, err, result] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited])
    clean(out + err)
    expect(result === 0, out + err).toBe(success)
    return out + err
  }
  async function login(success = true, id = "dedicated") {
    const proc = start(["login", id, "--oauth", "--json"])
    const reader = proc.stderr.getReader()
    let text = ""
    try {
      while (!text.includes("\n")) {
        const part = await reader.read()
        if (part.done) throw Error(text)
        text += new TextDecoder().decode(part.value)
      }
      const url = new URL(text.split("\n")[0]!.slice(5))
      expect(url.origin).toBe(origin)
      expect(url.searchParams.get("client_id")).toBe(clientId)
      expect(url.searchParams.get("scope")).toBe("local-test")
      expect(url.searchParams.get("code_challenge_method")).toBe("S256")
      challenge = url.searchParams.get("code_challenge")!
      const redirect = new URL(url.searchParams.get("redirect_uri")!)
      expect(redirect.hostname).toBe("127.0.0.1")
      redirect.searchParams.set("state", url.searchParams.get("state")!)
      redirect.searchParams.set("code", "local-code")
      expect((await fetch(redirect, { redirect: "error" })).status).toBe(200)
      while (true) {
        const part = await reader.read()
        if (part.done) break
        text += new TextDecoder().decode(part.value)
      }
      const err = text.slice(text.indexOf("\n") + 1)
      const [out, status] = await Promise.all([new Response(proc.stdout).text(), proc.exited])
      clean(out + err)
      expect(status === 0, out + err).toBe(success)
      return out + err
    } finally {
      if (proc.exitCode === null) proc.kill()
    }
  }
  async function close() {
    try {
      if (existsSync(socket + ".pid")) await run(["shutdown", "--force", "--json"])
    } finally {
      await server.stop(true)
      rmSync(root, { recursive: true, force: true })
    }
  }
  return { requests, upgrades, home, file, login, run, close, exchanges: () => exchanges, setToken: (t: string) => { token = t } }
}

test("registered Codex profile uses Pylon SSE headers, per-session cache identity and portable tool results across response.done", async () => {
  const f = fixture(n => {
    if (n === 1) return sse({ type: "response.done", response: { status: "completed", output: [
      { type: "function_call", id: "fc1", call_id: "calc", name: "python_repl", arguments: JSON.stringify({ code: "print(6 * 7)" }) },
    ] } })
    if (n === 2) return done("calculated")
    if (n === 3) return done("refreshed")
    return sse({ type: "response.output_text.delta", delta: "plain" }, { type: "response.completed", response: { output: [] } })
  })
  try {
    await f.login()
    expect(await f.run(["--provider", "dedicated", "--thinking", "high", "exec", "calculate"])).toContain("calculated")
    expect(f.requests).toHaveLength(2)
    expect(f.upgrades).toHaveLength(1)
    expect(new URL(f.upgrades[0]!.url).pathname).toBe("/backend-api/codex/responses")
    expect(f.upgrades[0]!.headers.get("chatgpt-account-id")).toBe(account)
    const sid = f.requests[0]!.headers.get("session_id")
    expect(sid).toBeTruthy()
    for (const { path, headers, body } of f.requests) {
      expect(path).toBe("/backend-api/codex/responses")
      expect(headers.get("authorization")).toBe("Bearer " + grant(account))
      expect(headers.get("chatgpt-account-id")).toBe(account)
      expect(headers.get("user-agent")).toBe("pylon")
      expect(headers.get("originator")).toBe("pylon")
      expect(headers.get("openai-beta")).toBe("responses=experimental")
      expect(headers.get("accept")).toBe("text/event-stream")
      expect(headers.get("session_id")).toBe(sid)
      expect(headers.get("x-client-request-id")).toBe(sid)
      expect(body).toMatchObject({ stream: true, store: false, text: { verbosity: "low" }, tool_choice: "auto",
        parallel_tool_calls: true, prompt_cache_key: sid, reasoning: { effort: "high", summary: "auto" },
        include: ["reasoning.encrypted_content"] })
      expect(body.instructions).toBeUndefined()
      expect(body.input[0]).toMatchObject({ role: "developer", content: [{ type: "input_text", text: expect.stringContaining("python_repl") }] })
    }
    expect(f.requests[1]!.body.input.at(-1)).toMatchObject({ type: "function_call_output", call_id: "calc", output: expect.stringContaining("42") })
    f.setToken(grant(nextAccount))
    await f.run(["auth", "refresh", "dedicated"])
    expect(await f.run(["--provider", "dedicated", "--model", "gpt-5.4", "exec", "next"])).toContain("refreshed")
    const next = f.requests[2]!
    expect(next.headers.get("chatgpt-account-id")).toBe(nextAccount)
    expect(next.headers.get("authorization")).toBe("Bearer " + grant(nextAccount))
    expect(next.body.instructions).toContain("python_repl")
    expect(next.body.input[0].role).toBe("user")
    await f.login(true, "ordinary")
    expect(await f.run(["--provider", "ordinary", "exec", "hello"])).toContain("plain")
    const plain = f.requests[3]!
    expect(plain.headers.get("authorization")).toBe(next.headers.get("authorization"))
    expect(plain.path).toBe(next.path)
    expect(plain.headers.has("chatgpt-account-id")).toBe(false)
    expect(plain.headers.has("originator")).toBe(false)
    expect(plain.body.prompt_cache_key).toBeUndefined()
    expect(plain.body.instructions).toContain("python_repl")
  } finally { await f.close() }
}, 60_000)

test("Codex requires registered OAuth, checks claims on login and refresh, and rejects launch-key substitution", async () => {
  const f = fixture(() => new Response("rejected " + account + " " + grant(account), { status: 401 }))
  try {
    await f.run(["login", "unregistered", "--oauth"], false)
    await f.run(["login", "dedicated", "--api-key-stdin"], false, "plain-key")
    expect(f.exchanges()).toBe(0)
    f.setToken(grant())
    expect(await f.login(false)).toContain("MissingCodexAccountId")
    expect(existsSync(f.file)).toBe(false)
    f.setToken(grant(account))
    await f.login()
    const state = readFileSync(f.file, "utf8")
    f.setToken(grant("bad\r\nheader"))
    expect(await f.run(["auth", "refresh", "dedicated"], false)).toContain("InvalidCodexAccountId")
    expect(readFileSync(f.file, "utf8")).toBe(state)
    await f.run(["--provider", "dedicated", "--api-key", "plain-key", "exec", "must not send"], false)
    expect(f.requests).toHaveLength(0)
    expect(await f.run(["--provider", "dedicated", "exec", "reject"], false)).toContain("HTTP 401")
    expect(f.requests).toHaveLength(1)
  } finally { await f.close() }
}, 45_000)

test("same-model failover applies Codex transport only on the explicitly authorized backup", async () => {
  const f = fixture(n => n === 1 ? new Response("busy", { status: 503 }) : done("backup answered"))
  try {
    await f.login()
    await f.run(["login", "ordinary", "--api-key-stdin"], true, "plain-key")
    writeFileSync(join(f.home, "config.json"), JSON.stringify({
      retry: { failover: { enabled: true, profiles: ["dedicated"], maxRetries: 0 } },
    }))
    expect(await f.run(["--provider", "ordinary", "exec", "hello"])).toContain("backup answered")
    expect(f.requests).toHaveLength(2)
    const primary = f.requests[0]!, backup = f.requests[1]!
    expect(primary.headers.has("chatgpt-account-id")).toBe(false)
    expect(primary.headers.get("authorization")).toBe("Bearer plain-key")
    expect(backup.path).toBe(primary.path)
    expect(backup.headers.get("chatgpt-account-id")).toBe(account)
    expect(backup.headers.get("authorization")).toBe("Bearer " + grant(account))
    expect(backup.body.prompt_cache_key).toBeTruthy()
    expect(backup.body.prompt_cache_key).toBe(backup.headers.get("session_id"))
    expect(backup.body.input[0].role).toBe("developer")
  } finally { await f.close() }
}, 45_000)

test("a Codex 429 body reset skips early retries and keeps account headers off the ordinary backup", async () => {
  const f = fixture(n => n === 1
    ? Response.json({ error: { type: "usage_limit_reached", resets_at: Math.floor(Date.now() / 1000) + 120 } },
      { status: 429, headers: { "retry-after": "0" } })
    : sse({ type: "response.output_text.delta", delta: "ordinary answer" }, { type: "response.completed", response: { output: [] } }))
  try {
    await f.run(["login", "ordinary", "--api-key-stdin"], true, "plain-key")
    await f.login()
    writeFileSync(join(f.home, "config.json"), JSON.stringify({
      retry: { failover: { enabled: true, profiles: ["ordinary"], maxRetries: 1, baseDelayMs: 0 } },
    }))
    expect(await f.run(["--provider", "dedicated", "exec", "hello"])).toContain("ordinary answer")
    expect(f.requests).toHaveLength(2)
    expect(f.requests[0]!.headers.get("chatgpt-account-id")).toBe(account)
    const backup = f.requests[1]!
    expect(backup.headers.get("authorization")).toBe("Bearer plain-key")
    expect(backup.headers.has("chatgpt-account-id")).toBe(false)
    expect(backup.headers.has("session_id")).toBe(false)
    expect(backup.body.prompt_cache_key).toBeUndefined()
    expect(backup.body.instructions).toContain("python_repl")
  } finally { await f.close() }
}, 45_000)
