import { expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"

type RequestLog = { path: string; headers: Headers; body?: Record<string, any> }
const fixtureKey = "fixture-cloud-only"
const fixtureToken = "vertex-local-only"
const sse = (...items: object[]) => new Response(items.map(item => "data: " + JSON.stringify(item) + "\n\n").join(""),
  { headers: { "content-type": "text/event-stream" } })

async function fixture(options: Record<string, string> = {}) {
  const root = mkdtempSync("/tmp/pylon-cloud-")
  const home = join(root, "home"), cwd = join(root, "work"), socket = join(root, "s")
  mkdirSync(home)
  mkdirSync(cwd)
  // No test should ever invoke a developer's real gcloud.
  writeFileSync(join(root, "gcloud"), '#!/bin/sh\n[ "$*" = "auth print-access-token" ] || exit 3\n' +
    'if [ -f "$HOME/revoked" ]; then echo "private-error" >&2; exit 4; fi\nprintf "fake-gcloud-only\\n"\n', { mode: 0o700 })
  const requests: RequestLog[] = []
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const url = new URL(req.url)
      const body = req.method === "POST" ? await req.json() as Record<string, any> : undefined
      requests.push({ path: url.pathname + url.search, headers: req.headers, body })
      if (req.method === "GET") {
        if (url.pathname.startsWith("/vertex/")) return Response.json({ publisherModels: [
          { name: "publishers/google/models/gemini-local" },
          { name: "publishers/google/models/embed", supportedGenerationMethods: ["embedContent"] },
        ] })
        if (url.pathname.startsWith("/proxy/")) return Response.json({ models: [{ name: "models/gemini-local" }] })
        return Response.json({ data: [{ id: "logical" }] })
      }
      if (url.pathname.startsWith("/reject/")) return new Response("Invalid credential " + req.headers.get("api-key"), { status: 401 })
      if (url.pathname.endsWith(":streamGenerateContent")) {
        return sse({ candidates: [{ content: { role: "model", parts: [{ text: "Vertex reply" }] }, finishReason: "STOP" }],
          usageMetadata: { promptTokenCount: 11, candidatesTokenCount: 2 } })
      }
      return sse({ type: "response.output_text.delta", delta: "Azure reply" },
        { type: "response.completed", response: { output: [], usage: { input_tokens: 9, output_tokens: 2 } } })
    },
  })
  const origin = server.url.origin
  const env = {
    PATH: root + ":" + process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: socket,
    PYLON_DAEMON_BIN: process.env.PYLON_DAEMON_BIN ?? join(dirname(cliBinary), "pylond"),
    PYLON_PYTHON_SCRIPT: process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
    OPENAI_BASE_URL: origin + "/plain", GEMINI_BASE_URL: origin + "/plain", PYTHONDONTWRITEBYTECODE: "1",
    AZURE_OPENAI_DEPLOYMENT_NAME_MAP: "other=no, logical = deployment-west", ...options,
  }
  const azure = { provider: "responses", transport: "azure", model: "logical" }
  const vertex = { provider: "google", transport: "vertex", model: "gemini-local" }
  writeFileSync(join(home, "providers.json"), JSON.stringify({
    azure: { ...azure, base_url: origin + "/az/openai/", azure_api_version: "preview" },
    explicit: { provider: "responses", model: "logical", base_url: origin + "/explicit/openai/v1?api-version=2025-04-01-preview" },
    plain: { provider: "responses", model: "logical", base_url: origin + "/plain" },
    reject: { ...azure, base_url: origin + "/reject" },
    vertex: { ...vertex, base_url: origin + "/vertex", project: "example-42", location: "us-central1" },
    proxy: { ...vertex, base_url: origin + "/proxy/v1beta1/" },
    badVersion: { ...azure, base_url: origin, azure_api_version: "v1&token=other" },
    badQuery: { provider: "responses", base_url: origin + "?api-version=v1&other=value" },
    badProject: { ...vertex, base_url: origin, project: "p/other", location: "global" },
    wrong: { ...azure, provider: "google", base_url: origin },
  }))
  const clean = (out: string) => expect(out).not.toMatch(/fixture-cloud-only|vertex-local-only|fake-gcloud-only|private-error/)
  async function run(args: string[], input?: string, success = true) {
    const proc = Bun.spawn([cliBinary, ...args], {
      cwd, env, stdin: input === undefined ? "ignore" : new Blob([input]), stdout: "pipe", stderr: "pipe", timeout: 20_000,
    })
    const [stdout, stderr, status] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
    clean(stdout + stderr)
    expect(status === 0, stdout + stderr).toBe(success)
    return stdout + stderr
  }
  async function listInPty(profile: string) {
    let output = ""
    const proc = Bun.spawn([cliBinary, "--provider", profile, "model", "list", "--json"], {
      env: { ...env, TERM: "xterm-256color" }, cwd, timeout: 20_000,
      terminal: { cols: 110, rows: 26, data(_term, bytes) { output += new TextDecoder().decode(bytes) } },
    })
    try {
      const status = await proc.exited
      clean(output)
      expect(status, output).toBe(0)
      return JSON.parse(output.trim())
    } finally { proc.terminal?.close() }
  }
  const login = (id: string) => run(["login", id, "--api-key-stdin"], fixtureKey + "\n")
  async function close() {
    try {
      if (existsSync(socket + ".pid")) await run(["shutdown", "--force", "--json"])
    } finally {
      await server.stop(true)
      rmSync(root, { recursive: true, force: true })
    }
  }
  return { root, home, requests, run, login, listInPty, close }
}

test("Azure Responses uses the deployment in the body, versioned URLs, API-key auth and native PTY discovery", async () => {
  const f = await fixture({ AZURE_OPENAI_API_KEY: fixtureKey })
  try {
    await f.run(["login", "azure"])
    expect(await f.listInPty("azure")).toEqual(["logical"])
    expect(await f.run(["--provider", "azure", "exec", "hello"])).toContain("Azure reply")
    await f.login("explicit")
    expect(await f.run(["--provider", "explicit", "exec", "hello"])).toContain("Azure reply")
    await f.login("plain")
    await f.run(["--provider", "plain", "exec", "hello"])
    expect(f.requests.map(r => r.path)).toEqual([
      "/az/openai/models?api-version=preview", "/az/openai/responses?api-version=preview",
      "/explicit/openai/v1/responses?api-version=2025-04-01-preview", "/plain/responses",
    ])
    for (const r of f.requests.slice(0, 3)) {
      expect(r.headers.get("api-key")).toBe(fixtureKey)
      expect(r.headers.has("authorization")).toBe(false)
      if (r.body) expect(r.body).toMatchObject({ model: "deployment-west", stream: true, store: false })
    }
    expect(f.requests.at(-1)?.body?.model).toBe("logical")
    expect(f.requests.at(-1)?.headers.get("authorization")).toBe("Bearer " + fixtureKey)
    expect(f.requests.at(-1)?.headers.has("api-key")).toBe(false)
  } finally { await f.close() }
}, 55_000)

test("Vertex project inference and publisher discovery share the saved key, custom gateways use a live OAuth token", async () => {
  const f = await fixture({ GOOGLE_OAUTH_ACCESS_TOKEN: fixtureToken, GOOGLE_CLOUD_API_KEY: "<authenticated>" })
  try {
    await f.login("vertex")
    expect(await f.listInPty("vertex")).toEqual(["gemini-local"])
    expect(await f.run(["--provider", "vertex", "exec", "hello"])).toContain("Vertex reply")
    await f.run(["login", "proxy"])
    expect(await f.listInPty("proxy")).toEqual(["gemini-local"])
    expect(await f.run(["--provider", "proxy", "exec", "hello"])).toContain("Vertex reply")
    expect(f.requests.map(r => r.path)).toEqual([
      "/vertex/v1/publishers/google/models",
      "/vertex/v1/projects/example-42/locations/us-central1/publishers/google/models/gemini-local:streamGenerateContent?alt=sse",
      "/proxy/v1beta1/models", "/proxy/v1beta1/models/gemini-local:streamGenerateContent?alt=sse",
    ])
    for (const r of f.requests.slice(0, 2)) {
      expect(r.headers.get("x-goog-api-key")).toBe(fixtureKey)
      expect(r.headers.has("authorization")).toBe(false)
    }
    for (const r of f.requests.slice(2)) {
      expect(r.headers.get("authorization")).toBe("Bearer " + fixtureToken)
      expect(r.headers.has("x-goog-api-key")).toBe(false)
    }
    expect(f.requests[1]?.body?.contents.at(-1).parts[0].text).toContain("hello")
    expect(readFileSync(join(f.home, "provider-auth.json"), "utf8")).not.toContain(fixtureToken)
  } finally { await f.close() }
}, 45_000)

test("Vertex resolves gcloud at request time and does not persist or reuse an unavailable token", async () => {
  const f = await fixture()
  try {
    await f.run(["login", "proxy"])
    expect(await f.listInPty("proxy")).toEqual(["gemini-local"])
    expect(f.requests[0]?.headers.get("authorization")).toBe("Bearer fake-gcloud-only")
    expect(readFileSync(join(f.home, "provider-auth.json"), "utf8")).not.toContain("fake-gcloud-only")
    writeFileSync(join(f.root, "revoked"), "")
    expect(await f.run(["--provider", "proxy", "model", "list"], undefined, false)).toContain("VertexTokenUnavailable")
    expect(f.requests).toHaveLength(1)
  } finally { await f.close() }
}, 30_000)

test("cloud profiles reject mixed protocols, injected query fields and project paths, and redact HTTP errors", async () => {
  const f = await fixture()
  try {
    for (const id of ["badVersion", "badQuery", "badProject", "wrong"])
      await f.run(["login", id, "--api-key-stdin"], fixtureKey, false)
    expect(f.requests).toHaveLength(0)
    await f.login("reject")
    expect(await f.run(["--provider", "reject", "exec", "hello"], undefined, false)).toContain("HTTP 401")
    expect(f.requests.map(r => r.path)).toEqual(["/reject/responses?api-version=v1"])
  } finally { await f.close() }
}, 35_000)
