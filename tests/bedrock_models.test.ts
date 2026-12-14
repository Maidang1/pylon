import { expect, test } from "bun:test"
import { createHash, createHmac } from "node:crypto"
import { mkdirSync, mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"

const root = resolve(import.meta.dir, "..")
const access = "fixture-access"
const secret = "fixture-secret"
const token = "fixture-session"
const region = "eu-west-2"
const prefix = "/team%20one/bedrock"
type Call = { url: URL, method: string, headers: Headers, body: string }
type Result = { request_id: string, models?: string[], reasoning_levels?: object, error?: string }

async function fixture(reply: (call: Call, index: number) => Response, bearer = "") {
  const dir = mkdtempSync(join(tmpdir(), "pylon-bedrock-list-"))
  const home = join(dir, "home")
  const workspace = join(dir, "workspace")
  const socketPath = join(dir, "sock")
  mkdirSync(home)
  mkdirSync(workspace)
  const calls: Call[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const call = { url: new URL(req.url), method: req.method, headers: new Headers(req.headers), body: await req.text() }
      calls.push(call)
      return reply(call, calls.length)
    },
  })
  const base = mock.url.origin + prefix
  const daemonBin = process.env.PYLON_DAEMON_BIN ?? join(root, "zig/zig-out/bin/pylond")
  const daemon = Bun.spawn([
    daemonBin, "--socket", socketPath, "--home", home, "--workspace", workspace,
    "--python-script", join(root, "python/ptc_worker/runtime.py"),
  ], {
    env: {
      HOME: dir, PYLON_HOME: home, PATH: process.env.PATH,
      AWS_ENDPOINT_URL_BEDROCK_RUNTIME: base + "/", AWS_DEFAULT_REGION: region,
      AWS_ACCESS_KEY_ID: access, AWS_SECRET_ACCESS_KEY: secret, AWS_SESSION_TOKEN: token,
      AWS_BEARER_TOKEN_BEDROCK: bearer,
    },
    stdout: "ignore", stderr: "inherit",
  })
  const events: unknown[] = []
  const client = new DaemonClient({ daemonBin, socketPath, homeDir: home, workspace, onEvent: event => events.push(event) })
  let request = 0
  const list = async (draft: { base_url?: string, api_key?: string } = {}) => {
    const request_id = "bedrock-" + ++request
    const result = client.waitForEvent<Result>(ev => ev.type === "config.models.result" && ev.payload.request_id === request_id)
    client.send("config.models.list", { provider: "bedrock", request_id, ...draft })
    return (await result).payload
  }
  const close = async () => {
    client.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    mock.stop(true)
    rmSync(dir, { recursive: true, force: true })
  }
  try { await client.connect() } catch (err) { await close(); throw err }
  return { base, list, calls, events, close }
}

// Recompute the signature from the actual wire request, independently of Zig.
function expectedSignature({ url, method, body, headers }: Call) {
  const hash = (text: string) => createHash("sha256").update(text).digest("hex")
  const date = headers.get("x-amz-date")!
  const names = ["host", "x-amz-date", "x-amz-security-token"]
  const canonical = [
    method, url.pathname.split("/").map(encodeURIComponent).join("/"), "",
    names.map(name => name + ":" + headers.get(name) + "\n").join(""), names.join(";"), hash(body),
  ].join("\n")
  const scope = [date.slice(0, 8), region, "bedrock", "aws4_request"]
  const toSign = ["AWS4-HMAC-SHA256", date, scope.join("/"), hash(canonical)].join("\n")
  let key: Buffer = Buffer.from("AWS4" + secret)
  for (const part of scope) key = createHmac("sha256", key).update(part).digest()
  const signature = createHmac("sha256", key).update(toSign).digest("hex")
  return "AWS4-HMAC-SHA256 Credential=" + access + "/" + scope.join("/") +
    ", SignedHeaders=" + names.join(";") + ", Signature=" + signature
}

test("Bedrock directory signs a bodyless ListFoundationModels GET and returns text streaming IDs", async () => {
  const f = await fixture(() => Response.json({ modelSummaries: [
    { modelId: "amazon.nova-lite-v1:0", modelName: "Nova", inputModalities: ["TEXT", "IMAGE"], outputModalities: ["TEXT"], responseStreamingSupported: true },
    { modelId: "embedding", outputModalities: ["EMBEDDING"] },
    { modelId: "batch", responseStreamingSupported: false },
    { modelId: "vendor.model-v2:1" }, { modelId: "amazon.nova-lite-v1:0" },
  ] }))
  try {
    const result = await f.list()
    expect(result.error).toBeFalsy()
    expect(result.models).toEqual(["amazon.nova-lite-v1:0", "vendor.model-v2:1"])
    expect(result.reasoning_levels).toEqual({})
    expect(f.calls).toHaveLength(1)
    const call = f.calls[0]!
    expect(call.method).toBe("GET")
    expect(call.url.href).toBe(f.base + "/foundation-models")
    expect(call.body).toBe("")
    expect(call.headers.get("accept")).toBe("application/json")
    expect(call.headers.get("content-type")).toBeNull()
    expect(call.headers.get("x-amz-date")).toMatch(/^\d{8}T\d{6}Z$/)
    expect(call.headers.get("x-amz-security-token")).toBe(token)
    expect(call.headers.get("authorization")).toBe(expectedSignature(call))
    call.headers.forEach(value => expect(value).not.toContain(secret))
    for (const value of [access, secret, token]) expect(JSON.stringify(f.events)).not.toContain(value)
  } finally { await f.close() }
}, 20_000)

test("Bedrock directory scopes daemon credentials to the exact base and accepts a draft bearer", async () => {
  const f = await fixture(() => Response.json({ modelSummaries: [] }))
  try {
    const draft = f.base + "/draft"
    expect((await f.list({ base_url: draft })).error).toContain("credentials")
    expect(f.calls).toHaveLength(0)
    expect((await f.list({ base_url: draft, api_key: "draft-key" })).models).toEqual([])
    expect(f.calls[0]!.url.href).toBe(draft + "/foundation-models")
    expect(f.calls[0]!.headers.get("authorization")).toBe("Bearer draft-key")
    expect(f.calls[0]!.headers.has("x-amz-security-token")).toBe(false)
    expect((await f.list({ base_url: f.base + "/" })).models).toEqual([])
    expect(f.calls[1]!.headers.get("authorization")).toBe(expectedSignature(f.calls[1]!))
  } finally { await f.close() }
}, 20_000)

test("Bedrock directory prefers the configured bearer and never follows redirects or echoes failures", async () => {
  const f = await fixture(({ url }, index) => {
    if (index === 1) return Response.redirect(new URL("/leak", url))
    if (index === 2) return Response.json({ message: "denied fixture-bearer " + token }, { status: 403 })
    return Response.json({ data: [{ id: "not-a-bedrock-response" }] })
  }, "fixture-bearer")
  try {
    expect((await f.list()).error).toContain("HTTP")
    expect(f.calls).toHaveLength(1)
    expect((await f.list()).error).toContain("bedrock:ListFoundationModels")
    expect((await f.list()).error).toContain("invalid model list")
    expect((await f.list({ base_url: f.base + "/draft" })).error).toContain("credentials")
    expect(f.calls).toHaveLength(3)
    for (const call of f.calls) {
      expect(call.url.href).toBe(f.base + "/foundation-models")
      expect(call.headers.get("authorization")).toBe("Bearer fixture-bearer")
      expect(call.headers.get("accept")).toBe("application/json")
      expect(call.headers.has("x-amz-date")).toBe(false)
      expect(call.headers.has("x-amz-security-token")).toBe(false)
    }
    for (const value of [access, secret, token, "fixture-bearer"]) expect(JSON.stringify(f.events)).not.toContain(value)
  } finally { await f.close() }
}, 20_000)
