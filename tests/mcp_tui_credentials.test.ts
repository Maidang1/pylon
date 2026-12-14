import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { createHash } from "node:crypto"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"

// Exercise the native terminal and daemon, with a loopback MCP peer and no model.
test("/mcp masks, verifies, replaces and confirms removal of a local credential", () => exercise("token"), 30_000)
test("/mcp discovers offline services and runs explicit cancellable loopback OAuth", () => exercise("oauth"), 30_000)

async function exercise(mode: "token" | "oauth") {
  const root = realpathSync(mkdtempSync("/tmp/pylon-mcp-pty-"))
  const home = join(root, "home"), ws = join(root, "work"), socket = join(root, "daemon.sock")
  mkdirSync(home)
  mkdirSync(ws)
  const secret = "fixture-only-" + crypto.randomUUID()
  let modelRequests = 0, authorized = false
  let probes = 0, verifier = "", audience = "", callback = ""
  let mismatchedResource = false
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(request) {
      const { pathname, origin } = new URL(request.url)
      if (pathname === "/meta") return Response.json({ resource: origin + (mismatchedResource ? "/other" : "/mcp"), authorization_servers: [origin] })
      if (pathname === "/.well-known/oauth-authorization-server") return Response.json({
        issuer: origin, token_endpoint: origin + "/token", registration_endpoint: origin + "/register",
        authorization_endpoint: origin + "/authorize", code_challenge_methods_supported: ["S256"],
      })
      if (pathname === "/register") {
        callback = (await request.json() as {redirect_uris: string[]}).redirect_uris[0]!
        return Response.json({ client_id: "local-client" })
      }
      if (pathname === "/token") {
        const params = new URLSearchParams(await request.text())
        verifier = params.get("code_verifier")!
        audience = params.get("resource")!
        return Response.json({ token_type: "Bearer", access_token: secret, expires_in: 3600 })
      }
      if (pathname !== "/mcp") {
        modelRequests++
        return new Response(null, { status: 403 })
      }
      if (request.method === "DELETE") return new Response(null, { status: 204 })
      const header = request.headers.get("authorization")
      if (!header) {
        probes++
        return new Response(null, { status: 401, headers: { "WWW-Authenticate": 'Bearer resource_metadata="' + origin + '/meta"' } })
      }
      // A rejected peer can echo its request. Neither logs nor the UI may repeat it.
      if (header !== "Bearer " + secret) return new Response(header, { status: 401 })
      const call = await request.json() as { method: string, id: number }
      if (call.method === "notifications/initialized") return new Response(null, { status: 202 })
      if (call.method === "tools/list") authorized = true
      const result = call.method === "initialize"
        ? { protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "local", version: "1" } }
        : { tools: [{ name: "ping", inputSchema: { type: "object" } }] }
      return Response.json({ jsonrpc: "2.0", id: call.id, result })
    },
  })
  const config = join(home, "config.json")
  const original = JSON.stringify({ model: "mcp-pty-fixture", base_url: mock.url.origin + "/v1",
    mcpServers: { docs: { url: mock.url.origin + (mode === "oauth" ? "/mcp" : "/mcp?private=hidden"), oauth: true } } })
  writeFileSync(config, original)
  writeFileSync(join(home, "mcp-services.json"), JSON.stringify({ version: 1, entries: [
    { server: "docs", label: "Not the registered docs" },
    { server: "local", label: "Local catalog entry", aliases: ["alias-match"], category: "Examples", url: mock.url.origin + "/unused" },
  ] }))
  const bin = resolve(import.meta.dir, "../zig/zig-out/bin")
  const daemonBin = process.env.PYLON_DAEMON_BIN ?? join(bin, "pylond")
  const tuiBin = process.env.PYLON_TUI_BIN ?? join(bin, "pylon-tui")
  const python = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
  const env = { HOME: root, PATH: process.env.PATH, PYLON_HOME: home, PYLON_SOCK: socket,
    PYLON_CLI_PATH: process.env.PYLON_CLI_BINARY ?? resolve(tuiBin, "../pylon-agent"),
    PYLON_PRIVATE_DAEMON: "1", PYLON_DAEMON_BIN: daemonBin, PYLON_PYTHON_SCRIPT: python, TERM: "xterm-256color" }
  const daemon = Bun.spawn([daemonBin, "--socket", socket, "--home", home, "--workspace", ws, "--python-script", python],
    { cwd: ws, env, stdout: "ignore", stderr: "pipe" })
  const stderr = new Response(daemon.stderr).text()
  const screen = new Terminal({ cols: 106, rows: 32, allowProposedApi: true })
  const decoder = new TextDecoder()
  let output = ""
  const proc = Bun.spawn([tuiBin], { cwd: ws, env, terminal: {
    cols: screen.cols, rows: screen.rows,
    data(_tty, bytes) {
      const chunk = decoder.decode(bytes, { stream: true })
      output += chunk
      screen.write(chunk)
    },
  } })
  const tty = proc.terminal!
  const paste = (value: string) => tty.write("\x1b[200~" + value + "\x1b[201~")
  const frame = () => Array.from({ length: screen.rows }, (_, i) =>
    screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
  const shown = async (label: string) => {
    const start = Date.now()
    while (!frame().includes(label)) {
      if (proc.exitCode != null || daemon.exitCode != null || Date.now() - start > 7000) {
        const safeFrame = frame().includes("OAuth login ·") ? "[OAuth login panel]" : frame().replaceAll(secret, "[masked]")
        throw Error("Waiting for " + label + "\n" + safeFrame)
      }
      await Bun.sleep(15)
    }
  }
  const folder = join(home, "mcp-oauth")
  const grants = () => existsSync(folder) ? readdirSync(folder).filter(file => file.endsWith(".json")) : []
  async function installToken() {
    tty.write("\r")
    await shown("Paste token for docs")
    paste(secret)
    await shown("••••••••")
    tty.write("\x1b")
    await shown("MCP Servers")
    expect(grants()).toHaveLength(0)
    tty.write("p")
    await shown("Paste token for docs")
    paste(secret + "-rejected")
    tty.write("\r")
    await shown("verification pending (http-unauthorized)")
    expect(grants()).toHaveLength(1)
    tty.write("p")
    await shown("Paste token for docs")
    paste(secret + "-discard")
    await shown("••••••••")
    tty.write("\x15")
    await shown("Type or paste a token")
    paste("  " + secret + "\n")
    tty.write("\r")
    await shown("Connected docs · 1 tool")
  }
  async function oauthLogin() {
    tty.write("c")
    await shown("MCP discovery · 5 services")
    await shown("Linear")
    expect(frame()).not.toContain("Not the registered docs")
    tty.write("\x1b[6~")
    await shown("Slack")
    await shown("Notion")
    paste("ALIAS-match examples")
    await shown("MCP discovery · 1 service")
    await shown("Local catalog entry")
    tty.write("\r")
    await shown("pylon-agent mcp add local")
    tty.write("\x1b")
    await shown("MCP Servers")
    writeFileSync(join(home, "mcp-services.json"), "{")
    tty.write("c")
    await shown("Catalog unavailable")
    await shown("Registered server")
    tty.write("\r")
    await shown("MCP Servers")
    tty.write("l")
    await shown("Start OAuth login for docs?")
    tty.write("\r")
    paste("y")
    tty.write("n")
    await shown("MCP Servers")
    expect(probes).toBe(0)
    tty.write("l")
    await shown("Start OAuth login for docs?")
    writeFileSync(config, original.replace("/mcp", "/changed"))
    tty.write("y")
    await shown("User registration changed")
    expect(probes).toBe(0)
    writeFileSync(config, original)
    mismatchedResource = true
    tty.write("ly")
    await shown("OAuth resource or issuer mismatch")
    expect(grants()).toHaveLength(0)
    expect(callback).toBe("")
    mismatchedResource = false
    tty.write("ly")
    await shown("copy login URL")
    expect(probes).toBe(2)
    tty.write("\x1b")
    await shown("OAuth login cancelled.")
    expect(grants()).toHaveLength(0)
    expect(new URL(callback).hostname).toBe("127.0.0.1")
    await expect(fetch(callback)).rejects.toThrow()
    tty.write("ly")
    await shown("copy login URL")
    const login = frame().replace(/\s+/g, "").split(mock.url.origin + "/authorize?")[1]!.split("ccopyloginURL")[0]!
    const query = new URLSearchParams(login)
    expect(query.get("redirect_uri")).toBe(callback)
    expect(query.get("code_challenge_method")).toBe("S256")
    expect(new URL(callback).hostname).toBe("127.0.0.1")
    const redirect = new URL(callback)
    redirect.search = new URLSearchParams({ state: query.get("state")!, code: "local-code" }).toString()
    expect((await fetch(redirect, { redirect: "error" })).status).toBe(200)
    await shown("Authorized docs")
    await shown("1/1 ready")
    expect(query.get("code_challenge")).toBe(createHash("sha256").update(verifier).digest("base64url"))
    expect(audience).toBe(mock.url.origin + "/mcp")
  }
  try {
    await shown("mcp-pty-fixture")
    paste("/mcp")
    await shown("› /mcp")
    tty.write("\r")
    await shown("Enter/p paste token")
    if (mode === "oauth") await oauthLogin()
    else await installToken()
    tty.write("t")
    await shown("Tools on docs")
    await shown("ping")
    expect(authorized).toBe(true)
    const grant = join(folder, grants()[0]!)
    expect(statSync(grant).mode & 0o777).toBe(0o600)
    const saved = JSON.parse(readFileSync(grant, "utf8"))
    expect(saved.access === secret).toBe(true)
    if (mode === "token") expect(saved.verified && saved.is_static).toBe(true)
    else expect(saved.url).toBe(mock.url.origin + "/mcp")
    tty.write("d")
    await shown("Remove local credential for docs?")
    tty.write("\r")
    paste("y")
    tty.write("n")
    await shown("MCP Servers")
    expect(existsSync(grant)).toBe(true)
    tty.write("d")
    await shown("Remove local credential for docs?")
    tty.write("y")
    await shown("Removed local credential for docs")
    expect(grants()).toHaveLength(0)
    tty.write("d")
    await shown("Remove local credential for docs?")
    tty.write("y")
    await shown("No saved credential for docs")
    expect(readFileSync(config, "utf8")).toBe(original)
    expect(modelRequests).toBe(0)
    expect(output.includes(secret)).toBe(false)
    expect(output.includes("private=hidden")).toBe(false)
    for (const path of readdirSync(home, { recursive: true, encoding: "utf8" })) {
      const file = join(home, path)
      if (statSync(file).isFile()) expect(readFileSync(file).includes(secret)).toBe(false)
    }
  } finally {
    if (proc.exitCode == null) proc.kill()
    await proc.exited
    tty.close()
    screen.dispose()
    if (daemon.exitCode == null) daemon.kill("SIGTERM")
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
  expect((await stderr).includes(secret)).toBe(false)
}
