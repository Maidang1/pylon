import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

async function until(predicate: () => boolean, label: string) {
  for (let i = 0; i < 400; i++) {
    if (predicate()) return
    await Bun.sleep(25)
  }
  throw Error(`Timed out waiting for ${label}`)
}

function cli(f: Fixture, cwd: string, ...args: string[]) {
  const run = Bun.spawnSync([cliBinary, "send", ...args, "--json"], {
    cwd, env: { ...process.env, PYLON_HOME: f.home, PYLON_SOCK: join(f.home, "../daemon.sock") },
  })
  return { code: run.exitCode, err: run.stderr.toString(), out: run.stdout.toString() }
}

function mail(f: Fixture, id: string): Array<{ id: string, message: string, wake?: string }> {
  const path = join(f.home, "session-artifacts", id, "inbox.json")
  return existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : []
}

async function cell(f: Fixture, code: string) {
  const end = await f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")
  expect(end.payload.error || end.payload.ok).toBe(true)
  return String(end.payload.stdout).trim()
}

async function attachIdle(f: Fixture, session_id: string) {
  for (let i = 0; i < 100; i++) {
    if (!(await f.snapshot("session.attach", { session_id })).payload.busy) return
    await Bun.sleep(30)
  }
  throw Error(`${session_id} remained busy`)
}

test("an explicit external address wakes a saved root, once, without executing the message as code", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "recv-root" })
    await f.request("session.rename", { title: "Review desk" }, "session.renamed")
    await f.restart("SIGKILL")
    await f.snapshot("session.create", { session_id: "writer-root" })
    await f.request("session.rename", { title: "Planner" }, "session.renamed")
    const result = JSON.parse(await cell(f, `import json
assert await rlm.agents() == []
[peer] = await rlm.agents(include_external=True)
assert peer == {"id":"session:recv-root", "session_id":"recv-root", "name":"Review desk", "relationship":"external", "loaded":False}, peer
receipt = await rlm.send(peer["id"], "  !open('forbidden','w').close()  ")
print(json.dumps(receipt))`))
    expect(result).toMatchObject({ session_id: "recv-root", sender_session_id: "writer-root", delivery: "inbox", delivery_mode: "steer", delivery_status: "delivered" })
    expect(result.id).toBeTruthy()
    await until(() => mail(f, "recv-root").some(m => m.id === result.id && !m.wake), "model accepted inbox notice")
    expect(f.modelInputs).toHaveLength(1)
    expect(f.modelInputs[0]!.at(-1)?.content).toContain("rlm.inbox.read()")
    expect(JSON.stringify(f.modelInputs)).not.toContain("forbidden")
    expect(existsSync(join(f.ws, "forbidden"))).toBe(false)
    await f.restart()
    await f.snapshot("session.attach", { session_id: "recv-root" })
    await cell(f, `assert (await rlm.inbox.count())["count"] == 1
assert await rlm.inbox.read(sender="wrong") == []
assert await rlm.inbox.read(inbox_class="other") == []
[item] = await rlm.inbox.read(sender="writer-root", inbox_class="agent-message")
assert item["sender"] == "Planner" and item["sender_kind"] == "external", item
assert item["id"] == "${result.id}" and item["message"] == "!open('forbidden','w').close()", item
assert await rlm.inbox() == []`)
    expect(f.modelInputs).toHaveLength(1)
  })
}, 30_000)

test("CLI --from resolves a live sender, excludes other workspaces, and does not impersonate unknown agents", async () => {
  await withSessionDaemon(async f => {
    const make = async (session_id: string, title: string) => {
      await f.snapshot("session.create", { session_id })
      await f.request("session.rename", { title }, "session.renamed")
    }
    await make("in-a", "duplicate")
    await make("in-b", "duplicate")
    await make("hidden", "hidden")
    await f.request("session.archive", { session_id: "hidden" }, "session.archive_changed")
    await make("remote", "Peer")
    await f.restart()
    await make("source", "Planner")
    const send = (from: string, target: string) => cli(f, f.ws, "--from", from, target, "test")
    expect(send("remote", "source").err).toContain("UnknownActiveSession")
    expect(send("Planner", "duplicate").err).toContain("AmbiguousSession")
    expect(send("Planner", "source").err).toContain("CannotMessageSelf")
    expect(send("Planner", "hidden").err).toContain("SessionArchived")
    expect(send("Planner", "*").err).toContain("BroadcastNotSupported")
    const other = join(f.ws, "elsewhere")
    mkdirSync(other)
    expect(cli(f, other, "--from", "source", "remote", "test").err).toContain("UnknownActiveSession")
    const fromOther = await f.request("rlm.send", { from: "absent", target: "remote", message: "bad" }, "error")
    expect(fromOther.payload.message).toContain("UnknownActiveSession")
    expect(mail(f, "remote")).toEqual([])
    const sent = cli(f, f.ws, "--from=Planner", "Peer", "--follow-up", "--message", "hello peer")
    expect(sent.err || sent.code).toBe(0)
    expect(JSON.parse(sent.out)).toMatchObject({ session_id: "remote", delivery_mode: "follow_up", sender_session_id: "source" })
    await until(() => mail(f, "remote").some(m => !m.wake), "CLI wake")
    await attachIdle(f, "remote")
    expect(JSON.parse(await cell(f, "import json; print(json.dumps(await rlm.inbox()))"))).toEqual([{ sender_session_id: "source", message: "hello peer" }])
  })
}, 30_000)

test("busy agent mail survives a hard restart, coalesces per lane, and drains in arrival order", async () => {
  const entered = Promise.withResolvers<void>()
  const release = Promise.withResolvers<void>()
  const notices: string[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: { content?: string }[] }
      const last = input.at(-1)?.content ?? ""
      if (last === "busy") {
        entered.resolve()
        await release.promise
      } else notices.push(last)
      const events = [
        { type: "response.output_text.delta", delta: "ack" },
        { type: "response.completed", response: { usage: { input_tokens: 1, output_tokens: 2 } } },
      ]
      return new Response(events.map(e => `data: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } })
    },
  })
  try {
    await withSessionDaemon(async f => {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await f.snapshot("session.create", { session_id: "origin" })
      await f.snapshot("session.create", { session_id: "busy-root" })
      await f.request("prompt.submit", { text: "busy" }, "turn.accepted")
      await entered.promise
      for (const message of ["one", "two"]) {
        const res = await f.request("rlm.send", { from: "origin", target: "busy-root", message, delivery_mode: "follow_up" }, "rlm.sent")
        expect(res.payload.delivery_status).toBe("queued")
      }
      expect(mail(f, "busy-root").map(m => m.message)).toEqual(["one", "two"])
      expect(notices).toEqual([])
      await f.restart("SIGKILL")
      release.resolve()
      await until(() => mail(f, "busy-root").filter(m => !m.wake).length === 2, "recovered notice")
      expect(notices).toHaveLength(1)
      expect(notices[0]).toContain("2 new")
      await f.restart("SIGKILL")
      await f.snapshot("session.attach", { session_id: "busy-root" })
      await cell(f, `items = await rlm.inbox.read()
assert [m["message"] for m in items] == ["one", "two"], items
assert (await rlm.inbox.count())["count"] == 0`)
      expect(notices).toHaveLength(1)
    })
  } finally {
    release.resolve()
    await mock.stop(true)
  }
}, 35_000)

test("an owner can wake a completed child after restart with its original scope, handle and transcript", async () => {
  await withSessionDaemon(async f => {
    const session_id = "child-owner"
    await f.snapshot("session.create", { session_id })
    const child = JSON.parse(await cell(f, `import json
print(json.dumps(await rlm.spawn("initial audit", name="auditor", background=False, owned_paths=["src"], model="review-model")))`))
    expect(child.status).toBe("done")
    await f.restart("SIGKILL")
    await f.snapshot("session.create", { session_id: "outsider" })
    const denied = await f.request("prompt.submit", { text: `!await rlm.send("${child.id}", "foreign")` }, "ptc.exec_end")
    expect(denied.payload.error).toContain("UnknownTask")
    await f.snapshot("session.attach", { session_id })
    const latest = JSON.parse(await cell(f, `import json
assert await rlm.collect() == []
sent = await rlm.send("child:auditor", "check the header")
assert sent == {"delivery":"queued", "session_id":"${child.session_id}"}, sent
result = await rlm.wait("${child.id}")
print(json.dumps(result))`))
    expect(latest).toMatchObject({ id: child.id, session_id: child.session_id, status: "done", owned_paths: ["src"] })
    expect(latest.result).toContain("check the header")
    expect(f.modelInputs.at(-1)?.filter(row => row.role === "user").map(row => row.content)).toEqual([
      "initial audit", "[Agent message from child-owner]\ncheck the header",
    ])
    const tree = await f.request("session.attach", { session_id }, "rlm.tree_update")
    expect(tree.payload.nodes).toHaveLength(1)
    expect(tree.payload.nodes[0]).toMatchObject({ id: child.id, session_id: child.session_id, model: "review-model" })
  })
}, 30_000)
