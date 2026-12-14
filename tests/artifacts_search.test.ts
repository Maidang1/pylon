import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const script = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")

test("native websearch and private artifacts require host permission, scoped credentials and real service acknowledgements", async () => {
  const root = mkdtempSync("/tmp/pylon-artifacts-search-")
  const home = join(root, "home")
  const workspace = join(root, "project")
  const socketPath = join(root, "socket")
  mkdirSync(home)
  mkdirSync(join(workspace, "bundle"), { recursive: true })
  writeFileSync(join(workspace, "bundle/report.txt"), "fixture report")
  writeFileSync(join(workspace, "bundle/.env"), "excluded-secret-material")
  writeFileSync(join(workspace, "chart.html"), "<h1>replacement</h1>")
  const ledger: { path: string; method: string; query: string | null; key: string | null; auth: string | null; data: string }[] = []
  const events: DaemonEnvelope[] = []
  const approvals: string[] = []
  let target = ""
  let visibility = true
  let rejectCommit = false
  const secret = "private-test-artifact-credential"
  const searchKey = "private-test-search-credential"
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const url = new URL(req.url)
    const path = url.pathname
    const key = req.headers.get("x-api-key")
    const auth = req.headers.get("authorization")
    const data = await req.text()
    ledger.push({ path, method: req.method, key, auth, query: url.searchParams.get("query"), data })
    if (path.startsWith("/search/")) {
      if (auth || key !== searchKey) return new Response("do not echo " + searchKey, { status: 401 })
      if (path === "/search/redirect") return Response.redirect(new URL("/leaked", req.url).href, 307)
      if (path === "/search/eco") return Response.json({ results: { web: [
        { title: "Eco title", url: "https://result.invalid/eco", description: "Eco description" },
        { title: "second title" },
      ] } })
      return Response.json({
        knowledgeGraph: { title: "Fixture", attributes: { color: "blue" } },
        organic: [{ title: "First", link: "https://result.invalid/first", snippet: "Fixture snippet" }, { title: "Second" }],
        peopleAlsoAsk: [{ question: "When?", snippet: "Today" }],
      })
    }
    if (auth !== "Bearer " + secret || key) return new Response("denied", { status: 403 })
    if (path === "/hub/api/whoami-v2") return Response.json({ name: "demo", orgs: [{ name: "team" }] })
    if (path === "/hub/api/spaces") return Response.json([
      { id: "team/public", sdk: "static", private: false }, { id: "team/tool", sdk: "docker", private: true },
      { id: "other/a", sdk: "static", private: true }, { id: "team/first", sdk: "static", private: true, likes: 2 },
      { id: "team/second", sdk: "static", private: true },
    ])
    if (path === "/hub/api/repos/create") {
      const body = JSON.parse(data)
      if (!body.private || body.sdk !== "static" || body.type !== "space") return new Response("bad", { status: 400 })
      target = body.organization + "/" + body.name
      return Response.json({ url: url.origin + "/hub/spaces/" + target })
    }
    if (path === "/hub/api/spaces/" + target) return Response.json({
      id: target, sdk: "static", private: visibility, sha: "old-sha", siblings: [{ rfilename: "report.txt" }, { rfilename: "index.html" }],
    })
    if (path === "/hub/api/spaces/" + target + "/commit/main") {
      if (rejectCommit) return new Response("do not echo " + secret, { status: 403 })
      return Response.json({ commitOid: "new-sha" })
    }
    if (path === "/hub/api/repos/delete" && req.method === "DELETE") return new Response(null, { status: 204 })
    return new Response("unexpected", { status: 404 })
  } })
  const base = server.url.origin
  const settings = {
    websearch: { provider: "serper", endpoint: base + "/search/serper", api_key: searchKey },
    artifact: { endpoint: base + "/hub", token: secret, namespace: "team" },
  }
  const save = () => writeFileSync(join(home, "config.json"), JSON.stringify(settings))
  mkdirSync(join(workspace, ".pylon"))
  writeFileSync(join(workspace, ".pylon/settings.json"), JSON.stringify(settings))
  const daemon = Bun.spawn([daemonBin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
    env: { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, OPENAI_API_KEY: "local-dummy", OPENAI_BASE_URL: base + "/unused" },
    stdout: "ignore", stderr: "inherit",
  })
  let reject = ""
  const client = new DaemonClient({ socketPath, homeDir: home, daemonBin, workspace, autoSpawn: false, onEvent(e) {
    events.push(e)
    if (e.type !== "approval.request") return
    approvals.push(e.payload.kind)
    client.resolveApproval(e.payload.call_id, reject === e.payload.kind ? "reject" : "allow")
  } })
  const run = async (code: string, ok = true) => {
    const result = client.waitForEvent(e => e.type === "ptc.exec_end", 15_000)
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
    client.submitPrompt("!" + code)
    const p = (await result).payload
    await idle
    if (p.ok !== ok) throw Error("Unexpected cell status " + JSON.stringify({ error: p.error, stdout: p.stdout }))
    return String(ok ? p.stdout : p.error)
  }
  const value = async (expr: string) => JSON.parse(await run("import json\nprint(json.dumps(await " + expr + "))"))
  const mode = async (name: "ask" | "plan" | "full_access") => {
    const applied = client.waitForEvent(e => e.type === "mode.changed" && e.payload.mode === name, 10_000)
    client.setMode(name)
    await applied
  }
  try {
    await client.connect()
    const created = client.waitForEvent(e => e.type === "session.snapshot")
    client.createSession("Services", "private-services")
    await created
    await mode("ask")
    expect(await run('await websearch("missing endpoint")', false)).toContain("websearch.endpoint")
    expect(await run('await artifact.list()', false)).toContain("artifact.endpoint")
    save()
    reject = "websearch"
    expect(await run('await websearch("declined")', false)).toContain("Rejected by user")
    reject = "artifact.publish"
    expect(await run('await artifact.publish("bundle")', false)).toContain("Rejected by user")
    expect(approvals).toContain("websearch")
    expect(approvals).toContain("artifact.publish")
    expect(ledger).toHaveLength(0)
    reject = ""
    const serper = await run('print(await websearch("bounded query", num_results=1))')
    expect(serper).toContain("Knowledge Graph: Fixture")
    expect(serper).toContain("URL: https://result.invalid/first")
    expect(serper).toContain("Q: When?")
    expect(serper).not.toContain("Second")
    expect(ledger[0]).toMatchObject({ path: "/search/serper", method: "POST", key: searchKey, auth: null })
    expect(JSON.parse(ledger[0]!.data)).toEqual({ q: "bounded query" })
    settings.websearch = { provider: "eco", endpoint: base + "/search/eco", api_key: searchKey }
    save()
    const eco = await run('print(await websearch("one + 二", num_results=1))')
    expect(eco).toContain("Eco description")
    expect(eco).not.toContain("second title")
    expect(ledger[1]).toMatchObject({ path: "/search/eco", method: "GET", query: "one + 二", key: searchKey, auth: null })
    settings.websearch.endpoint = base + "/search/redirect"
    save()
    expect(await run('await websearch("redirect")', false)).toContain("HTTP 307")
    expect(ledger).toHaveLength(3)
    await mode("full_access")
    expect(await value("artifact.whoami()")).toEqual({ ok: true, user: "demo", orgs: ["team"], default_namespace: "team" })
    const listing = await value("artifact.list(limit=1)")
    expect(listing.artifacts).toHaveLength(1)
    expect(listing.artifacts[0]).toMatchObject({ repo_id: "team/first", private: true })
    const before = ledger.length
    expect(await run('await artifact.publish("bundle/.env")', false)).toContain("Excluded")
    expect(await run('await artifact.publish("bundle", private=False)', false)).toContain("private")
    expect(await run('await artifact.delete("../unsafe")', false)).toContain("Invalid")
    expect(ledger).toHaveLength(before)
    const published = await value('artifact.publish("bundle", title="Team report")')
    expect(published.repo_id).toMatch(/^team\/team-report-[a-f0-9]{6}$/)
    expect(published).toMatchObject({ url: base + "/hub/spaces/" + target, provider: "hf-spaces", commit: "new-sha", private: true })
    const commit = () => ledger.at(-1)!.data.trim().split("\n").map(line => JSON.parse(line))
    expect(ledger.slice(before).map(row => row.method)).toEqual(["POST", "GET", "POST"])
    const files = Object.fromEntries(commit().slice(1).map(item => [item.value.path, Buffer.from(item.value.content, "base64").toString()]))
    expect(Object.keys(files).sort()).toEqual(["README.md", "index.html", "report.txt"])
    expect(files["report.txt"]).toBe("fixture report")
    expect(files["README.md"]).toContain("sdk: static")
    expect(files["index.html"]).toContain("report.txt")
    const update = 'artifact.publish("chart.html", update=True, slug="' + published.slug + '")'
    expect((await value(update)).repo_id).toBe(target)
    expect(commit()[0].value.parentCommit).toBe("old-sha")
    expect(commit()).toContainEqual({ key: "deletedFile", value: { path: "report.txt" } })
    const prior = ledger.length
    visibility = false
    expect(await run("await " + update, false)).toContain("verified private")
    expect(ledger).toHaveLength(prior + 1)
    expect(ledger.at(-1)!.method).toBe("GET")
    visibility = true
    rejectCommit = true
    expect(await run("await " + update, false)).toContain("Publication unconfirmed (Service returned HTTP 403)")
    expect(await value('artifact.delete("' + target + '")')).toEqual({ ok: true, deleted: target })
    expect(JSON.parse(ledger.at(-1)!.data)).toMatchObject({ type: "space", organization: "team", name: published.slug })
    expect(ledger.at(-1)!.method).toBe("DELETE")
    const serialized = JSON.stringify(events)
    for (const privateText of [secret, searchKey, "excluded-secret-material"]) expect(serialized).not.toContain(privateText)
    expect(ledger.some(item => item.path === "/leaked" || item.path.startsWith("/unused"))).toBe(false)
  } finally {
    client.close()
    daemon.kill()
    await daemon.exited
    server.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 90_000)
