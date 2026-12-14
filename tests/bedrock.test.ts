import { expect, test } from "bun:test"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Body = Record<string, any>
type Call = { path: string, headers: Headers, body: Body }
function frame(type: string, payload: Body, exception = false) {
  const headers = Buffer.concat([
    [":message-type", exception ? "exception" : "event"],
    [exception ? ":exception-type" : ":event-type", type],
    [":content-type", "application/json"],
  ].map(([name, value]) => Buffer.concat([
    Buffer.from([name!.length]), Buffer.from(name!), Buffer.from([7, 0, value!.length]), Buffer.from(value!),
  ])))
  const data = Buffer.from(JSON.stringify(payload))
  const buf = Buffer.alloc(16 + data.length + headers.length)
  buf.writeUInt32BE(buf.length)
  buf.writeUInt32BE(headers.length, 4)
  buf.writeUInt32BE(Bun.hash.crc32(buf.subarray(0, 8)), 8)
  headers.copy(buf, 12)
  data.copy(buf, 12 + headers.length)
  buf.writeUInt32BE(Bun.hash.crc32(buf.subarray(0, -4)), buf.length - 4)
  return buf
}

const start = frame("messageStart", {role: "assistant"})
const stop = (stopReason: string) => frame("messageStop", {stopReason})
const delta = (contentBlockIndex: number, delta: Body) => frame("contentBlockDelta", {contentBlockIndex, delta})
const close = (contentBlockIndex: number) => frame("contentBlockStop", {contentBlockIndex})
const usage = frame("metadata", {usage: {inputTokens: 17, cacheReadInputTokens: 5, cacheWriteInputTokens: 1, outputTokens: 3}})
const tool = [
  frame("contentBlockStart", {contentBlockIndex: 1, start: {toolUse: {name: "python_repl", toolUseId: "call_1"}}}),
  delta(1, {toolUse: {input: '{"code":"print('}}),
  delta(1, {toolUse: {input: '6 * 7)"}'}}), close(1),
]
const answer = [start, delta(0, {text: "complete"}), close(0), stop("end_turn"), usage]

async function run(reply: (n: number) => Buffer[], signed = false) {
  const calls: Call[] = []
  const mock = Bun.serve({hostname: "127.0.0.1", port: 0, async fetch(req) {
    calls.push({path: new URL(req.url).pathname, headers: req.headers, body: await req.json() as Body})
    const bytes = Buffer.concat(reply(calls.length))
    return new Response(new ReadableStream({start(ctrl) {
      for (let i = 0; i < bytes.length; i += 13) ctrl.enqueue(bytes.subarray(i, i + 13))
      ctrl.close()
    }}), {headers: {"content-type": "application/vnd.amazon.eventstream"}})
  }})
  try {
    const events: Body[] = []
    await withSessionDaemon(async f => {
      const config = await f.request("config.set", {provider: "bedrock", base_url: mock.url.origin, model: "us.anthropic.claude-sonnet-4-6:0",
        api_key: signed ? "" : "mock-bearer", reasoning_effort: "high"}, "config.snapshot")
      expect(config.payload.has_api_key).toBe(true)
      await f.snapshot("session.create", {session_id: "bedrock"})
      await f.request("mode.set", {mode: "full_access"}, "mode.changed")
      await Promise.all([f.waitForIdle(15_000), f.request("prompt.submit", {text: "calculate"}, "turn.accepted")])
      events.push(...f.replay)
    }, {
      AWS_ENDPOINT_URL_BEDROCK_RUNTIME: mock.url.origin, AWS_REGION: "us-west-2",
      AWS_ACCESS_KEY_ID: "fixture-access", AWS_SECRET_ACCESS_KEY: "fixture-secret",
      AWS_SESSION_TOKEN: "fixture-session", AWS_BEARER_TOKEN_BEDROCK: "",
    })
    return { calls, events }
  } finally { mock.stop(true) }
}

test("Bedrock ConverseStream replays signed reasoning and one Python result after fragmented input", async () => {
  const {calls, events} = await run(n => n > 1 ? answer : [
    start, delta(0, {reasoningContent: {text: "think"}}),
    delta(0, {reasoningContent: {signature: "sig"}}), close(0), ...tool, stop("tool_use"), usage,
  ])
  expect(calls).toHaveLength(2)
  const first = calls[0]!
  expect(first.path).toBe("/model/us.anthropic.claude-sonnet-4-6%3A0/converse-stream")
  expect(first.headers.get("authorization")).toBe("Bearer mock-bearer")
  expect(first.headers.get("accept")).toBe("application/vnd.amazon.eventstream")
  expect(first.headers.get("x-amz-security-token")).toBeNull()
  expect(first.body.toolConfig.tools[0].toolSpec.name).toBe("python_repl")
  expect(first.body.additionalModelRequestFields.output_config.effort).toBe("high")
  expect(first.body.messages.at(-1).content).toEqual([{text:"calculate"}])
  const messages = calls[1]!.body.messages
  expect(messages.at(-2).content).toEqual([
    {reasoningContent: {reasoningText: {text: "think", signature: "sig"}}},
    {toolUse: {toolUseId: "call_1", name:"python_repl", input:{code:"print(6 * 7)"}}},
  ])
  expect(messages.at(-1).content[0].toolResult.toolUseId).toBe("call_1")
  expect(messages.at(-1).content[0].toolResult.content[0].text).toContain("42")
  expect(events.filter(e => e.type === "ptc.exec_end")).toHaveLength(1)
  expect(events.find(e => e.type === "llm.text_done")?.payload.text).toBe("complete")
}, 30_000)

test("Bedrock uses regional SigV4 with temporary credentials only when no bearer is set", async () => {
  const {calls, events} = await run(() => answer, true)
  expect(calls).toHaveLength(1)
  const headers = calls[0]!.headers
  expect(headers.get("authorization")).toMatch(/^AWS4-HMAC-SHA256 Credential=fixture-access\/\d{8}\/us-west-2\/bedrock\/aws4_request,/)
  expect(headers.get("x-amz-date")).toMatch(/^\d{8}T\d{6}Z$/)
  expect(headers.get("x-amz-security-token")).toBe("fixture-session")
  for (const value of ["fixture-access", "fixture-secret", "fixture-session"]) expect(JSON.stringify(events)).not.toContain(value)
  expect(events.find(e => e.type === "llm.text_done")?.payload.text).toBe("complete")
}, 30_000)

test("Bedrock never runs a partial tool on length, checksum or provider failures", async () => {
  const damaged = Buffer.from(stop("tool_use"))
  damaged[damaged.length - 1] = damaged[damaged.length - 1]! ^ 1
  for (const [last, reason] of [
    [stop("max_tokens"), "output token limit"], [damaged, "InvalidMessageChecksum"],
    [frame("validationException", {message:"bad input mock-bearer"}, true), "bad input"],
  ] as const) {
    const {calls, events} = await run(() => [start, ...tool, last])
    expect(calls).toHaveLength(1)
    expect(events.some(e => e.type === "ptc.exec_end")).toBe(false)
    expect(events.some(e => e.type === "error" && e.payload.message.includes(reason))).toBe(true)
    expect(JSON.stringify(events)).not.toContain("mock-bearer")
  }
}, 30_000)
