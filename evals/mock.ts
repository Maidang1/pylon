// Script just the model boundary. The actual daemon, permission policy, Python
// kernel, host edit and second Responses request must all work for smoke to pass.
export const smokeCell = 'edit.replace("page.ts", "size || fallback", "size ?? fallback")'

export function mockResponses() {
  let requests = 0
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      if (req.method !== "POST" || new URL(req.url).pathname !== "/v1/responses") return new Response(null, { status: 404 })
      const { input } = await req.json() as { input: { type?: string; call_id?: string }[] }
      const last = input.at(-1)
      const events: unknown[] = []
      requests++
      if (requests === 1) {
        const item = { type: "function_call", name: "python_repl", id: "fc_edit", call_id: "call_edit", arguments: "" }
        events.push({ type: "response.output_item.added", item })
        events.push({ type: "response.output_item.done", item: { ...item, arguments: JSON.stringify({ code: smokeCell }) } })
      } else if (requests === 2 && last?.type === "function_call_output" && last.call_id === "call_edit") {
        events.push({ type: "response.output_text.delta", delta: "RESULT: DONE" })
      } else {
        return Response.json({ error: { message: "Expected one tool round trip" } }, { status: 400 })
      }
      events.push({ type: "response.completed", response: {} })
      return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), {
        headers: { "Content-Type": "text/event-stream" },
      })
    },
  })
  return {
    baseUrl: server.url.origin + "/v1",
    close() { server.stop(true) },
  }
}
