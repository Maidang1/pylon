import { expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Item = { role?: string; content?: string }
async function run(args: string[], delayMs = 0) {
  const root = mkdtempSync("/tmp/pylon-autonomous-")
  const home = join(root, "home")
  const cwd = join(root, "work")
  mkdirSync(home)
  mkdirSync(cwd)
  const requests: Item[][] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      requests.push((await req.json() as { input: Item[] }).input)
      if (delayMs) await Bun.sleep(delayMs)
      if (requests.length > 5) return new Response("Unexpected extra step", { status: 400 })
      const events = [
        { type: "response.output_text.delta", delta: "answer " + requests.length },
        { type: "response.completed", response: { usage: {
          input_tokens: 10, output_tokens: 2, input_tokens_details: { cached_tokens: 8 },
        } } },
      ]
      return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), {
        headers: { "content-type": "text/event-stream" },
      })
    },
  })
  try {
    writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "mock", base_url: mock.url.origin, model: "fixture" }))
    const proc = Bun.spawn([cliBinary, ...args, "--ephemeral", "-o", "answer", "Build it"], {
      env: { ...process.env, HOME: root, PYLON_HOME: home, OPENAI_API_KEY: "mock", OPENAI_BASE_URL: mock.url.origin, ANTHROPIC_API_KEY: undefined },
      cwd, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 20_000,
    })
    const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
    const file = (name: string) => existsSync(join(cwd, name)) ? readFileSync(join(cwd, name), "utf8") : null
    return { code, out, err, requests, log: file("checks"), answer: file("answer") }
  } finally {
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}

test("autonomous runs gates in order, repairs on the same transcript and emits one terminal outcome", async () => {
  const r = await run([
    "--autonomous-gate", "printf A >> checks", "--mode", "json", "-p", "--autonomous",
    "--autonomous-gate", "test -f attempted || { touch attempted; echo missing >&2; exit 7; }",
    "--autonomous-gate", "printf B >> checks", "--autonomous-gate-retries", "1", "--autonomous-max-turns", "2",
  ])
  expect(r.code, r.err + r.out).toBe(0)
  expect(r.log).toBe("AAB")
  expect(r.requests).toHaveLength(2)
  const prompt = r.requests[1]!.at(-1)?.content
  expect(r.requests[1]!.at(-1)).toMatchObject({ role: "user", content: expect.stringContaining("[autonomous-continuation: gate-failed]") })
  expect(prompt).toContain("missing")
  expect(prompt).toContain("exited with code 7")
  expect(r.answer).toBe("answer 2")
  const events = r.out.trim().split("\n").map(line => JSON.parse(line))
  expect(events.filter(e => e.type === "turn.finished")).toHaveLength(1)
  expect(events.find(e => e.type === "turn.outcome")?.payload.autonomous).toMatchObject({
    reason: "gatePassed", tokens_used: 8, turns_used: 2, continuations_used: 1,
  })
}, 30_000)

test("autonomous limits count additional prompts separately from assistant messages and cached input", async () => {
  for (const [option, limit, reason, calls] of [
    ["max-continuations", "1", "maxContinuations", 2],
    ["max-turns", "1", "maxTurns", 1],
    ["max-tokens", "8", "maxTokens", 2],
    ["timeout-ms", "30", "timeoutMs", 1],
  ] as const) {
    const r = await run(["-p", "--autonomous-" + option, limit], option === "timeout-ms" ? 100 : 0)
    expect(r.code, r.err).toBe(1)
    expect(r.requests).toHaveLength(calls)
    expect(r.err).toContain(reason + " reached")
    expect(r.out).toBe("answer " + calls + "\n")
    expect(r.answer).toBeNull()
    if (calls > 1) expect(r.requests[1]!.at(-1)?.content).toStartWith("[autonomous-continuation]")
  }
}, 60_000)

test("a timed out autonomous gate cannot turn a confident answer into a successful exit", async () => {
  const r = await run(["--autonomous", "exec", "--autonomous-gate", "sleep 15; echo late > checks",
    "--autonomous-gate-retries", "1", "--autonomous-gate-timeout-ms", "100"])
  expect(r.code).toBe(1)
  expect(r.err).toContain("still failing after attempt 2/1: timed out")
  expect(r.requests).toHaveLength(2)
  expect(r.log).toBeNull()
  expect(r.answer).toBeNull()
}, 30_000)

test("interactive autonomous launch sends its initial message once and actually drives a repair", async () => {
  await withSessionDaemon(async f => {
    const marker = join(f.ws, "gate-passed")
    const proc = Bun.spawn([cliBinary, "--autonomous-gate", "test -f first && touch gate-passed || { touch first; exit 1; }",
      "--autonomous-max-continuations", "1", "Repair the fixture"], {
      cwd: f.ws, env: {
        ...process.env, PYLON_HOME: f.home, PYLON_DAEMON_BIN: f.bin, PYLON_SOCK: join(f.home, "../daemon.sock"),
        TERM: "xterm-256color", COLORTERM: "truecolor",
      },
      terminal: { cols: 125, rows: 35, data() {} }, timeout: 15_000,
    })
    try {
      const start = Date.now()
      while (!existsSync(marker) && proc.exitCode === null && Date.now() - start < 12_000) await Bun.sleep(30)
      expect(existsSync(marker), JSON.stringify(f.modelInputs)).toBe(true)
      expect(f.modelInputs).toHaveLength(2)
      expect(f.modelInputs[0]!.at(-1)?.content).toBe("Repair the fixture")
      expect(f.modelInputs[1]!.at(-1)?.content).toContain("[autonomous-continuation: gate-failed]")
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
    }
  })
}, 25_000)
