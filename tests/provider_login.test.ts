import { expect, test } from "bun:test"
import { createHash } from "node:crypto"
import { Terminal } from "@xterm/headless"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"

function fixture() {
  const root = mkdtempSync("/tmp/pylon-provider-test-")
  const home = join(root, "home")
  const ws = join(root, "ws")
  mkdirSync(home)
  mkdirSync(ws)
  const file = join(home, "provider-auth.json")
  const env = {
    PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: join(root, "test.sock"),
    PYLON_DAEMON_BIN: process.env.PYLON_DAEMON_BIN ?? resolve(cliBinary, "../pylond"),
    PYLON_PYTHON_SCRIPT: process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
  }
  const calls: { path: string, auth: string | null, model?: string, key?: string | null }[] = []
  const forms: Record<string, string>[] = []
  let polls = 0
  let deny = false
  let invalid = false
  let challenge = ""
  let origin = ""
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname
      if (path === "/.well-known/oauth-authorization-server") return Response.json({
        issuer: origin, token_endpoint: origin + "/token", device_authorization_endpoint: origin + "/device", authorization_endpoint: origin + "/authorize",
      })
      if (path === "/device" || path === "/token") {
        const body = Object.fromEntries(new URLSearchParams(await req.text()))
        forms.push(body)
        if (body.client_id !== "pylon-fixture") return Response.json({ error: "invalid_client" }, { status: 401 })
        if (path === "/device") return Response.json({ user_code: "TEST-ABCD", device_code: "sensitive-device", verification_uri: origin + "/verify", expires_in: 30, interval: 1 })
        if (deny) return Response.json({ error: "access_denied", error_description: "private details" }, { status: 400 })
        if (body.grant_type === "refresh_token") {
          if (invalid || !["refresh-one", "refresh-two"].includes(body.refresh_token!)) return Response.json({ error: "invalid_grant" }, { status: 400 })
          return Response.json({ access_token: "fresh-access", refresh_token: "refresh-two", expires_in: 3600 })
        }
        if (body.grant_type === "authorization_code") {
          if (body.code !== "temporary-code" || createHash("sha256").update(body.code_verifier!).digest("base64url") !== challenge) return new Response(null, { status: 400 })
        } else if (polls++ === 0) return Response.json({ error: "authorization_pending" }, { status: 400 })
        return Response.json({ access_token: "first-access", refresh_token: "refresh-one", token_type: "Bearer", expires_in: 3600 })
      }
      const auth = req.headers.get("authorization")
      if (path === "/v1/models") {
        calls.push({ path, auth })
        return Response.json({ data: [{ id: "local-provider" }] })
      }
      const body = await req.json() as { model: string }
      calls.push({ path, model: body.model, auth, key: req.headers.get("x-api-key") })
      if (path === "/v1/messages") return Response.json({ error: { message: "fixture anthropic rejection" } }, { status: 400 })
      const events = [{ type: "response.output_text.delta", delta: "local reply" }, { type: "response.completed", response: { usage: { input_tokens: 3, output_tokens: 1 } } }]
      return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "Content-Type": "text/event-stream" } })
    },
  })
  origin = server.url.origin
  const local = { base_url: origin + "/v1", model: "local-model", provider: "responses" }
  const profile = { ...local, client_id: "pylon-fixture", issuer: origin, scope: "read offline_access" }
  const config = JSON.stringify({ ...local, api_key: "config-secret" })
  writeFileSync(join(home, "config.json"), config)
  writeFileSync(join(home, "providers.json"), JSON.stringify({
    team: profile, second: { ...local, model: "second-model" }, messages: { ...profile, provider: "anthropic" },
    unsafe: { ...local, base_url: "http://not-loopback.invalid/v1" },
  }))
  function start(args: string[], input?: string) {
    return Bun.spawn([cliBinary, ...args], { cwd: ws, env, stdin: input === undefined ? "ignore" : new Blob([input]), stdout: "pipe", stderr: "pipe", timeout: 24_000 })
  }
  async function run(args: string[], code = 0, input?: string) {
    const proc = start(args, input)
    const [out, err, status] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
    expect(status, out + err).toBe(code)
    for (const secret of ["config-secret", "first-access", "fresh-access", "refresh-one", "refresh-two", "sensitive-device", "private details"]) {
      expect(out + err).not.toContain(secret)
    }
    return { out, err }
  }
  async function browser(id: string) {
    const proc = start(["login", id, "--oauth", "--json"])
    try {
      const reader = proc.stderr.getReader()
      let text = ""
      while (!text.includes("\n")) {
        const chunk = await reader.read()
        if (chunk.done) throw Error(text)
        text += new TextDecoder().decode(chunk.value)
      }
      const url = new URL(text.trim().slice(5))
      expect(url.origin).toBe(origin)
      expect(url.searchParams.get("code_challenge_method")).toBe("S256")
      challenge = url.searchParams.get("code_challenge")!
      const redirect = new URL(url.searchParams.get("redirect_uri")!)
      expect(redirect.hostname).toBe("127.0.0.1")
      redirect.searchParams.set("code", "temporary-code")
      redirect.searchParams.set("state", "wrong")
      expect((await fetch(redirect)).status).toBe(400)
      redirect.searchParams.set("state", url.searchParams.get("state")!)
      expect((await fetch(redirect)).status).toBe(200)
      expect(await proc.exited).toBe(0)
      expect(await new Response(proc.stdout).json()).toEqual({ action: "login", id })
    } finally {
      if (proc.exitCode === null) proc.kill()
    }
  }
  function expire() {
    const state = JSON.parse(readFileSync(file, "utf8"))
    state.credentials.team.grant.expires = 1
    writeFileSync(file, JSON.stringify(state))
  }
  async function close() {
    try {
      if (existsSync(env.PYLON_SOCK + ".pid")) await run(["shutdown", "--force", "--json"])
      expect(readFileSync(join(home, "config.json"), "utf8")).toBe(config)
    } finally {
      server.stop(true)
      rmSync(root, { recursive: true, force: true })
    }
  }
  return { file, env, ws, run, browser, expire, close, calls, forms, deny: () => { deny = true }, invalid: () => { invalid = true } }
}

test("native /login supports cancel, local credential status, logout and the API Config panel", async () => {
  const f = fixture()
  const screen = new Terminal({ cols: 138, rows: 42, allowProposedApi: true })
  const decoder = new TextDecoder()
  const proc = Bun.spawn([cliBinary], {
    cwd: f.ws, env: { ...f.env, TERM: "xterm-256color", COLORTERM: "truecolor" },
    terminal: { cols: 138, rows: 42, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
  })
  const tty = proc.terminal!
  const frame = () => Array.from({ length: screen.rows }, (_, i) =>
    screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
  async function shown(text: string) {
    const start = Date.now()
    while (!frame().includes(text)) {
      if (proc.exitCode != null || Date.now() - start > 8000) throw Error("Expected " + text + "\n" + frame().split("\n").map(line => line.trimEnd()).filter(Boolean).join("\n"))
      await Bun.sleep(20)
    }
  }
  async function submit(command: string) {
    tty.write("\x1b[200~" + command + "\x1b[201~")
    await shown("› " + command)
    tty.write("\r")
  }
  try {
    await shown("local-model")
    await submit("/login team device")
    await shown("TEST-ABCD")
    await submit("/login cancel")
    await shown("Provider login cancelled")
    expect(existsSync(f.file)).toBeFalse()
    await submit("/login team device")
    await shown("Provider team saved and selected")
    await submit("/login status")
    await shown("stored oauth")
    expect(frame()).not.toContain("first-access")
    await submit("/logout team")
    await shown("Removed local credential for team")
    expect(readFileSync(f.file, "utf8")).not.toContain("refresh-one")
    await submit("/login")
    await shown("API Config")
  } finally {
    if (proc.exitCode === null) proc.kill()
    await proc.exited
    tty.close()
    screen.dispose()
    await f.close()
  }
}, 32_000)

test("device login discovers endpoints, polls, refreshes for a live daemon, then logs out", async () => {
  const f = fixture()
  try {
    const initial = JSON.parse((await f.run(["auth", "status", "--json"])).out)
    expect(initial).toContainEqual(expect.objectContaining({ id: "team", device: true, status: "unconfigured" }))
    expect(initial).toContainEqual(expect.objectContaining({ id: "responses", source: "config" }))
    expect(existsSync(f.env.PYLON_SOCK)).toBeFalse()
    const result = await f.run(["login", "team", "--device", "--json"])
    expect(result.err).toContain("TEST-ABCD")
    expect(f.forms[0]?.scope).toBe("read offline_access")
    expect(f.forms[1]?.grant_type).toBe("urn:ietf:params:oauth:grant-type:device_code")
    expect(f.forms[2]?.device_code).toBe("sensitive-device")
    expect(statSync(f.file).mode & 0o777).toBe(0o600)
    expect(JSON.parse((await f.run(["model", "list", "--json"])).out)).toEqual(["local-provider"])
    expect(f.calls.at(-1)?.auth).toBe("Bearer first-access")
    f.expire()
    expect(JSON.parse((await f.run(["auth", "status", "team", "--json"])).out)[0].status).toBe("expired")
    expect((await f.run(["exec", "hello"])).out).toContain("local reply")
    expect(f.forms.at(-1)?.refresh_token).toBe("refresh-one")
    expect(f.calls.at(-1)).toMatchObject({ path: "/v1/responses", auth: "Bearer fresh-access", model: "local-model" })
    await f.run(["auth", "refresh"])
    expect(f.forms.at(-1)?.refresh_token).toBe("refresh-two")
    f.invalid()
    f.expire()
    const before = f.calls.length
    const failure = await f.run(["exec", "should fail"], 1)
    expect(failure.out + failure.err).toContain("InvalidGrant")
    expect(f.calls).toHaveLength(before)
    await f.run(["logout", "--json"])
    expect(readFileSync(f.file, "utf8")).not.toContain("refresh-two")
    await f.run(["exec", "use API config"])
    expect(f.calls.at(-1)?.auth).toBe("Bearer config-secret")
    await f.run(["logout", "team"], 1)
  } finally { await f.close() }
}, 45_000)

test("browser login verifies state and PKCE, provider selection stays scoped to the requested launch", async () => {
  const f = fixture()
  try {
    await f.browser("team")
    await f.run(["login", "second", "--api-key-stdin"], 0, "local-key\n")
    await f.run(["--provider", "team", "--model", "override", "exec", "one"])
    expect(f.calls.at(-1)).toMatchObject({ model: "override", auth: "Bearer first-access" })
    await f.run(["exec", "two"])
    expect(f.calls.at(-1)).toMatchObject({ model: "second-model", auth: "Bearer local-key" })
    await f.run(["auth", "use", "team"])
    await f.run(["--api-key", "launch-value", "exec", "three"])
    expect(f.calls.at(-1)?.auth).toBe("Bearer launch-value")
    await f.run(["auth", "use", "config"])
    await f.run(["exec", "four"])
    expect(f.calls.at(-1)?.auth).toBe("Bearer config-secret")
    await f.browser("messages")
    await f.run(["exec", "native"], 1)
    expect(f.calls.at(-1)).toMatchObject({ path: "/v1/messages", auth: "Bearer first-access", key: null })
  } finally { await f.close() }
}, 45_000)

test("denied device authorization and invalid input do not create a grant or start a daemon", async () => {
  const f = fixture()
  try {
    f.deny()
    expect((await f.run(["login", "team", "--device"], 1)).err).toContain("OAuthDenied")
    for (const args of [["login", "second", "--oauth"], ["login", "second", "--api-key-stdin"], ["login", "unsafe", "--api-key-stdin"], ["auth", "use", "unknown"]]) {
      await f.run(args, 1, args[1] === "unsafe" ? "x" : "")
    }
    expect(existsSync(f.file)).toBeFalse()
    expect(existsSync(f.env.PYLON_SOCK)).toBeFalse()
  } finally { await f.close() }
}, 15_000)
