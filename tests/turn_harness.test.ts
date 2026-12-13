import { expect, test } from "bun:test"
import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"

type Item = { type?: string; role?: string; content?: string; output?: unknown; call_id?: string }
type Request = { input: Item[]; instructions: string }
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
const message = (text: string, phase = "final_answer") => ({
  type: "message", role: "assistant", phase, content: [{type: "output_text", text}],
})
function call(code: string, id: string) {
  return { type: "function_call", name: "python_repl", call_id: id, id: "fc_" + id, arguments: JSON.stringify({ code }) }
}

async function run(replies: unknown[][], flags: string[] = []) {
  const root = mkdtempSync("/tmp/turn-harness-")
  const home = join(root, "home")
  const cwd = join(root, "work")
  mkdirSync(home)
  mkdirSync(cwd)
  writeFileSync(join(cwd, "test.png"), Buffer.from(png,"base64"))
  const requests: Request[] = []
  const server = Bun.serve({hostname: "127.0.0.1", port: 0, async fetch(req) {
    requests.push(await req.json() as Request)
    const items = replies[requests.length - 1]
    if (!items) return new Response("Unexpected model step", { status: 400 })
    const events: unknown[] = items.map((item, output_index) => ({ type: "response.output_item.done", item, output_index }))
    events.push({type:"response.completed",response:{output: items,usage:{input_tokens:100,output_tokens:5}}})
    return new Response(events.map(x => "data: " + JSON.stringify(x) + "\n\n").join(""),{headers:{"content-type":"text/event-stream"}})
  }})
  try {
    writeFileSync(join(home,"config.json"), JSON.stringify({provider:"responses",model:"fixture",base_url:server.url.origin, api_key:"mock"}))
    const proc = Bun.spawn([cliBinary,"exec","--ephemeral","-o","answer.txt",...flags,"probe"],{
      cwd,env:{...process.env, HOME:root, PYLON_HOME:home},stdout:"pipe",stderr:"pipe",timeout:20_000,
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

test("commentary continues the turn and an empty completion fails", async () => {
  const r = await run([[message("checking","commentary")],[message("result")]])
  expect(r.code,r.err).toBe(0)
  expect(r.out).toBe("result\n")
  expect(r.requests[1]!.input.some(i=>i.role==="assistant")).toBe(true)
  const empty = await run([[]])
  expect(empty.code).toBe(1)
  expect(empty.answer).toBeNull()
},45_000)
