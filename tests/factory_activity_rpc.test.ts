import { expect, test } from "bun:test"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const command = "factory_activity"
const prime = ["rpc", "--prime", "--daemon"]
function machine(home: string) {
  const dir = join(home, "machines", "rpc-check")
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, "machine.toml"), `format = 1
name = "rpc-check"
version = 1
description = "Factory RPC fixture"
[params]
topic = { type = "text", default = "parser" }
[states.review]
entry = true
agent = { prompt = "review.md" }
`)
  writeFileSync(join(dir, "review.md"), "Check {{topic}}")
  return dir
}

test("Factory library follows opt-in and the activity lane rejects settings and unregistered launches", async () => {
  await isolated(async ({ connect, home, calls }) => {
    const dir = machine(home)
    const c = connect(prime)
    const library = { action: "library" }
    expect((await c.request(command, library, false)).frame.error).toContain("/factory on")
    for (const action of ["overview", "run", "stop", "resume"]) {
      expect((await c.request(command, { action }, false)).frame.error).toContain("/factory on")
    }
    expect((await c.request(command, { action: "graph" })).data).toEqual({ runs: [], factorySpecs: 0 })
    writeFileSync(join(home, "factory-tui.enabled"), "on\n")
    const catalog = (await c.request(command, library)).data
    expect(catalog.machines.find((row: Frame) => row.name === "rpc-check")).toMatchObject({
      source: "user", kind: "directory", description: "Factory RPC fixture",
    })
    const detail = (await c.request(command, { ...library, specId: "rpc-check" })).data
    expect(detail).toMatchObject({
      specId: "rpc-check", runId: null, version: "1", machine: { order: ["review"] },
      params: [{ name: "topic", type: "text", default: "parser" }],
      stateFiles: [{ state: "review", paths: ["review.md"] }],
    })
    expect(detail.files[0].text).toBe("Check {{topic}}")
    await c.request(command, { ...library, specId: dir }, false)
    await c.request(command, { ...library, activeSessionId: "another" }, false)
    for (const invalid of [{}, { action: "status" }, { action: "graph", runId: 4 },
      { action: "graph", specId: "" }, { action: "list", runId: "x" },
      { action: "watch", runId: "x", timeoutMs: 100 }, { action: "graph", timeoutMs: -1 },
      { action: "watch", runId: "x", timeoutMs: 60_001 }, { action: "node", runId: "x" },
      { action: "node", specId: "review" }, { action: "peek", specId: "rpc-check" },
      { action: "run" }, { action: "run", specId: "rpc-check" }, { action: "run", specId: dir },
      { action: "stop", specId: "rpc-check" }, { action: "resume" },
      { action: "overview", runId: "x" }, { action: "overview", specId: "rpc-check" }]) {
      await c.request(command, invalid, false)
    }
    for (const action of ["start", "delete", "interrupt", "enable", "disable", "unknown"]) {
      const result = await c.request(command, { action, specId: "rpc-check" }, false)
      expect(result.frame.error).toContain("Unsupported")
    }
    expect((await c.request(command, { action: "list" })).data).toEqual({ runs: [] })
    expect((await c.request(command, { action: "overview" })).data).toEqual({ runs: [], warnings: [] })
    expect(calls).toHaveLength(0)
  })
}, 45_000)

test("Factory graphs count only local specs and isolate real driver results by owner", async () => {
  await isolated(async ({ connect, home }) => {
    const owner = "factory-rpc-owner"
    const dir = machine(home)
    const native = connect(["rpc"])
    native.send({ type: "session.create", payload: { session_id: owner } })
    await native.until("session.snapshot")
    native.send({ type: "factory.control", payload: { action: "enable" } })
    await native.until("factory.activity")
    native.send({ type: "prompt.submit", payload: {
      text: '!rlm.harness.create_factory("Review", "Review local", id="local", dag={"nodes":[{"id":"check","subagent":{"prompt":"private prompt"}}]})',
    } })
    const cell = await native.until("ptc.exec_end")
    expect(cell.frame.payload.ok, cell.frame.payload.error).toBeTrue()
    await native.until("turn.finished")
    native.send({ type: "factory.control", payload: { action: "start", path: "rpc-check" } })
    const runId = (await native.until("factory.activity")).frame.payload.runs[0].run_id
    const c = connect([...prime, "--session", owner])
    const read = async (action: string, extra: Frame = {}) => (await c.request(command, { action, ...extra })).data
    const spec = await read("graph", { specId: "local" })
    expect(spec).toMatchObject({ specId: "local", runId: null, machine: { order: ["check"] } })
    expect(JSON.stringify(spec)).not.toContain("private prompt")
    const deadline = Date.now() + 12_000
    let status = await read("status", { runId })
    while (status.state === "running" && Date.now() < deadline) {
      await Bun.sleep(50)
      status = await read("status", { runId })
    }
    expect(status, JSON.stringify(status)).toMatchObject({ runId, state: "done", usage: { spawns: 1 } })
    expect(status.report.states.review.result).toContain("mock reply")
    expect(status.sessionId).not.toBe(owner)
    expect(status.checkpoint).toBeUndefined()
    expect((await read("list")).runs.map((r: Frame) => r.runId)).toEqual([runId])
    const graph = await read("graph")
    expect(graph.factorySpecs).toBe(1)
    expect(graph.runs).toEqual([(await read("graph", { runId }))])
    expect(graph.runs[0]).toMatchObject({ runId, machine: { order: ["review"] }, activeNodes: [] })
    expect(JSON.stringify(graph)).not.toContain("mock reply")
    expect(await read("peek")).toEqual({ runs: graph.runs })
    expect(await read("watch", { runId, timeoutMs: 0 })).toEqual({ ...graph.runs[0], changed: false })
    expect(await read("watch", { runId })).toEqual({ ...graph.runs[0], changed: false })
    await c.request(command, { action: "peek", runId }, false)
    writeFileSync(join(dir, "review.md"), "modified since admission")
    expect((await read("inspect", { runId })).files[0].text).toBe("Check {{topic}}")
    const target = { runId, specId: "review" }
    const node = await read("node", target)
    expect(node).toMatchObject({
      runId, specId: "rpc-check",
      state: { id: "review", entriesUsed: 1, attempts: 1, running: 0, queued: 0 },
      entry: { index: 0, status: "done", outputs: "{}", outputsTruncated: false },
      instance: { entry: 0, index: 0, status: "done", attempt: 1, prompt: "Check parser",
        promptTruncated: false, inputsTruncated: false, answerTruncated: false },
    })
    expect(JSON.parse(node.instance.inputs)).toEqual({ topic: "parser" })
    expect(node.instance.answer).toContain("mock reply")
    expect(node.instance.child).toBe(status.report.states.review.id)
    expect(node.state.instances[0].answer).toBeUndefined()
    expect(JSON.stringify(graph)).not.toContain("Check parser")
    expect(JSON.stringify(status)).not.toContain("Check parser")
    expect(await read("node", { ...target, entry: 0, instance: 0 })).toEqual(node)
    for (const fields of [
      { entry: 0 }, { instance: 0 }, { entry: null, instance: null }, { entry: "0", instance: 0 },
      { entry: 0, instance: false }, { entry: -1, instance: 0 }, { entry: 0, instance: 0.5 },
      { entry: 1, instance: 0 }, { entry: 0, instance: 1 }, { specId: "unknown" },
    ]) await c.request(command, { action: "node", ...target, ...fields }, false)

    const other = connect(prime)
    expect((await other.request(command, { action: "graph" })).data).toEqual({ runs: [], factorySpecs: 0 })
    await other.request(command, { action: "graph", specId: "local" }, false)
    for (const action of ["graph", "status", "inspect"]) await other.request(command, { action, runId }, false)
    await other.request(command, { action: "node", ...target }, false)
    await other.request(command, { action: "watch", runId, timeoutMs: 60_000 }, false)
    await c.request(command, { action: "resume", runId }, false)
    expect((await read("status", { runId })).revision).toBe(status.revision)
    // EOF must drain the pending reply, even for an already terminal run.
    const start = Date.now()
    c.send({ type: command, action: "watch", runId, timeoutMs: 150, id: "expiry" })
    const end = c.end()
    const expired = (await c.until("response", "expiry")).frame
    expect(Date.now() - start).toBeGreaterThanOrEqual(130)
    expect(expired.data).toEqual({ ...graph.runs[0], changed: false })
    expect(await end).toBe(0)
  })
}, 45_000)

test("Factory runs a stored spec, projects safe cross-owner overview, stops and resumes the same checkpoint", async () => {
  await isolated(async ({ connect, calls, release, home }) => {
    const owner = "factory-rpc-control"
    const native = connect(["rpc"])
    native.send({ type: "session.create", payload: { session_id: owner, title: "Factory control" } })
    await native.until("session.snapshot")
    native.send({ type: "factory.control", payload: { action: "enable" } })
    await native.until("factory.activity")
    const register = async (id: string, model?: string) => {
      const dag = { nodes: [{ id: "check", subagent: { prompt: "HOLD-ACTIVE-GOAL private registration", model } }] }
      native.send({ type: "prompt.submit", payload: {
        text: `!rlm.harness.create_factory("Review", "Check local", id="${id}", dag=${JSON.stringify(dag)})`,
      } })
      const cell = await native.until("ptc.exec_end")
      expect(cell.frame.payload.ok, cell.frame.payload.error).toBeTrue()
      await native.until("turn.finished")
    }
    await register("local", "first")
    await register("unavailable", "foreign/unknown")
    const c = connect([...prime, "--session", owner])
    const other = connect(prime)
    const run = { action: "run", specId: "local" }
    await other.request(command, run, false)
    await c.request(command, { ...run, specId: "unavailable" }, false)
    writeFileSync(join(home, "settings.json"), JSON.stringify({ allowedModels: ["second"] }))
    expect((await c.request(command, run, false)).frame.error).toContain("ModelNotAllowed")
    writeFileSync(join(home, "settings.json"), JSON.stringify({ allowedModels: ["first"] }))
    for (const extra of [{ params: {} }, { path: "/tmp" }, { spec: {} }, { runId: "other" }, { activeSessionId: "other" }]) {
      await c.request(command, { ...run, ...extra }, false)
    }
    expect((await c.request(command, { action: "list" })).data.runs).toEqual([])
    expect(calls).toHaveLength(0)
    const result = (await c.request(command, run)).data
    expect(result).toMatchObject({ specId: "local", name: null, nodes: 1, started: ["check"], pending: [] })
    expect(result.maxParallel).toBeGreaterThanOrEqual(1)
    const runId = result.runId
    const act = async (action: string) => (await c.request(command, { action, runId })).data
    const overview = async () => (await other.request(command, { action: "overview" })).data
    const page = await overview()
    expect(page.warnings).toEqual([])
    expect(page.runs).toHaveLength(1)
    expect(page.runs[0]).toMatchObject({
      ownerId: owner, saved: false, runId, specId: "local", state: "running",
      nodes: [{ id: "check", status: "running", running: 1 }], usage: { running: 1, spawns: 1 },
    })
    expect(page.runs[0].machine).toEqual({ states: [{ id: "check" }] })
    expect(JSON.stringify(page)).not.toMatch(/HOLD-ACTIVE-GOAL|private registration|sessionDir|sessionId|prompt|answer|report|events|outputs|params|checkpoint|admissions|path/i)
    expect((await other.request(command, { action: "peek" })).data.runs).toEqual([])
    for (const action of ["stop", "resume", "status"]) await other.request(command, { action, runId }, false)
    await c.request(command, { action: "resume", runId }, false)
    const deadline = Date.now() + 6000
    while (!calls.length && Date.now() < deadline) await Bun.sleep(20)
    expect(calls).toHaveLength(1)
    const stop = await act("stop")
    expect(["stopped", "stopping"]).toContain(stop.state)
    if (stop.state === "stopped") expect(stop.cancelled).toEqual(["check"])
    const waitFor = async (state: string) => {
      const end = Date.now() + 10_000
      let graph = await act("graph")
      while (graph.state !== state && Date.now() < end && ["running", "stopping"].includes(graph.state)) {
        graph = (await c.request(command, { action: "watch", runId, timeoutMs: 200 })).data
      }
      expect(graph.state, JSON.stringify(graph)).toBe(state)
      return graph
    }
    const stopped = await waitFor("stopped")
    expect(await act("stop")).toEqual({ runId, state: "stopped", cancelled: [] })
    expect((await overview()).runs).toEqual([])
    expect((await act("resume")).started).toEqual(["check"])
    release()
    const done = await waitFor("done")
    expect(done.sessionId).not.toBe(stopped.sessionId)
    expect(done.attempt).toBe(2)
    expect(calls).toHaveLength(2)
    expect((await overview()).runs).toEqual([])
    await c.request(command, { action: "resume", runId }, false)
    expect(await act("stop")).toEqual({ runId, state: "stopped", cancelled: [] })
    await c.request(command, { action: "resume", runId }, false)
    expect(calls).toHaveLength(2)
  })
}, 45_000)

test("Factory watch keeps stdin responsive and follows real child settlement across repeated entries", async () => {
  await isolated(async ({ connect, home, release, calls }) => {
    const owner = "factory-rpc-watch"
    const dir = machine(home)
    writeFileSync(join(dir, "machine.toml"), `format = 1
name = "rpc-check"
version = 1
description = "Watch a repeated state"
[states.review]
entry = true
agent = { prompt = "review.md" }
next = "review"
max_entries = 2
`)
    writeFileSync(join(dir, "review.md"), "HOLD-ACTIVE-GOAL")
    const native = connect(["rpc"])
    native.send({ type: "session.create", payload: { session_id: owner } })
    await native.until("session.snapshot")
    native.send({ type: "factory.control", payload: { action: "enable" } })
    await native.until("factory.activity")
    native.send({ type: "factory.control", payload: { action: "start", path: "rpc-check" } })
    const runId = (await native.until("factory.activity")).frame.payload.runs[0].run_id
    const c = connect([...prime, "--session", owner])
    const node = { action: "node", runId, specId: "review" }
    const deadline = Date.now() + 12_000
    while (!calls.length && Date.now() < deadline) await Bun.sleep(20)
    expect(calls).toHaveLength(1)
    let first = (await c.request(command, node)).data
    // The local server can receive the spawn before the driver saves its handle.
    while (!first.instance?.child && Date.now() < deadline) {
      await Bun.sleep(20)
      first = (await c.request(command, node)).data
    }
    expect(first.instance).toMatchObject({ status: "running", entry: 0, index: 0, prompt: "HOLD-ACTIVE-GOAL" })
    c.send({ type: command, action: "watch", runId, timeoutMs: 10_000, id: "change" })
    const state = await c.request("get_state")
    expect(state.data.activeSessionId).toBe(owner)
    expect(state.seen.some(frame => frame.id === "change")).toBeFalse()
    const timeout = await c.request(command, { action: "watch", runId, timeoutMs: 100 })
    expect(timeout.data).toMatchObject({ runId, state: "running", changed: false })
    expect(timeout.seen.some(frame => frame.id === "change")).toBeFalse()
    release()
    const changed = (await c.until("response", "change")).frame
    expect(changed).toMatchObject({ success: true, command, data: { runId, changed: true } })
    expect(JSON.stringify(changed.data)).not.toContain("mock reply")
    let graph = changed.data
    const until = Date.now() + 12_000
    while (graph.state === "running" && Date.now() < until) {
      graph = (await c.request(command, { action: "watch", runId, timeoutMs: 200 })).data
    }
    expect(graph.state).toBe("done")
    const latest = (await c.request(command, node)).data
    expect(latest.state.entriesUsed).toBe(2)
    expect(latest.instance).toMatchObject({ entry: 1, index: 1, status: "done" })
    const old = (await c.request(command, { ...node, entry: 0, instance: 0 })).data
    expect(old.instance.child).toBe(first.instance.child)
    expect(old.instance.child).not.toBe(latest.instance.child)
    await c.request(command, { ...node, entry: 1, instance: 0 }, false)
  })
}, 45_000)

test("Factory watch observes native cancellation and leaves the stopped driver alone", async () => {
  await isolated(async ({ connect, home, calls }) => {
    const owner = "factory-rpc-cancel"
    const dir = machine(home)
    writeFileSync(join(dir, "review.md"), "HOLD-ACTIVE-GOAL")
    const native = connect(["rpc"])
    native.send({ type: "session.create", payload: { session_id: owner } })
    await native.until("session.snapshot")
    native.send({ type: "factory.control", payload: { action: "enable" } })
    await native.until("factory.activity")
    native.send({ type: "factory.control", payload: { action: "start", path: "rpc-check" } })
    const runId = (await native.until("factory.activity")).frame.payload.runs[0].run_id
    const c = connect([...prime, "--session", owner])
    const deadline = Date.now() + 12_000
    const graph = async () => (await c.request(command, { action: "graph", runId })).data
    let snapshot = await graph()
    while ((!snapshot.activeNodes.length || !calls.length) && Date.now() < deadline) {
      await Bun.sleep(30)
      snapshot = await graph()
    }
    expect(snapshot.activeNodes).toEqual(["review"])
    c.send({ type: command, id: "cancelled", action: "watch", runId, timeoutMs: 6000 })
    // This reply establishes that the watch captured its baseline before stop.
    const barrier = await c.request("get_state")
    expect(barrier.seen.some(row => row.id === "cancelled")).toBeFalse()
    native.send({ type: "factory.control", payload: { action: "stop", run_id: runId } })
    await native.until("factory.activity")
    const changed = (await c.until("response", "cancelled")).frame
    expect(changed).toMatchObject({ success: true, command, data: { changed: true, runId } })
    expect(["stopping", "stopped"]).toContain(changed.data.state)
    const stopped = Date.now() + 10_000
    snapshot = changed.data
    while (snapshot.state === "stopping" && Date.now() < stopped) {
      await Bun.sleep(50)
      snapshot = await graph()
    }
    expect(snapshot).toMatchObject({ state: "stopped", attempt: 1 })
    expect(calls).toHaveLength(1)
  })
}, 45_000)
