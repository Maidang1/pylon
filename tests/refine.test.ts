import { expect, test } from "bun:test"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Proposal = { id: string; target: string; diff: string; entry_id: string; kind: string; action: string }
type Revision = { id: string; target: string; scope: string; restored: boolean; rollbackOf?: string }

test("review structured harness changes, reject by ID, inspect applied notes and undo across restart", async () => {
  let edits: Record<string, unknown>[] = []
  const calls: { instructions: string; input: { content?: string }[] }[] = []
  const model = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as typeof calls[number]
    calls.push(body)
    const delta = body.instructions.includes("Review the trajectory")
      ? JSON.stringify({ summary: "Reusable lessons", rationale: "Seen twice", expectedOutcome: "Verify next run", edits })
      : "answer: " + body.input.at(-1)?.content
    const events = [{ type: "response.output_text.delta", delta },
      { type: "response.completed", response: { usage: { input_tokens: 1, output_tokens: 1 } } }]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  try {
    await withSessionDaemon(async ({ request, snapshot, prompt, restart, waitForIdle }) => {
      await request("config.set", { base_url: model.url.href + "v1", api_key: "test" }, "config.snapshot")
      const session_id = "refine-local"
      await snapshot("session.create", { session_id })
      await prompt("save the observed test convention")
      const inspect = async () => String((await request("prompt.inspect", {}, "prompt.instructions")).payload.text)
      const history = async () => (await request("refine.history", {}, "refine.revisions")).payload.revisions as Revision[]
      const propose = async (global = false) =>
        (await request("refine.run", { global }, "harness.refine_proposal")).payload.proposals as Proposal[]
      const approve = async (id: string) => request("refine.apply", { id, target: "/ignored", content: "ignored" }, "skills.state")
      edits = [
        { action: "create", kind: "prompt", id: "style", title: "Review style", content: "NOTE-USE-TEST-OUTPUT" },
        { action: "create", kind: "memory", id: "project", title: "Project", content: "LOCAL-ONLY-FACT" },
        { action: "create", kind: "subagent", id: "reader", title: "Reader", content: "READ-ONLY-AGENT" },
        { action: "create", kind: "skill", id: "square", title: "Root", content: "Use math.sqrt", reference: { type: "python", import: "math", callable: "sqrt" }, arguments: { x: "number" } },
        { action: "create", kind: "prompt", id: "no", title: "Reject me", content: "REJECT-ME" },
        { action: "create", kind: "prompt", id: "base_system_prompt", title: "Invalid", content: "unsafe" },
        { action: "create", kind: "skill", id: "empty", title: "No reference", content: "invalid" },
        { action: "create", kind: "memory", scope: "global", id: "mismatch", title: "Wrong scope", content: "invalid" },
      ]
      const proposals = await propose()
      expect(proposals.map(p => p.entry_id)).toEqual(["style", "project", "reader", "square", "no"])
      expect(proposals[3]!.diff).toContain("sqrt")
      expect(await history()).toEqual([])
      expect(await inspect()).not.toContain("NOTE-USE-TEST-OUTPUT")
      await request("refine.reject", { id: proposals[4]!.id }, "system.notice")
      expect((await request("refine.apply", { id: proposals[4]!.id }, "error")).payload.message).toContain("Unknown")
      for (const proposal of proposals.slice(0, 4).reverse()) await approve(proposal.id)
      const applied = await inspect()
      expect(applied.split("NOTE-USE-TEST-OUTPUT")).toHaveLength(2)
      expect(applied).toContain("LOCAL-ONLY-FACT")
      expect(applied).not.toContain("REJECT-ME")
      await prompt("next turn")
      expect(calls.at(-1)!.instructions.split("NOTE-USE-TEST-OUTPUT")).toHaveLength(2)
      const [child] = await Promise.all([
        request("prompt.submit", { text: '!result = await rlm.spawn("read", agent="reader", background=False)\nprint(result)' }, "ptc.exec_end"),
        waitForIdle(),
      ])
      expect(child.payload.error || child.payload.ok).toBe(true)
      expect(calls.some(c => c.instructions.includes("READ-ONLY-AGENT") && !c.instructions.includes("LOCAL-ONLY-FACT") && c.input.at(-1)?.content?.includes("read"))).toBe(true)
      edits = [{ action: "create", kind: "memory", id: "project", title: "Stable", content: "SHARED-FACT" }]
      await approve((await propose(true))[0]!.id)
      const rows = await history()
      expect(rows.length).toBe(5)
      const id = rows.find(r => r.target === "local/prompt/style")!.id
      await restart()
      await snapshot("session.attach", { session_id })
      await request("rpc.flush", { request_id: "restored" }, "rpc.flushed")
      const undo = (await request("refine.rollback", { id, preview: true }, "harness.refine_proposal")).payload.proposals as Proposal[]
      expect(undo[0]!.action).toBe("delete")
      expect(await inspect()).toContain("NOTE-USE-TEST-OUTPUT")
      await approve(undo[0]!.id)
      expect(await inspect()).not.toContain("NOTE-USE-TEST-OUTPUT")
      expect((await history()).find(r => r.id === id)?.restored).toBe(true)
      expect((await history()).some(r => r.rollbackOf === id)).toBe(true)
      expect((await request("refine.rollback", { id }, "error")).payload.message).toContain("AlreadyRestored")
      await snapshot("session.create", { session_id: "refine-another" })
      expect(await inspect()).toContain("SHARED-FACT")
      expect(await inspect()).not.toContain("LOCAL-ONLY-FACT")
      expect((await history()).map(r => r.scope)).toEqual(["global"])
    })
  } finally { model.stop(true) }
}, 45_000)
