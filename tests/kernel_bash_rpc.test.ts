import { expect, test } from "bun:test"
import { isolated, type Frame } from "./fixtures/prime-rpc"

async function eventually<T>(read: () => Promise<T>, ready: (value: T) => boolean) {
  const deadline = Date.now() + 8_000
  for (;;) {
    const value = await read()
    if (ready(value)) return value
    if (Date.now() > deadline) throw Error("Kernel bash did not settle: " + JSON.stringify(value))
    await Bun.sleep(25)
  }
}

test("native kernel.bash controls the real group while its creating cell is awaiting it", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(["rpc"])
    const session_id = "bash-running"
    c.send({ type: "session.create", payload: { session_id } })
    await c.until("session.snapshot")
    c.send({ type: "mode.set", payload: { mode: "full_access" } })
    await c.until("mode.changed")
    const control = async (action: string, fields: Frame = {}) => {
      c.send({ type: "kernel.bash", payload: { action, ...fields } })
      const { frame, seen } = await c.until("kernel.bash_result")
      expect(frame).toMatchObject({ seq: 0, session_id, payload: { action } })
      return { payload: frame.payload, seen }
    }
    expect((await control("count")).payload.count).toBe(0)
    c.send({ type: "kernel.bash", payload: { action: "list" } })
    expect((await c.until("error")).frame.payload.message).toBe("Kernel is not running")
    // Only the test setup runs an explicit local cell. Controls never submit input.
    c.send({ type: "prompt.submit", payload: { text:
      '!result = await rlm.bash("echo first; echo second >&2; sleep 25")\nassert result.exit_code != 0' } })
    await c.until("ptc.kernel_started")
    const row = await eventually(async () => (await control("list")).payload.activities[0], x => !!x)
    expect(row).toMatchObject({ status: "running", persistent: false, exitCode: null })
    expect(row.pid).toBeGreaterThan(0)
    const activity_id = row.id
    expect((await control("count")).payload.count).toBe(1)
    expect((await control("kill", { activity_id: String(row.pid) })).payload.error).toContain("Unknown")
    const tail = await eventually(async () => (await control("tail", { activity_id, lines: 1 })).payload,
      x => x.tail === "second")
    expect(tail.activity_id).toBe(activity_id)
    const kill = await control("kill", { activity_id })
    expect(kill.payload).toMatchObject({ activity_id, killed: true })
    const end = kill.seen.find(x => x.type === "ptc.exec_end") ?? (await c.until("ptc.exec_end")).frame
    expect(end.payload.ok, end.payload.error).toBeTrue()
    expect((await control("count")).payload.count).toBe(0)
    expect((await control("kill", { activity_id })).payload).toMatchObject({ activity_id, killed: false })
    expect(calls).toHaveLength(0)
  })
}, 45_000)

test("Prime daemon lists, tails, counts and stops a session's surviving Bash group by opaque ID", async () => {
  await isolated(async ({ connect, calls }) => {
    const session_id = "bash-owner"
    const native = connect(["rpc"])
    native.send({ type: "session.create", payload: { session_id } })
    await native.until("session.snapshot")
    native.send({ type: "mode.set", payload: { mode: "full_access" } })
    await native.until("mode.changed")
    const c = connect(["rpc", "--prime", "--daemon", "--session", session_id])
    const list = "list_kernel_bash", tail = "tail_kernel_bash", kill = "kill_kernel_bash"
    expect((await c.request(list, {}, false)).frame.error).toBe("Kernel is not running")
    // Consuming the foreground result does not reap the remaining process group.
    native.send({ type: "prompt.submit", payload: { text: String.raw`!job = rlm.bash("echo one; echo two >&2; sleep 25 &")
assert (await job).exit_code == 0 and job.running` } })
    const end = await native.until("ptc.exec_end")
    expect(end.frame.payload.ok, end.frame.payload.error).toBeTrue()
    await native.until("turn.finished")
    const rows = async () => (await c.request(list)).data.activities
    const [row] = await rows()
    expect(row).toMatchObject({ status: "running", command: "echo one; echo two >&2; sleep 25 &", persistent: false })
    expect(row.durationMs).toBeGreaterThanOrEqual(0)
    expect(Date.parse(row.startedAt)).toBeGreaterThan(0)
    const activityId = row.id
    expect(activityId).toMatch(/^[a-f0-9]{32}$/)
    await c.request(list, { activeSessionId: "unrelated" }, false)
    for (const lines of [0, 201, -1, 1.5, true, "1", null]) await c.request(tail, { activityId, lines }, false)
    await c.request(kill, { pid: row.pid }, false)
    await c.request(kill, { activityId: String(row.pid) }, false)
    // Killing the process group may race bash's own "Terminated" job notice
    // into stderr; it is legitimate output, not part of the script.
    const strip = (s: string) => s.replace(/^\/bin\/bash: line \d+: \d+ Terminated: \d+\s+.*\n?/m, "").trimEnd()
    expect(strip((await c.request(tail, { activityId, lines: 1 })).data.tail)).toBe("two")
    const jobs = async () => (await c.request("wait_for_headless_completion")).data.outstandingBackgroundJobs
    expect(await jobs()).toBe(1)
    expect((await c.request(kill, { activityId })).data).toEqual({ id: activityId, killed: true })
    await eventually(rows, x => x[0].status === "finished")
    expect(await jobs()).toBe(0)
    const finalTail = (await c.request(tail, { activityId })).data
    expect(finalTail.id).toBe(activityId)
    expect(strip(finalTail.tail)).toBe("one\ntwo")
    expect((await c.request(kill, { activityId })).data).toEqual({ id: activityId, killed: false })
    expect(calls).toHaveLength(0)
  })
}, 45_000)
