import { expect, test } from "bun:test"
import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"

type Item = { type?: string; role?: string; content?: string; output?: unknown; call_id?: string }
type Request = { input: Item[]; instructions: string; tools?: unknown[] }
type Reply = unknown[] | { events: unknown[] }
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
const message = (text: string, phase = "final_answer") => ({
  type: "message", role: "assistant", phase, content: [{type: "output_text", text}],
})
function call(code: string, id: string) {
  return { type: "function_call", name: "python_repl", call_id: id, id: "fc_" + id, arguments: JSON.stringify({ code }) }
}

function completed(output: unknown[], input_tokens = 100) {
  return { type: "response.completed", response: { output, usage: { input_tokens, output_tokens: 5 } } }
}

async function run(replies: Reply[], flags: string[] = []) {
  const root = mkdtempSync("/tmp/turn-harness-")
  const home = join(root, "home")
  const cwd = join(root, "work")
  mkdirSync(home)
  mkdirSync(cwd)
  writeFileSync(join(cwd, "test.png"), Buffer.from(png,"base64"))
  const requests: Request[] = []
  const server = Bun.serve({hostname: "127.0.0.1", port: 0, async fetch(req) {
    requests.push(await req.json() as Request)
    const reply = replies[requests.length - 1]
    if (!reply) return new Response("Unexpected model step", { status: 400 })
    const events = Array.isArray(reply)
      ? [...reply.map((item, output_index) => ({ type: "response.output_item.done", item, output_index })), completed(reply)]
      : reply.events
    return new Response(events.map(x => "data: " + JSON.stringify(x) + "\n\n").join(""),{headers:{"content-type":"text/event-stream"}})
  }})
  try {
    writeFileSync(join(home,"config.json"), JSON.stringify({provider:"responses",model:"fixture",base_url:server.url.origin, api_key:"mock"}))
    const proc = Bun.spawn([cliBinary,"exec","--ephemeral","-o","answer.txt",...flags,"probe"],{
      cwd,env:{
        ...process.env, HOME:root, PYLON_HOME:home,
        OPENAI_API_KEY:"mock", OPENAI_BASE_URL:server.url.origin, ANTHROPIC_API_KEY:undefined,
        PYLON_CONTEXT_WINDOW:"128000", PYLON_MAX_OUTPUT_TOKENS:"16384",
        PYLON_AUTO_COMPACT_TOKENS:"100000", PYLON_NATIVE_COMPACT:"0",
      },stdout:"pipe",stderr:"pipe",timeout:20_000,
    })
    const [out,err,code] = await Promise.all([new Response(proc.stdout).text(),new Response(proc.stderr).text(),proc.exited])
    const file = join(cwd,"answer.txt")
    expect(existsSync(join(home,"session-artifacts"))).toBe(false)
    return {out,err,code,requests,answer:existsSync(file)?readFileSync(file,"utf8"):null}
  } finally {
    server.stop(true)
    rmSync(root,{recursive:true,force:true})
  }
}

test("fresh ephemeral exec preserves displayed images on the right tool and omits binary data from trace events", async () => {
  const r = await run([[call('display.image("test.png"); print("caption")',"one"),call("print(42)","two")],[message("seen")]],["--jsonl"])
  expect(r.code,r.err).toBe(0)
  expect(r.out).not.toContain(png)
  expect(r.out).toContain('"image_count":1')
  expect(r.answer).toBe("seen")
  const tools = r.requests[1]!.input.filter(x=>x.type==="function_call_output")
  expect(tools[0]).toMatchObject({call_id:"one",output:[{type:"input_text",text:expect.stringContaining("caption")},{type:"input_image",image_url:"data:image/png;base64,"+png}]})
  expect(tools[1]).toMatchObject({call_id:"two",output:expect.stringContaining("42")})
  expect(r.requests[1]!.input.filter(i=>i.role==="user")).toHaveLength(1)
},30_000)

test("exec --gate feeds failure back, retries independently and publishes only the accepted answer", async () => {
  const r = await run([[message("provisional")],[message("passed")]],["--gate","test -f attempted || { touch attempted; echo missing >&2; exit 2; }"])
  expect(r.code,r.err).toBe(0)
  expect(r.requests[1]!.input.at(-1)).toMatchObject({role:"developer",content:expect.stringContaining("missing")})
  expect(r.out).toBe("passed\n")
  expect(r.answer).toBe("passed")
  expect(r.err).toContain("Verification 2/3: passed")
},30_000)

test("a repeatedly failing gate cannot claim success or publish -o", async () => {
  const r = await run(Array(3).fill([message("I succeeded")]),["--gate","echo failed-check >&2; exit 1"])
  expect(r.code).toBe(1)
  expect(r.err).toContain("failed-check")
  expect(r.requests).toHaveLength(3)
  expect(r.answer).toBeNull()
  expect(r.out).toBe("")
},30_000)

test("commentary continues the turn independently of empty reply recovery", async () => {
  const r = await run([[message("checking","commentary")],[],[message("result")]])
  expect(r.code,r.err).toBe(0)
  expect(r.out).toBe("result\n")
  expect(r.requests[1]!.input.some(i=>i.role==="assistant")).toBe(true)
  expect(r.err.match(/Empty model reply/g)).toHaveLength(1)
},30_000)

test("four empty completions fail exec without publishing an answer or running the gate", async () => {
  const r = await run([[],[],[],[]], ["--gate","exit 0"])
  expect(r.requests).toHaveLength(4)
  expect(r.code).toBe(1)
  expect(r.err.match(/Empty model reply/g)).toHaveLength(3)
  expect(r.err).toContain("after 3 empty reply retries")
  expect(r.err).not.toContain("Verification ")
  expect(r.answer).toBeNull()
  expect(r.out).toBe("")
},30_000)

test("reasoning-only and whitespace retries keep the prior tool result exactly once", async () => {
  const r = await run([
    [call("print(12345)", "once")],
    [{ type: "reasoning", encrypted_content: "discard-me", summary: [{ type: "summary_text", text: "thinking" }] }],
    [message(" \n\t　")],
    [message("recovered")],
  ], ["--jsonl", "--gate", "exit 0"])
  expect(r.code,r.err).toBe(0)
  expect(r.answer).toBe("recovered")
  expect(r.requests).toHaveLength(4)
  expect(r.out.match(/"type":"ptc.exec_start"/g)).toHaveLength(1)
  expect(r.out.match(/Verification \d\/3: running/g)).toHaveLength(1)
  expect(r.out.match(/"reset_stream":true/g)).toHaveLength(2)
  for (const request of r.requests.slice(1)) {
    expect(request.input).toEqual(r.requests[1]!.input)
    expect(request.input.filter(i => i.role === "user")).toHaveLength(1)
    expect(request.input.filter(i => i.type === "function_call_output")).toEqual([
      expect.objectContaining({ call_id: "once", output: expect.stringContaining("12345") }),
    ])
  }
},30_000)

test("a heavy empty reply compacts once and preserves completed tool groups", async () => {
  const heavy = { events: [completed([], 64_000)] }
  const r = await run([
    [call("print(42)", "once")], heavy, [message("portable summary")], heavy, [message("finished")],
  ], ["--jsonl"])
  expect(r.code,r.err).toBe(0)
  expect(r.answer).toBe("finished")
  expect(r.requests).toHaveLength(5)
  expect(r.requests.filter(req => !req.tools)).toHaveLength(1)
  expect(r.requests[2]!.instructions).toContain("You compress coding-agent conversations")
  expect(r.out.match(/"type":"ptc.exec_start"/g)).toHaveLength(1)
  for (const req of r.requests.slice(3)) {
    expect(JSON.stringify(req.input)).toContain("portable summary")
    expect(req.input.filter(i => i.type === "function_call_output")).toEqual([
      expect.objectContaining({ call_id: "once", output: expect.stringContaining("42") }),
    ])
  }
},30_000)

test("an empty compaction summary keeps the original history and the remaining retry budget", async () => {
  const heavy = { events: [completed([], 110_000)] }
  const r = await run([heavy, [], heavy, [message("recovered")]], ["--jsonl"])
  expect(r.code,r.err).toBe(0)
  expect(r.answer).toBe("recovered")
  expect(r.out).toContain("Empty reply compaction failed")
  expect(r.requests).toHaveLength(4)
  expect(r.requests[1]!.tools).toBeUndefined()
  expect(r.requests[2]!.input).toEqual(r.requests[0]!.input)
  expect(r.requests[3]!.input).toEqual(r.requests[0]!.input)
},30_000)

test("a length stop discards streamed text and a completed call without running or retrying it", async () => {
  const r = await run([{ events: [
    { type: "response.output_text.delta", delta: "partial" },
    { type: "response.output_item.done", output_index: 1, item: call("print(99)", "cut") },
    { type: "response.incomplete", response: { incomplete_details: { reason: "max_output_tokens" } } },
  ] }], ["--jsonl", "--gate", "exit 0"])
  expect(r.requests).toHaveLength(1)
  expect(r.code).toBe(1)
  expect(r.err).toContain("output token limit (max_output_tokens)")
  expect(r.out).toContain('"outcome":"failed"')
  expect(r.out).not.toContain('"type":"ptc.exec_start"')
  expect(r.out).not.toContain('"type":"llm.text_done"')
  expect(r.out).not.toContain("Verification ")
  expect(r.answer).toBeNull()
},30_000)
