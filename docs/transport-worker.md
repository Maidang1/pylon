# Prime worker 的 Codex 流式传输

以本地 Prime Agent `35ca7fa` 的 `pa-daemon/src/setting_switches.rs` 和 `pa-ai/src/providers/openai_codex_responses/` 为参照。

在 `pylon-agent rpc --prime --daemon` 中选定会话后，可以逐行发送以下请求。

```json
{"type":"set_transport","id":"t1","transport":"websocket-cached"}
{"type":"get_connection_state","id":"t2"}
```

成功返回 `success: true`，没有 `data`。第二条响应的 `data.transport` 是配置偏好，不能证明最近一次请求使用了哪种协议。缺少参数或拼写错误会返回 `set_transport requires a transport`。可传 `activeSessionId` 校验所选会话。

设置写入 `$PYLON_HOME/settings.json` 的顶层 `transport`，保留其他字段。写失败时旧设置继续生效。当前 daemon 共享该偏好，正在流式输出的请求不受影响。下次请求读取新值，daemon 重启时重新加载。原生命令为 `config.transport.get`、`config.transport.set`，返回 `config.transport`。

| 偏好 | 已登录的 Codex Responses 配置 |
| --- | --- |
| `auto`（默认） | 优先 WebSocket，允许在同一连接上续传 |
| `sse` | 直接用 HTTP POST 读取事件流 |
| `websocket` | 优先 WebSocket，每次带完整输入 |
| `websocket-cached` | 优先 WebSocket，匹配上次输入和回答后只发新增输入 |

## 请求和回退

只有 [Codex OAuth 配置](codex-responses.md) 中的 `transport: "codex"` 启用这条路由。常规 Responses、其他提供方和原生压缩保留原有请求路径。WebSocket 对同一 `/codex/responses` 地址发起 GET Upgrade，HTTPS 使用 TLS。客户端检查 HTTP 101、Upgrade、Connection 和 Sec-WebSocket-Accept，随后发送带掩码的 `response.create` 文本帧。服务端逐条发送 JSON 消息，文本、推理、工具和用量与 SSE 共用 Responses 事件处理逻辑。

主循环每个会话独占连接。端点、登录配置、凭据、模型或模式不同会丢弃旧连接。缓存保存上次响应 ID 和上下文摘要。只有相同连接、相同选项且历史前缀完全匹配时才发送 `previous_response_id`。历史改变或缺少可回放输出时发送完整输入。服务端在输出前拒绝过期 ID 时，新建连接重发一次完整请求。辅助请求不借用主循环连接。

升级失败或收到输出前连接中断时，改用原始完整 HTTP 请求，当前会话的同一路由继续使用 SSE。切换到其他模式发起一次请求即可重新选择传输。已有输出后断线、无效 JSON、提供方错误和主动取消均不会触发 SSE 重放。取消会关闭当前绑定的 socket。等待 DNS、TCP 连接和 TLS 握手仍使用现有 HTTP 客户端的行为。缓存随会话释放，没有独立的空闲过期计时器。

## 本地验证

将 `PYLON_CLI_BINARY` 和 `PYLON_DAEMON_BIN` 指向同一次构建，在仓库根目录运行 `bun test tests/transport_worker.test.ts`。测试用本地 HTTP/WebSocket 服务和临时 OAuth 数据，检查实际帧、回退请求以及取消隔离，不依赖真实账号。
