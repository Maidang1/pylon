import { expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { createServer } from "node:net"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"

function fixture() {
  const root = mkdtempSync("/tmp/pylon-effort-")
  const home = join(root, "home")
  const ws = join(root, "workspace")
  mkdirSync(home)
  mkdirSync(ws)
  const env = {
    PATH: process.env.PATH, HOME: root, TERM: "xterm-256color",
    PYLON_HOME: home, PYLON_SOCK: join(root, "d.sock"),
    PYLON_DAEMON_BIN: process.env.PYLON_DAEMON_BIN ?? resolve(cliBinary, "../pylond"),
    PYLON_PYTHON_SCRIPT: resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
  }
  return { root, home, ws, env }
}

test("interactive launcher applies subagent effort to its initial session.create", async () => {
  const { root, ws, env } = fixture()
  const received = Promise.withResolvers<unknown>()
  const server = createServer(socket => {
    let rest = ""
    socket.setEncoding("utf8")
    socket.on("data", chunk => {
      const lines = (rest + chunk).split("\n")
      rest = lines.pop()!
      for (const line of lines) {
        const { type, payload } = JSON.parse(line)
        if (type === "workspace.select") socket.write('{"type":"workspace.selected","payload":{}}\n')
        if (type === "session.create") received.resolve(payload)
      }
    })
  })
  await new Promise<void>((ok, fail) => server.once("error", fail).listen(env.PYLON_SOCK, ok))
  const proc = Bun.spawn([cliBinary, "--subagent-effort", "low"], {
    cwd: ws, env: { ...env, PYLON_DAEMON_BIN: "/usr/bin/false" },
    terminal: { cols: 88, rows: 28, data() {} }, timeout: 8_000,
  })
  try {
    expect(await Promise.race([received.promise, proc.exited])).toMatchObject({ subagent_effort: "low" })
  } finally {
    proc.kill()
    await proc.exited
    proc.terminal?.close()
    server.close()
    rmSync(root, { recursive: true, force: true })
  }
}, 12_000)

test("exec keeps delegation session-local across restart and steps down in a real child", async () => {
  const { root, home, ws, env } = fixture()
  type Request = { instructions: string; reasoning: { effort: string } }
  const requests: Request[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      requests.push(await req.json() as Request)
      const events = [
        { type: "response.output_text.delta", delta: "ok" },
        { type: "response.completed", response: { usage: { input_tokens: 3, output_tokens: 2 } } },
      ]
      return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), {
        headers: { "Content-Type": "text/event-stream" },
      })
    },
  })
  const config = JSON.stringify({ api_key: "test", base_url: mock.url.origin + "/v1", model: "mock", reasoning_effort: "low" })
  writeFileSync(join(home, "config.json"), config)
  async function cli(args: string[], expected = 0) {
    const p = Bun.spawn([cliBinary, ...args], { cwd: ws, env, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 12_000 })
    const [code, out, err] = await Promise.all([p.exited, new Response(p.stdout).text(), new Response(p.stderr).text()])
    expect(code, err || out).toBe(expected)
    return expected === 0 ? out : err
  }
  async function stop() {
    const pidfile = env.PYLON_SOCK + ".pid"
    if (!existsSync(pidfile)) return
    process.kill(Number(readFileSync(pidfile, "utf8")), "SIGTERM")
    for (let i = 0; i < 200 && existsSync(pidfile); i++) await Bun.sleep(20)
    expect(existsSync(pidfile)).toBe(false)
  }
  try {
    expect(await cli(["--help"])).toContain("--subagent-effort")
    expect(await cli(["--subagent-effort", "xhigh"], 1)).toContain("off, low, medium or high")
    expect(await cli(["exec", "--subagent-effort"], 1)).toContain("--subagent-effort")
    const lines = await cli(["exec", "--jsonl", "--subagent-effort", "high", "first"])
    const { session_id, payload } = JSON.parse(lines.split("\n")[0]!)
    expect(payload.subagent_effort).toBe("high")
    const high = requests.at(-1)!.instructions
    expect(high).toContain("## Subagent effort: high")
    expect(high).toContain("await rlm.board.claim(key)")
    await stop()
    await cli(["exec", "--session", session_id, "again"])
    expect(requests.at(-1)!.instructions).toBe(high)
    expect(await cli(["exec", "--session", session_id, "--subagent-effort", "off", "no"], 1)).toContain("new")
    await cli(["exec", "--session", session_id, '!await rlm.gather(["child task"])'])
    expect(requests.at(-1)!.instructions).toContain("## Subagent effort: medium")
    await cli(["--subagent-effort", "off", "exec", "direct"])
    expect(requests.at(-1)!.instructions).toContain("## Subagent effort: off")
    await cli(["exec", "independent"])
    expect(requests.at(-1)!.instructions).not.toContain("## Subagent effort")
    expect(requests.every(r => r.reasoning.effort === "low")).toBe(true)
    expect(readFileSync(join(home, "config.json"), "utf8")).toBe(config)
  } finally {
    mock.stop(true)
    await stop()
    rmSync(root, { recursive: true, force: true })
  }
}, 30_000)
