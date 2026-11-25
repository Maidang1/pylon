import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { mkdtempSync, mkdirSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { DaemonClient } from "../src/client/daemon-client"

const REPO_ROOT = resolve(import.meta.dir, "..")
const AGENTD_BIN = resolve(REPO_ROOT, "zig/zig-out/bin/agentd")
const PYTHON_SCRIPT = resolve(REPO_ROOT, "python/ptc_worker/runtime.py")

describe("zig-agent daemon + Python PTC + Host SDK E2E", () => {
  let tmpRoot = ""
  let homeDir = ""
  let workspaceDir = ""
  let sockPath = ""
  let daemonProc: ReturnType<typeof Bun.spawn> | null = null

  beforeAll(async () => {
    tmpRoot = mkdtempSync(join(tmpdir(), "zig-agent-e2e-"))
    homeDir = join(tmpRoot, "home")
    workspaceDir = join(tmpRoot, "workspace")
    sockPath = join(tmpRoot, "agentd.sock")
    mkdirSync(homeDir, { recursive: true })
    mkdirSync(workspaceDir, { recursive: true })
    writeFileSync(join(workspaceDir, "sample.txt"), "hello world\nsecond line\n", "utf8")

    daemonProc = Bun.spawn(
      [
        AGENTD_BIN,
        "--socket",
        sockPath,
        "--home",
        homeDir,
        "--workspace",
        workspaceDir,
        "--python-script",
        PYTHON_SCRIPT,
      ],
      {
        cwd: REPO_ROOT,
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
      },
    )

    // Wait briefly until Unix socket accepts connection
    const probe = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await probe.connect()
    probe.close()
  })

  afterAll(() => {
    daemonProc?.kill()
    if (tmpRoot) rmSync(tmpRoot, { recursive: true, force: true })
  })

  test("1. persistent Python PTC variables across turns and /vars inspection", async () => {
    const client = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await client.connect()

    const snapP = client.waitForEvent((e) => e.type === "session.snapshot")
    client.createSession("E2E PTC Session", "sess-e2e-1")
    const snap = await snapP
    expect(snap.payload.session_id).toBe("sess-e2e-1")

    const exec1P = client.waitForEvent((e) => e.type === "ptc.exec_end")
    client.submitPrompt("!counter = 41\ndata = [1, 2, 3]")
    const exec1 = await exec1P
    expect(exec1.payload.ok).toBe(true)

    const exec2P = client.waitForEvent((e) => e.type === "ptc.exec_end")
    client.submitPrompt("!counter += 1\nprint('SUM:', counter + sum(data))")
    const exec2 = await exec2P
    expect(exec2.payload.ok).toBe(true)

    const varsP = client.waitForEvent((e) => e.type === "vars.snapshot")
    client.requestVars()
    const varsEv = await varsP
    const varNames = (varsEv.payload.vars as Array<{ name: string }>).map((v) => v.name)
    expect(varNames).toContain("counter")
    expect(varNames).toContain("data")

    client.close()
  })

  test("2. host-bridged edit.replace triggers approval.request and writes on allow", async () => {
    const client = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await client.connect()
    client.attachSession("sess-e2e-1")
    await client.waitForEvent((e) => e.type === "session.snapshot")

    const approvalP = client.waitForEvent((e) => e.type === "approval.request")
    const doneP = client.waitForEvent((e) => e.type === "ptc.exec_end")

    client.submitPrompt(`!res = edit.replace("sample.txt", "hello world", "hello zig-agent")\nprint(res)`)

    const req = await approvalP
    expect(req.payload.kind).toBe("edit.replace")
    expect(req.payload.path).toBe("sample.txt")
    expect(String(req.payload.diff)).toContain("-hello world")
    expect(String(req.payload.diff)).toContain("+hello zig-agent")

    client.resolveApproval(String(req.payload.call_id), "allow")
    const done = await doneP
    expect(done.payload.ok).toBe(true)

    const updated = readFileSync(join(workspaceDir, "sample.txt"), "utf8")
    expect(updated).toContain("hello zig-agent")

    client.close()
  })

  test("3. reconnect replays persisted events.jsonl and /refine applies skills", async () => {
    const client = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await client.connect()

    const replayed: string[] = []
    const orig = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
      onEvent: (ev) => replayed.push(ev.type),
    })
    await orig.connect()
    const snapP = orig.waitForEvent((e) => e.type === "session.snapshot")
    orig.attachSession("sess-e2e-1")
    await snapP
    expect(replayed).toContain("user.message")
    expect(replayed).toContain("ptc.exec_end")

    const refineP = orig.waitForEvent((e) => e.type === "harness.refine_proposal")
    orig.runRefine()
    const refEv = await refineP
    const proposals = refEv.payload.proposals as Array<{ target: string; new_content: string }>
    expect(proposals.length).toBeGreaterThan(0)

    const skillUpP = orig.waitForEvent((e) => e.type === "harness.skills_update")
    orig.applyRefine(proposals[0]!.target, proposals[0]!.new_content)
    const skillUp = await skillUpP
    expect(skillUp.payload.skills_count).toBeGreaterThanOrEqual(1)

    orig.close()
    client.close()
  })

  test("4. sh.run reject feedback and rlm.gather + background rlm.spawn lifecycle", async () => {
    const client = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await client.connect()
    client.attachSession("sess-e2e-1")
    await client.waitForEvent((e) => e.type === "session.snapshot")

    // Verify sh.run rejection raises HostCallError in Python without losing state
    const shReqP = client.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "sh.run")
    const shDoneP = client.waitForEvent((e) => e.type === "ptc.exec_end")
    client.submitPrompt(`!sh.run("echo should_not_run")`)
    const shReq = await shReqP
    client.resolveApproval(String(shReq.payload.call_id), "reject", "Denied by E2E policy")
    const shDone = await shDoneP
    expect(shDone.payload.ok).toBe(false)
    expect(String(shDone.payload.error)).toContain("HostCallError")

    // Verify foreground rlm.gather emits tree_update + background rlm.spawn emits bg.task_done
    const treeP = client.waitForEvent((e) => e.type === "rlm.tree_update")
    const bgDoneP = client.waitForEvent((e) => e.type === "bg.task_done")
    const rlmExecP = client.waitForEvent((e) => e.type === "ptc.exec_end")
    client.submitPrompt(
      `!res_g = await rlm.gather(["scan zig", "scan src"])\nbg_h = await rlm.spawn("audit background", name="bg-audit", background=True)\nprint(len(res_g), bg_h["id"])`,
    )
    const treeEv = await treeP
    expect((treeEv.payload.nodes as unknown[]).length).toBe(2)
    const rlmExec = await rlmExecP
    expect(rlmExec.payload.ok).toBe(true)
    const bgDone = await bgDoneP
    expect(bgDone.payload.name).toBe("bg-audit")
    expect(bgDone.payload.status).toBe("done")

    client.close()
  })

  test("5. /config sets API key/base_url/model live and persists config.json", async () => {
    const client = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await client.connect()

    const cfgP = client.waitForEvent((e) => e.type === "config.snapshot")
    client.setConfig({
      base_url: "https://example.invalid/v1",
      api_key: "sk-test-1234567890abcd",
      model: "gpt-4.1-mini",
    })
    const cfgEv = await cfgP
    expect(cfgEv.payload.base_url).toBe("https://example.invalid/v1")
    expect(cfgEv.payload.model).toBe("gpt-4.1-mini")
    expect(cfgEv.payload.has_api_key).toBe(true)
    expect(cfgEv.payload.api_key_masked).toBe("sk-...abcd")

    const diskCfg = JSON.parse(readFileSync(join(homeDir, "config.json"), "utf8"))
    expect(diskCfg.base_url).toBe("https://example.invalid/v1")
    expect(diskCfg.api_key).toBe("sk-test-1234567890abcd")
    expect(diskCfg.model).toBe("gpt-4.1-mini")

    client.close()
  })

  test("6. DaemonClient auto-restarts stale agentd when daemonBin is newer than pid file", async () => {
    const staleRoot = mkdtempSync(join(tmpdir(), "zig-agent-stale-"))
    const staleHome = join(staleRoot, "home")
    const staleSock = join(staleRoot, "agentd.sock")
    const pidPath = `${staleSock}.pid`
    mkdirSync(staleHome, { recursive: true })

    let oldPid: number | null = null
    let newPid: number | null = null
    let c1: DaemonClient | null = null
    let c2: DaemonClient | null = null

    try {
      c1 = new DaemonClient({
        socketPath: staleSock,
        homeDir: staleHome,
        workspace: REPO_ROOT,
        daemonBin: AGENTD_BIN,
        autoSpawn: true,
      })
      await c1.connect()
      oldPid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10)
      expect(Number.isInteger(oldPid) && oldPid > 1).toBe(true)
      c1.close()
      c1 = null

      // Backdate pid file mtime so AGENTD_BIN appears newer than running daemon
      const past = new Date(Date.now() - 3600_000)
      utimesSync(pidPath, past, past)

      c2 = new DaemonClient({
        socketPath: staleSock,
        homeDir: staleHome,
        workspace: REPO_ROOT,
        daemonBin: AGENTD_BIN,
        autoSpawn: true,
      })
      await c2.connect()
      newPid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10)
      expect(Number.isInteger(newPid) && newPid > 1).toBe(true)
      expect(newPid).not.toBe(oldPid)

      const cfgP = c2.waitForEvent((e) => e.type === "config.snapshot")
      c2.setConfig({
        base_url: "https://example.invalid/v1",
        api_key: "sk-stale-restart-123456",
        model: "gpt-5.2-codex",
      })
      const cfgEv = await cfgP
      expect(cfgEv.payload.has_api_key).toBe(true)
    } finally {
      c1?.close()
      c2?.close()
      for (const pid of [newPid, oldPid]) {
        if (pid && Number.isInteger(pid) && pid > 1) {
          try {
            process.kill(pid, "SIGTERM")
          } catch {}
        }
      }
      rmSync(staleRoot, { recursive: true, force: true })
    }
  })

  test("7. /clear truncates persisted events.jsonl, broadcasts session.cleared, and preserves Python vars", async () => {
    const client = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await client.connect()

    const snapP = client.waitForEvent((e) => e.type === "session.snapshot")
    client.createSession("Clear Test Session", "sess-e2e-clear")
    await snapP

    const execP = client.waitForEvent((e) => e.type === "ptc.exec_end")
    client.submitPrompt("!clear_test_var = 99\nprint(clear_test_var)")
    const execEv = await execP
    expect(execEv.payload.ok).toBe(true)

    const observer = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
    })
    await observer.connect()
    const obsSnapP = observer.waitForEvent((e) => e.type === "session.snapshot")
    observer.attachSession("sess-e2e-clear")
    await obsSnapP

    const clearedClientP = client.waitForEvent((e) => e.type === "session.cleared")
    const clearedObserverP = observer.waitForEvent((e) => e.type === "session.cleared")
    client.clearSession()
    const [clearedClientEv, clearedObserverEv] = await Promise.all([clearedClientP, clearedObserverP])
    expect(clearedClientEv.session_id).toBe("sess-e2e-clear")
    expect(clearedObserverEv.session_id).toBe("sess-e2e-clear")

    const eventsDisk = readFileSync(join(homeDir, "sessions", "sess-e2e-clear", "events.jsonl"), "utf8")
    expect(eventsDisk).toBe("")

    const replayedTypes: string[] = []
    const reconnector = new DaemonClient({
      socketPath: sockPath,
      homeDir,
      workspace: workspaceDir,
      autoSpawn: false,
      onEvent: (ev) => replayedTypes.push(ev.type),
    })
    await reconnector.connect()
    const reconSnapP = reconnector.waitForEvent((e) => e.type === "session.snapshot")
    reconnector.attachSession("sess-e2e-clear")
    await reconSnapP
    expect(replayedTypes).not.toContain("user.message")
    expect(replayedTypes).not.toContain("ptc.exec_end")

    const varsP = reconnector.waitForEvent((e) => e.type === "vars.snapshot")
    reconnector.requestVars()
    const varsEv = await varsP
    const varNames = (varsEv.payload.vars as Array<{ name: string }>).map((v) => v.name)
    expect(varNames).toContain("clear_test_var")

    reconnector.close()
    observer.close()
    client.close()
  })
})
