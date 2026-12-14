import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const tuiBin = process.env.PYLON_TUI_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylon-tui")
const script = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
type Item = { role?: string; content?: string; type?: string }
type RequestBody = { input: Item[]; instructions: string; tools?: unknown[] }

function completion(output: unknown[]) {
  return new Response("data: " + JSON.stringify({ type: "response.completed", response: { output } }) + "\n\n",
    { headers: { "content-type": "text/event-stream" } })
}
function answer(text: string, phase = "final_answer") {
  return completion([{ type: "message", role: "assistant", phase, content: [{ type: "output_text", text }] }])
}

function streamingAnswer(release: Promise<void>, preview: string) {
  return new Response(new ReadableStream({
    async start(controller) {
      const send = (ev: unknown) => controller.enqueue(new TextEncoder().encode("data: " + JSON.stringify(ev) + "\n\n"))
      send({ type: "response.reasoning_text.delta", delta: "hidden reasoning" })
      send({ type: "response.output_text.delta", delta: preview })
      await release
      try {
        send({ type: "response.output_text.delta", delta: " complete" })
        send({ type: "response.completed", response: {} })
        controller.close()
      } catch { /* A cancelled request closed its stream. */ }
    },
  }), { headers: { "content-type": "text/event-stream" } })
}

test("native /btw stays private during a running turn and returns to the same pending approval", async () => {
  const root = mkdtempSync("/tmp/pylon-side-")
  const home = join(root, "home"), workspace = join(root, "ws"), socketPath = join(root, "s")
  mkdirSync(home)
  mkdirSync(workspace)
  const main = Promise.withResolvers<void>()
  writeFileSync(join(workspace, "AGENTS.md"), "SIDE-PROJECT-RULE: answer using project terminology.")
  const slow = Promise.withResolvers<void>()
  const stream = Promise.withResolvers<void>()
  const side: RequestBody[] = []
  const mainInputs: Item[][] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as RequestBody
    const last = body.input.at(-1)
    if (body.tools) {
      mainInputs.push(body.input)
      if (last?.type === "function_call_output") return answer("main task completed")
      await main.promise
      return completion([{ type: "function_call", name: "python_repl", id: "fc_main", call_id: "main_call",
        arguments: JSON.stringify({ code: 'fs.write("pending.txt", "contents")' }) }])
    }
    side.push(body)
    if (last?.content === "show progress") return streamingAnswer(stream.promise, "private preview")
    if (last?.content === "private slow cancel") return streamingAnswer(slow.promise, "unfinished preview")
    if (last?.content === "private comment") return answer("still considering", "commentary")
    if (last?.content === "private error") return new Response("fixture denied", { status: 400 })
    if (last?.content?.startsWith("private slow")) await slow.promise
    return answer("reply to " + last?.content)
  } })
  writeFileSync(join(home, "config.json"), JSON.stringify({ model: "mock-btw", api_key: "fake", base_url: mock.url.origin + "/v1" }))
  const env = { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SANDBOX: "off", PYLON_SOCK: socketPath,
    PYLON_DAEMON_BIN: daemonBin, PYLON_PYTHON_SCRIPT: script, TERM: "xterm-256color", COLORTERM: "truecolor" }
  const daemon = Bun.spawn([daemonBin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script],
    { cwd: workspace, env, stdout: "ignore", stderr: "inherit" })
  const events: DaemonEnvelope[] = []
  const peer = new DaemonClient({ daemonBin, homeDir: home, socketPath, workspace, autoSpawn: false, onEvent: e => events.push(e) })
  try {
    await peer.connect()
    const snapshot = peer.waitForEvent(e => e.type === "session.snapshot")
    peer.send("session.create", { session_id: "side-test" })
    await snapshot
    const journal = () => readFileSync(join(home, "sessions", "side-test.jsonl"), "utf8")
    const screen = new Terminal({ cols: 104, rows: 32, allowProposedApi: true })
    const decoder = new TextDecoder()
    const ui = Bun.spawn([tuiBin, "--session", "side-test"], { cwd: workspace, env, terminal: {
      cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) },
    } })
    const tty = ui.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, y) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + y)?.translateToString(true)).join("\n")
    const wait = async (condition: () => boolean, what: string) => {
      const stop = Date.now() + 6500
      while (!condition()) {
        if (ui.exitCode !== null || Date.now() > stop) throw Error("Waiting for " + what + "\n" + frame())
        await Bun.sleep(15)
      }
    }
    const shown = (text: string, visible = true) => wait(() => frame().includes(text) === visible, text)
    const paste = (text: string) => tty.write("\x1b[200~" + text + "\x1b[201~")
    const submit = (text: string) => { paste(text); tty.write("\r") }
    const asked = (text: string) => wait(() => side.at(-1)?.input.at(-1)?.content === text, text)
    try {
      await shown("mock-btw")
      submit("main task")
      await wait(() => mainInputs.length > 0, "running main model")
      submit("/side private busy")
      await shown("reply to private busy")
      expect(side[0]!.instructions).toContain("SIDE-PROJECT-RULE")
      expect(side[0]!.instructions).toContain("Tools are disabled")
      expect(side[0]!.tools).toBeUndefined()
      submit("show progress")
      await shown("Pylon · private preview")
      expect(frame()).not.toContain("hidden reasoning")
      expect(frame()).toContain("Answering")
      submit("!touch never-run")
      await shown("A side question is running")
      expect(existsSync(join(workspace, "never-run"))).toBe(false)
      tty.write("\x15") // clear the blocked draft
      stream.resolve()
      await shown("private preview complete")
      expect(frame().match(/private preview/g)).toHaveLength(1)
      submit("private follow-up")
      await shown("reply to private follow-up")
      expect(side.at(-1)!.instructions.match(/<side_question>/g)).toHaveLength(1)
      expect(side.at(-1)!.instructions).toContain("SIDE-PROJECT-RULE")
      expect(side.at(-1)!.input.slice(-3)).toEqual([
        { role: "user", content: "show progress" }, { role: "assistant", content: "private preview complete" },
        { role: "user", content: "private follow-up" },
      ])
      // An approval arriving mid-conversation must not grab subsequent keys.
      main.resolve()
      await shown("审批待处理")
      submit("private in pane")
      await shown("reply to private in pane")
      expect(JSON.stringify(side.at(-1)!.input)).toContain("pending.txt")
      expect(side.at(-1)!.input.some(item => item.type === "function_call")).toBe(false)
      tty.write("\x1b")
      await shown("/btw 侧问")
      const pending = events.find(e => e.type === "approval.request")
      expect(pending?.payload.kind).toBe("ptc.exec")
      const before = journal()

      // Type the slash and approval hotkeys one key at a time. No accidental allow.
      tty.write("/btw private 1yena\r")
      await shown("reply to private 1yena")
      expect(JSON.stringify(side.at(-1)!.input)).not.toContain("private busy")
      const count = side.length
      submit("!touch not-approved")
      await shown("Approve side Bash?")
      paste("y")
      tty.write("\r")
      tty.write("n")
      await shown("Side Bash rejected")
      expect(existsSync(join(workspace, "not-approved"))).toBe(false)
      tty.write("!printf 'side-%s' result; exit 7\r")
      await shown("Approve side Bash?")
      tty.write("y")
      await shown("Bash · exit 7")
      await shown("side-result")
      submit("!! printf 'excluded-%s' output")
      await shown("Approve side Bash?")
      tty.write("y")
      await shown("excluded-output")
      await shown("Bash · exit 0")
      expect(side).toHaveLength(count)
      tty.write("\x1b[A")
      await wait(() => frame().split("› !! printf").length === 3, "excluded command in private recall")
      tty.write("\x03")
      submit("!printf 'running-%s' bash; exec sleep 20")
      await shown("Approve side Bash?")
      tty.write("y")
      await shown("running-bash")
      tty.write("\x03")
      await shown("Partial · running-bash")
      await shown("Side Bash cancelled")
      await shown("审批待处理")
      submit("explain output")
      await shown("reply to explain output")
      const context = JSON.stringify(side.at(-1)!.input)
      expect(context).toContain("side-result")
      expect(context).toContain("Command exited with code 7")
      expect(context).not.toMatch(/excluded|not-approved|running-|sleep 20/)
      expect(events.filter(e => e.type === "approval.request")).toHaveLength(1)
      expect(events.some(e => e.type === "approval.resolved" || e.type.startsWith("shell."))).toBe(false)
      expect(journal()).toBe(before)
      submit("/clear")
      await shown("Commands are disabled")
      submit("private comment")
      await shown("before giving a final side answer")
      submit("private error")
      await shown("fixture denied")
      submit("private slow cancel")
      await shown("Pylon · unfinished preview")
      submit("private queued")
      await shown("A side question is running")
      await shown("› private queued")
      expect(side.at(-1)?.input.at(-1)?.content).toBe("private slow cancel")
      tty.write("\x03")
      await shown("Partial · Pylon · unfinished preview")
      tty.write("\r")
      await shown("reply to private queued")
      const afterCancel = JSON.stringify(side.at(-1)!.input)
      expect(afterCancel).toContain("reply to private 1yena")
      expect(afterCancel).not.toMatch(/private slow|unfinished preview|private error|private comment|still considering|\/clear/)
      tty.write("\x1b[A")
      await wait(() => frame().split("› private queued").length === 3, "private prompt recalled in the side editor")
      tty.write("\x1b")
      await shown("/btw 侧问")
      submit("/side private slow close")
      await asked("private slow close")
      tty.write("\x1b")
      await shown("/btw 侧问")
      tty.write("n")
      await shown("Enter 发送反馈")
      paste("keep /original")
      await shown("keep /original")
      tty.write("\x02")
      await shown("清空并返回审批")
      submit("private fresh")
      await shown("reply to private fresh")
      slow.resolve()
      submit("/tmp/route")
      await shown("reply to /tmp/route")
      expect(JSON.stringify(side.at(-1)!.input)).not.toMatch(/private slow|private queued|keep \/original/)
      expect(frame()).not.toContain("private slow")
      expect(journal()).toBe(before)
      expect(events.some(e => e.type.startsWith("consult.") || e.type === "approval.resolved")).toBe(false)
      expect(existsSync(join(workspace, "pending.txt"))).toBe(false)
      submit("/btw clear")
      await shown("反馈：keep /original")
      tty.write("\r")
      await shown("main task completed")
      await wait(() => events.some(e => e.type === "approval.resolved"), "original approval resolved")
      expect(events.filter(e => e.type === "approval.resolved").map(e => e.payload.call_id)).toEqual([pending!.payload.call_id])
      expect(JSON.stringify(mainInputs)).toContain("keep /original")
      expect(JSON.stringify(mainInputs)).not.toMatch(/private busy|private preview|private fresh|fixture denied|side-result|excluded-|not-approved/)
      expect(journal()).not.toMatch(/private busy|private preview|private fresh|fixture denied|private 1yena|side-result|excluded-|not-approved/)
      expect(existsSync(join(workspace, "pending.txt"))).toBe(false)
      const multiline = "private paste\nline two\nline three\nline four\nline five"
      submit("/btw " + multiline)
      await asked(multiline)
      await shown("reply to private paste")
      expect(journal()).not.toContain("private paste")
      tty.write("\x1b")
      await shown("Ask Pylon to do anything")
      tty.write("\x1b[A")
      await wait(() => frame().split("› main task").length === 3, "main history recalled without side questions")
      expect(frame()).not.toContain("private queued")
    } finally {
      ui.kill()
      await ui.exited
      tty.close()
      screen.dispose()
    }
  } finally {
    main.resolve()
    slow.resolve()
    stream.resolve()
    peer.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 35_000)

test("daemon keeps private Bash approval, output, cancellation and follow-up history on the owning connection", async () => {
  const root = mkdtempSync("/tmp/pylon-btw-bash-")
  const workspace = join(root, "ws"), home = join(root, "home"), socketPath = join(root, "s")
  mkdirSync(home)
  mkdirSync(workspace)
  const requests: RequestBody[] = []
  const release = Promise.withResolvers<void>()
  let retries = 0
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as RequestBody
    requests.push(body)
    if (body.input.at(-1)?.content === "preview") return streamingAnswer(release.promise, "private token")
    if (body.input.at(-1)?.content === "retry" && retries++ === 0) {
      return new Response([
        { type: "response.output_text.delta", delta: "discard this preview" },
        { type: "response.failed", response: { error: { code: "server_error", message: "fixture interruption" } } },
      ].map(event => "data: " + JSON.stringify(event) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
    }
    return answer("done")
  } })
  writeFileSync(join(home, "config.json"), JSON.stringify({ model: "mock", api_key: "fake", base_url: mock.url.origin + "/v1" }))
  const daemon = Bun.spawn([daemonBin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
    cwd: workspace, env: { HOME: root, PATH: process.env.PATH, PYLON_HOME: home, PYLON_SANDBOX: "off" },
    stdout: "ignore", stderr: "inherit",
  })
  const events: DaemonEnvelope[] = [], others: DaemonEnvelope[] = []
  const options = { daemonBin, homeDir: home, socketPath, workspace, autoSpawn: false }
  const owner = new DaemonClient({ ...options, onEvent: e => events.push(e) })
  const other = new DaemonClient({ ...options, onEvent: e => others.push(e) })
  async function request(op: string, payload: object, type: string, client = owner) {
    const pending = client.waitForEvent(e => e.type === type || e.type === "error" || e.type === "consult.error")
    client.send(op, { ...payload })
    const event = await pending
    if (event.type !== type) throw Error("Expected " + type + ", received " + JSON.stringify(event))
    return event.payload
  }
  const decide = (call_id: number, type: string, client = owner) =>
    request("consult.bash.resolve", { call_id, allow: true }, type, client)
  const permission = (command: string) => request("consult.bash", { command }, "consult.bash.approval")
  const mode = (mode: string) => request("mode.set", { mode }, "mode.changed")
  const journal = () => readFileSync(join(home, "sessions", "bash-test.jsonl"), "utf8")
  async function waitForExit(pid: number) {
    const expired = Date.now() + 2000
    while (Date.now() < expired) {
      try { process.kill(pid, 0) } catch { break }
      await Bun.sleep(15)
    }
    expect(() => process.kill(pid, 0)).toThrow()
  }
  try {
    await owner.connect()
    await request("session.create", { session_id: "bash-test" }, "session.snapshot")
    await other.connect()
    await request("session.attach", { session_id: "bash-test" }, "session.snapshot", other)
    await mode("ask")
    const initial = journal()
    expect((await request("consult.ask", { text: "preview" }, "consult.delta")).text).toBe("private token")
    expect((await request("consult.bash", { command: "touch unexpected" }, "consult.error")).text).toContain("running")
    await request("consult.cancel", {}, "consult.cancelled")
    release.resolve()
    const first = await permission("touch unexpected")
    expect(first.text).toContain("outside the sandbox")
    expect((await decide(first.call_id, "consult.error", other)).text).toContain("No matching")
    await request("consult.cancel", {}, "consult.cancelled")
    const second = await permission("printf '\\033[31m%s\\033[0m\\n' 私有; echo diagnostics >&2; exit 5")
    expect(second.call_id).not.toBe(first.call_id)
    expect((await decide(first.call_id, "consult.error")).text).toContain("No matching")
    const failed = await decide(second.call_id, "consult.bash.end")
    expect(failed.exit_code).toBe(5)
    expect(failed.text).toContain("私有")
    expect(failed.text).toContain("diagnostics")
    expect(failed.text).not.toContain("\x1b")
    expect((await decide(second.call_id, "consult.error")).text).toContain("No matching")
    expect(existsSync(join(workspace, "unexpected"))).toBe(false)
    expect(journal()).toBe(initial)
    const stale = await permission("touch unexpected")
    await mode("plan")
    expect((await decide(stale.call_id, "consult.error")).text).toContain("mode changed")
    expect((await request("consult.bash", { command: "touch unexpected" }, "consult.error")).text).toContain("read-only sandbox")
    expect(existsSync(join(workspace, "unexpected"))).toBe(false)

    await mode("full_access")
    const before = journal()
    mkdirSync(join(workspace, ".pylon"))
    const settings = join(workspace, ".pylon", "settings.json")
    writeFileSync(settings, JSON.stringify({ hooks: { PreToolUse: [{ matcher: "Bash", command: "echo fixture-blocked >&2; exit 2" }] } }))
    expect((await request("consult.bash", { command: "touch blocked" }, "consult.error")).text).toContain("fixture-blocked")
    expect(existsSync(join(workspace, "blocked"))).toBe(false)
    rmSync(settings)
    const excluded = await request("consult.bash", {
      command: '[[ -n "$BASH_VERSION" ]] && printf "private-only" > from-bash && cat from-bash',
      exclude_from_context: true,
    }, "consult.bash.end")
    expect(excluded).toMatchObject({ text: "private-only", exit_code: 0, truncated: false })
    expect(readFileSync(join(workspace, "from-bash"), "utf8")).toBe("private-only")
    const long = await request("consult.bash", {
      command: "printf 'lost-prefix\\n'; head -c 320000 /dev/zero | tr '\\0' x; printf '\\nkept-tail\\n'",
    }, "consult.bash.end")
    expect(long).toMatchObject({ truncated: true, exit_code: 0 })
    expect(long.text).toEndWith("kept-tail\n")
    expect(long.text).not.toContain("lost-prefix")
    expect(Buffer.byteLength(long.text)).toBeLessThanOrEqual(50 * 1024)
    expect(requests).toHaveLength(1)
    await request("consult.bash", { command: 'echo $$ > child; printf "before-cancel"; exec sleep 20' }, "consult.bash.delta")
    const pid = Number(readFileSync(join(workspace, "child"), "utf8"))
    await request("consult.cancel", {}, "consult.cancelled")
    await waitForExit(pid)
    const from = events.length
    await request("consult.ask", { text: "retry" }, "consult.answer")
    expect(events.slice(from).filter(e => e.type.startsWith("consult.")).map(e => e.type))
      .toEqual(["consult.delta", "consult.retry", "consult.answer"])
    expect(retries).toBe(2)
    await request("consult.ask", { text: "explain" }, "consult.answer")
    const context = JSON.stringify(requests.at(-1)!.input)
    expect(context).toContain("私有")
    expect(context).toContain("Command exited with code 5")
    expect(context).toContain("kept-tail")
    expect(context).toContain("[Output truncated.]")
    expect(context).not.toMatch(/preview|private token|blocked|unexpected|before-cancel|private-only|from-bash/)
    expect(events.some(e => e.type === "consult.answer" && e.payload.text.includes("private token"))).toBe(false)
    expect(events.every(e => !e.type.startsWith("consult.") || e.seq === 0 && e.session_id === "bash-test")).toBe(true)
    expect(events.some(e => e.type === "approval.request" || e.type === "hook.executed" || e.type.startsWith("shell."))).toBe(false)
    expect(others.filter(e => e.type.startsWith("consult.")).map(e => e.type)).toEqual(["consult.error"])
    await request("consult.clear", {}, "consult.cleared")
    await request("consult.ask", { text: "fresh" }, "consult.answer")
    expect(requests.at(-1)!.input).toEqual([{ role: "user", content: "fresh" }])
    expect(journal()).toBe(before)
    for (const action of ["clear", "switch", "disconnect"]) {
      const child = join(workspace, action)
      await request("consult.bash", { command: "echo $$ > " + action + "; echo ready; exec sleep 20" }, "consult.bash.delta")
      const pid = Number(readFileSync(child, "utf8"))
      if (action === "clear") await request("consult.clear", {}, "consult.cleared")
      if (action === "switch") await request("session.create", { session_id: "bash-next" }, "session.snapshot")
      if (action === "disconnect") owner.close()
      await waitForExit(pid)
    }
    expect(others.some(e => e.type.startsWith("consult.bash"))).toBe(false)
  } finally {
    release.resolve()
    owner.close()
    other.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 25_000)

test("plan-mode side Bash respects the installed read-only sandbox or refuses to run", async () => {
  const root = mkdtempSync("/tmp/pylon-side-plan-")
  const workspace = join(root, "ws"), home = join(root, "home"), socketPath = join(root, "s")
  mkdirSync(home)
  mkdirSync(workspace)
  writeFileSync(join(workspace, "example"), "read from workspace")
  writeFileSync(join(home, "config.json"), JSON.stringify({ model: "mock", api_key: "fake", base_url: "http://127.0.0.1:1/v1" }))
  const daemon = Bun.spawn([daemonBin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
    cwd: workspace, env: { HOME: root, PATH: process.env.PATH, PYLON_HOME: home }, stdout: "ignore", stderr: "inherit",
  })
  const events: DaemonEnvelope[] = []
  const client = new DaemonClient({ daemonBin, homeDir: home, socketPath, workspace, autoSpawn: false, onEvent: e => events.push(e) })
  try {
    await client.connect()
    const snapshot = client.waitForEvent(e => e.type === "session.snapshot")
    client.createSession("Plan Bash", "plan-bash")
    const sandbox = (await snapshot).payload.sandbox
    const changed = client.waitForEvent(e => e.type === "mode.changed" && e.payload.mode === "plan")
    client.setMode("plan")
    await changed
    const done = client.waitForEvent(e => ["consult.bash.end", "consult.bash.approval", "consult.error"].includes(e.type))
    client.send("consult.bash", { command: "cat example; echo not-allowed > written", exclude_from_context: true })
    const result = await done
    expect(existsSync(join(workspace, "written"))).toBe(false)
    if (sandbox === "unavailable") {
      expect(result.type).toBe("consult.error")
      expect(result.payload.text).toContain("read-only sandbox")
      expect(events.some(e => e.type === "consult.bash.start")).toBe(false)
    } else {
      expect(result.type).toBe("consult.bash.end")
      expect(result.payload.text).toContain("read from workspace")
      expect(result.payload.exit_code).not.toBe(0)
      expect(events.find(e => e.type === "consult.bash.start")?.payload.text).toBe("read_only")
    }
  } finally {
    client.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    rmSync(root, { recursive: true, force: true })
  }
}, 15_000)
