import { NativeAgentBinding, type AgentConfig } from "./ffi"

type WorkerInMessage =
  | { type: "configure"; id: number; config: AgentConfig }
  | { type: "reset"; id: number }
  | { type: "stream"; id: number; text: string }

declare var self: Worker

class AgentWorkerHost {
  private readonly binding = new NativeAgentBinding()

  handle(msg: WorkerInMessage): void {
    try {
      switch (msg.type) {
        case "configure":
          this.binding.configure(msg.config)
          self.postMessage({ type: "ack", id: msg.id })
          return

        case "reset":
          this.binding.reset()
          self.postMessage({ type: "ack", id: msg.id })
          return

        case "stream": {
          const text = this.binding.sendStream(msg.text, (delta) => {
            self.postMessage({ type: "delta", id: msg.id, delta })
          })
          self.postMessage({ type: "done", id: msg.id, text })
          return
        }
      }
    } catch (err) {
      self.postMessage({
        type: "error",
        id: msg.id,
        message: err instanceof Error ? err.message : String(err),
      })
    }
  }
}

const host = new AgentWorkerHost()
self.onmessage = (event: MessageEvent<WorkerInMessage>) => {
  host.handle(event.data)
}
