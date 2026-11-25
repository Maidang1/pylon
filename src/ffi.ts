import { join } from "node:path"
import { dlopen, JSCallback, toArrayBuffer, type Pointer } from "bun:ffi"

export interface AgentConfig {
  baseUrl?: string
  apiKey?: string
  model?: string
  instructions?: string
}

interface NativeSymbols {
  agent_version(): Pointer | null
  agent_configure(
    baseUrlPtr: Uint8Array | null,
    baseUrlLen: number,
    apiKeyPtr: Uint8Array | null,
    apiKeyLen: number,
    modelPtr: Uint8Array | null,
    modelLen: number,
    instructionsPtr: Uint8Array | null,
    instructionsLen: number,
  ): number
  agent_reset(): void
  agent_last_error(outPtr: Uint8Array, outCap: number): number | bigint
  agent_send(msgPtr: Uint8Array, msgLen: number, outPtr: Uint8Array, outCap: number): number | bigint
  agent_send_stream(
    msgPtr: Uint8Array,
    msgLen: number,
    onDeltaCb: Pointer | null,
    userData: Pointer | null,
    outPtr: Uint8Array,
    outCap: number,
  ): number | bigint
}

/** 封装底层 libagent 动态库的 C ABI 调用与缓冲区管理 */
export class NativeAgentBinding {
  private readonly symbols: NativeSymbols
  private readonly encoder = new TextEncoder()
  private readonly decoder = new TextDecoder()

  constructor() {
    const libName = process.platform === "darwin" ? "libagent.dylib" : "libagent.so"
    const libPath = join(import.meta.dir, "..", "zig", "zig-out", "lib", libName)
    const lib = dlopen(libPath, {
      agent_version: { args: [], returns: "cstring" },
      agent_configure: {
        args: ["ptr", "usize", "ptr", "usize", "ptr", "usize", "ptr", "usize"],
        returns: "i32",
      },
      agent_reset: { args: [], returns: "void" },
      agent_last_error: { args: ["ptr", "usize"], returns: "usize" },
      agent_send: { args: ["ptr", "usize", "ptr", "usize"], returns: "usize" },
      agent_send_stream: {
        args: ["ptr", "usize", "ptr", "ptr", "ptr", "usize"],
        returns: "usize",
      },
    })
    this.symbols = lib.symbols as unknown as NativeSymbols
  }

  version(): string {
    return String(this.symbols.agent_version() ?? "unknown")
  }

  configure(config: AgentConfig): void {
    const baseUrl = this.encodeOptional(config.baseUrl)
    const apiKey = this.encodeOptional(config.apiKey)
    const model = this.encodeOptional(config.model)
    const instructions = this.encodeOptional(config.instructions)

    const rc = this.symbols.agent_configure(
      baseUrl,
      baseUrl?.byteLength ?? 0,
      apiKey,
      apiKey?.byteLength ?? 0,
      model,
      model?.byteLength ?? 0,
      instructions,
      instructions?.byteLength ?? 0,
    )
    if (rc !== 0) {
      throw new Error(`agent_configure failed with code ${rc}`)
    }
  }

  reset(): void {
    this.symbols.agent_reset()
  }

  send(text: string): string {
    const msg = this.encoder.encode(text)
    return this.readWithRetry((out) =>
      Number(this.symbols.agent_send(msg, msg.byteLength, out, out.byteLength)),
    )
  }

  sendStream(text: string, onDelta?: (chunk: string) => void): string {
    const msg = this.encoder.encode(text)
    const cb = onDelta ? this.createDeltaCallback(onDelta) : null

    try {
      return this.readWithRetry((out, isRetry) =>
        Number(
          this.symbols.agent_send_stream(
            msg,
            msg.byteLength,
            isRetry ? null : (cb?.ptr ?? null),
            null,
            out,
            out.byteLength,
          ),
        ),
      )
    } finally {
      cb?.close()
    }
  }

  private encodeOptional(value?: string): Uint8Array | null {
    return value ? this.encoder.encode(value) : null
  }

  /** snprintf 语义：首次缓冲不足时扩容重试一次（Zig 侧读取缓存，不重复发起 HTTP 请求） */
  private readWithRetry(call: (out: Uint8Array, isRetry: boolean) => number): string {
    let out = new Uint8Array(4096)
    let written = call(out, false)
    if (written > out.byteLength) {
      out = new Uint8Array(written)
      written = call(out, true)
    }
    return this.decoder.decode(out.subarray(0, written))
  }

  private createDeltaCallback(onDelta: (chunk: string) => void): JSCallback {
    return new JSCallback(
      (chunkPtr, chunkLen, _userData) => {
        const len = Number(chunkLen)
        if (len === 0 || !chunkPtr) return
        const bytes = new Uint8Array(toArrayBuffer(chunkPtr, 0, len))
        onDelta(this.decoder.decode(bytes))
      },
      { args: ["ptr", "usize", "ptr"], returns: "void" },
    )
  }
}
