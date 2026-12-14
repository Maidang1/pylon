import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type Request = {input: Array<{role?:string,content?:string}>}
type Job = {id:string, status:string, label:string, next_at_ms:number|null}
type State = {quota?: {job:string|null,count:number,at_ms:number}|null, schedules:Job[], goal?:{status:string, turns_used:number, reason:string}}
const sid = "quota-check"

async function exercise(rules:Record<string, unknown>, recoverAt:number, check:(f:Fixture, calls:Request[], state:()=>State)=>Promise<void>) {
  const calls: Request[] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    calls.push(await req.json() as Request)
    if (calls.length < recoverAt) return new Response("rate limited", {status:429, headers:{"Retry-After":"120"}})
    const events = [
      {type:"response.output_text.delta",delta:"Recovered [GOAL_COMPLETE]".replace(" ", "\n")},
      {type:"response.completed",response:{usage:{input_tokens:11,output_tokens:5}}},
    ]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""),{headers:{"content-type":"text/event-stream"}})
  }})
  try {
    await withSessionDaemon(async f => {
      const configPath = join(f.home,"config.json")
      const config = JSON.parse(readFileSync(configPath,"utf8"))
      config.retry = {provider:{waitForUsage:rules}}
      writeFileSync(configPath,JSON.stringify(config))
      await f.request("config.set",{base_url:mock.url.origin,api_key:"local-quota-test"},"config.snapshot")
      await f.snapshot("session.create",{session_id:sid})
      const state = ():State => JSON.parse(readFileSync(join(f.home,"session-artifacts",sid,"long-tasks.json"),"utf8"))
      await check(f,calls,state)
    })
  } finally { mock.stop(true) }
}

async function submit(f:Fixture,text:string) {
  await Promise.all([f.waitForIdle(), f.request("prompt.submit",{text},"turn.accepted")])
}

async function until(match:()=>boolean) {
  for (let i=0; i<240; i++) {
    if (match()) return
    await Bun.sleep(50)
  }
  throw Error("Quota transition did not complete")
}

test("a reported reset becomes a single durable wake and the retry keeps prior context", async () => {
  await exercise({ maxPauseMs:3000 }, 2, async (f,calls,state) => {
    await submit(f,"resume from here")
    expect(calls).toHaveLength(1)
    expect(state()).toMatchObject({quota:{count:1},schedules:[{status:"scheduled",label:"quota-resume"}]})
    expect(JSON.stringify(state())).not.toContain("local-quota-test")
    await f.restart()
    await f.snapshot("session.attach",{session_id:sid})
    await until(()=>state().schedules[0]?.status==="completed")
    expect(calls).toHaveLength(2)
    expect(calls[1]?.input.filter(x=>x.content==="resume from here")).toHaveLength(1)
    expect(calls[1]?.input.at(-1)?.content).toContain("provider_quota_resumed")
    expect(state().quota).toBeFalsy()
  })
}, 30_000)

test("quota retries respect cancellation, later model changes and disabled waiting", async () => {
  await exercise({ maxPauseMs:1600 }, 3, async(f,calls,state) => {
    await submit(f,"cancel this")
    const id = state().schedules[0]!.id
    await f.request("schedule.remove",{id,request_id:"cancel"},"long_tasks.result")
    expect(state().quota).toBeFalsy()
    await submit(f,"new task")
    await f.request("config.set",{model:"changed"},"config.snapshot")
    await until(()=>state().schedules[0]?.status==="cancelled")
    expect(calls).toHaveLength(2)
  })
  await exercise({ pauseUntilReset:false }, 2, async(f,calls) => {
    await submit(f,"do not resume")
    expect(calls).toHaveLength(1)
    expect(f.replay.some(ev=>ev.type==="error" && String(ev.payload.message).includes("429"))).toBe(true)
    expect((await f.request("long_tasks.get",{request_id:"probe"},"long_tasks.result")).payload.state.schedules).toEqual([])
  })
}, 30_000)

test("the quota episode budget stops repeated errors without duplicating jobs",async()=>{
  await exercise({ maxPauseMs:350,maxParks:2 }, 4,async(f,calls,state)=>{
    await submit(f,"bounded retries")
    await until(()=>state().schedules[0]?.status==="failed")
    expect(state().schedules).toHaveLength(1)
    expect(state().quota).toBeFalsy()
    expect(calls).toHaveLength(3)
  })
}, 25_000)

test("a waiting goal keeps its original gate and budgets across the provider reset",async()=>{
  await exercise({maxPauseMs:1200},2,async(f,calls,state)=>{
    await f.request("goal.set",{objective:"finish the check",max_turns:3,max_seconds:45,gate:"exit 0",request_id:"goal"},"long_tasks.result")
    await until(()=>state().quota?.count===1)
    expect(state().goal?.status).toBe("active")
    expect(state().schedules).toHaveLength(0)
    await until(()=>state().goal?.status==="completed")
    expect(calls).toHaveLength(2)
    expect(state().goal).toMatchObject({turns_used:2,reason:"User quality gate passed"})
    expect(state().quota).toBeFalsy()
  })
},30_000)
