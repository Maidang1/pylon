import { NativeAgentBinding, type AgentConfig } from "./ffi"

export type { AgentConfig }

/** 同步进程内 Agent 客户端 */
export class SyncAgent {
  constructor(private readonly binding = new NativeAgentBinding()) {}

  version(): string {
    return this.binding.version()
  }

  configure(config: AgentConfig): void {
    this.binding.configure(config)
  }

  reset(): void {
    this.binding.reset()
  }

  send(text: string): string {
    return this.binding.send(text)
  }

  sendStream(text: string, onDelta?: (chunk: string) => void): string {
    return this.binding.sendStream(text, onDelta)
  }
}

type WorkerOutMessage =
  | { type: "delta"; id: number; delta: string }
  | { type: "done"; id: number; text: string }
  | { type: "ack"; id: number }
  | { type: "error"; id: number; message: string }

interface PendingCall<T> {
  onDelta?: (chunk: string) => void
  resolve: (value: T) => void
  reject: (reason?: unknown) => void
}

/**
 * 基于 Bun Worker 的非阻塞流式 Agent 客户端：
 * 把阻塞式的 FFI SSE 循环放到后台 Worker 线程中运行，主线程仅接收 delta 并刷新 TUI。
 */
export class StreamingAgent {
  private readonly versionStr: string
  private readonly worker: Worker
  private readonly pending = new Map<number, PendingCall<any>>()
  private nextId = 1

  constructor() {
    this.versionStr = new NativeAgentBinding().version()
    this.worker = new Worker(new URL("./agent-worker.ts", import.meta.url).href)
    this.worker.onmessage = (event: MessageEvent<WorkerOutMessage>) => this.handleMessage(event.data)
    this.worker.onerror = (err) => this.handleError(err)
  }

  version(): string {
    return this.versionStr
  }

  configure(config: AgentConfig): Promise<void> {
    return this.request((id) => ({ type: "configure", id, config }))
  }

  reset(): Promise<void> {
    return this.request((id) => ({ type: "reset", id }))
  }

  sendStream(text: string, onDelta: (chunk: string) => void): Promise<string> {
    return this.request((id) => ({ type: "stream", id, text }), onDelta)
  }

  dispose(): void {
    this.worker.terminate()
  }

  private handleMessage(msg: WorkerOutMessage): void {
    const entry = this.pending.get(msg.id)
    if (!entry) return

    if (msg.type === "delta") {
      entry.onDelta?.(msg.delta)
      return
    }

    this.pending.delete(msg.id)
    if (msg.type === "done") entry.resolve(msg.text)
    else if (msg.type === "ack") entry.resolve(undefined)
    else entry.reject(new Error(msg.message))
  }

  private handleError(err: ErrorEvent | Event): void {
    const reason = err instanceof ErrorEvent ? new Error(err.message) : err
    for (const [, entry] of this.pending) entry.reject(reason)
    this.pending.clear()
  }

  private request<T>(buildPayload: (id: number) => unknown, onDelta?: (chunk: string) => void): Promise<T> {
    const id = this.nextId++
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { onDelta, resolve, reject })
      this.worker.postMessage(buildPayload(id))
    })
  }
}

let cachedSyncAgent: SyncAgent | undefined

export function loadAgent(): SyncAgent {
  cachedSyncAgent ??= new SyncAgent()
  return cachedSyncAgent
}

export function createStreamingAgent(): StreamingAgent {
  return new StreamingAgent()
}
