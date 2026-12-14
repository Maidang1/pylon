import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("a transient model failure emits one ordered retry episode with the real delay", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    await c.request("abort_retry")
    const { seen } = await c.request("prompt_and_wait", { message: "503" })
    expect(calls).toHaveLength(2)
    expect(seen.filter(e => e.type.startsWith("auto_retry"))).toEqual([
      expect.objectContaining({ type: "auto_retry_start", attempt: 1, maxAttempts: 2, delayMs: 250, errorMessage: expect.stringContaining("fixture transient") }),
      { type: "auto_retry_end", attempt: 1, success: true },
    ])
    expect((await c.request("get_connection_state")).data.retryAttempt).toBe(0)
  })
}, 35_000)

for (const phase of ["backoff", "stream"]) {
  test(`abort_retry cancels only the current retry during ` + phase, async () => {
    await isolated(async ({ home, origin, connect, calls, release }) => {
      const config = join(home, "config.json")
      let requests = 0
      const proxy = Bun.serve({
        hostname: "127.0.0.1", port: 0,
        async fetch(req) {
          const path = new URL(req.url).pathname
          if (req.method !== "POST") return fetch(origin + path)
          const raw = await req.text()
          if (++requests === 1) return Response.json({ error: { message: "slow down" } }, {
            status: 503, headers: { "retry-after-ms": phase === "stream" ? "10" : "5000" },
          })
          return fetch(origin + path, { method: "POST", body: raw, signal: req.signal })
        },
      })
      try {
        writeFileSync(config, JSON.stringify({ ...JSON.parse(readFileSync(config, "utf8")), base_url: proxy.url.origin + "/v1" }))
        const c = connect(daemon)
        await c.request("prompt", { message: "wait" })
        await c.until("auto_retry_start")
        if (phase === "stream") await c.until("message_update")
        expect((await c.request("get_connection_state")).data.retryAttempt).toBe(1)
        const stopped = await c.request("abort_retry")
        const events = stopped.seen.some(row => row.type === "agent_end") ? stopped.seen :
          [...stopped.seen, ...(await c.until("agent_end")).seen]
        expect(events.filter(row => row.type === "auto_retry_end")).toEqual([
          { type: "auto_retry_end", attempt: 1, success: false, finalError: "Retry cancelled", aborted: true },
        ])
        expect(requests).toBe(phase === "stream" ? 2 : 1)
        release()
        await c.request("prompt_and_wait", { message: "normal" })
        expect(calls.at(-1)?.input.at(-1).content).toBe("normal")
        expect((await c.request("get_connection_state")).data.retryAttempt).toBe(0)
      } finally {
        release()
        proxy.stop(true)
      }
    })
  }, 35_000)
}
