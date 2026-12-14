# 模型请求之间的语义边

在 `pylon-agent rpc --prime --daemon` 里，`get_semantic_edges` 读取选定会话及其子任务。可传 `activeSessionId` 选择其他会话。没有可验证的边时返回 `{"edges":[]}`。

```json
{"type":"get_semantic_edges","id":"edges-1"}
```

下例展示响应格式，两个请求 ID 仅作示例。

```json
{"type":"response","id":"edges-1","command":"get_semantic_edges","success":true,"data":{"edges":[{"source_request_id":"c026517b176c4907a4663cb00123931f","target_request_id":"3c40d61b9f334face8579fe2377c5b78","type":"continuation"}]}}
```

| 类型 | 起点 | 终点 |
| --- | --- | --- |
| `continuation` | 当前分支上一个已完成的模型请求 | 同一 agent 的下一个已完成请求 |
| `compaction_attempt` | 压缩前最后一个已完成的普通请求 | 每个实际提交的摘要请求 |
| `compaction` | 已提交压缩的最后一个摘要请求 | 压缩后首个成功请求，替代普通续接 |
| `subagent_call` | 触发派生的父请求 | 子任务首个成功请求 |
| `subagent_return` | 成功返回时子任务最后一个已完成请求 | 收到返回后才开始的首个成功父请求 |
| `subagent_cancel` | 取消或删除时的父请求 | 子任务最后一个已完成的普通请求 |

## 记录和查询

- 主循环和压缩的 HTTP 调用在发送前记录 32 位小写十六进制 ID。`X-ACP-Model-Request-ID` 与 `Idempotency-Key` 相同。`X-ACP-Agent-Session-ID` 只携带符合 ACP 格式的会话 ID。同一次调用中，底层重试仅在请求体相同时复用 ID。
- 根日志的 `semantic` 记录将子任务回传、取消和父请求开始排在同一时间线上。普通请求以流成功结束为准，压缩以新上下文写入成功为准。失败或中断的请求没有完成记录，不消耗子任务返回和待续接的摘要。写日志失败后，本次加载的会话停止发放 ID。
- 原生 `session.semantic_edges` 读取附着会话的根日志索引，回复 `session.semantic_edges_result`。沿 `parent_id` 回溯，保留日志内各分支的真实边。fork 按所选路径复制记录。恢复旧会话不会从消息、工具 ID、计费或时间推测请求 ID。
- 每条边检查两个端点的提交记录及 ACP 格式，去除自环和重复三元组。未知来源不会补造。没有逐请求头的 WebSocket 成功调用留下断点。旁路咨询、审查和自动优化不计入主推理链。
- 可以用 `create` 的 `noSession:true` 在临时会话中查询。退出后临时存储随会话清理。ACP 元数据导出保持原有格式。

## 局部验证

`tests/edges_worker.test.ts` 使用隔离的临时工作区和本机模拟端点，检查请求头、重试、失败、压缩、重启、分支及真实 Python 子任务。使用单独构建的 CLI 和 daemon 运行。

```sh
bun run build:zig
export PYLON_HOME="$(mktemp -d /tmp/pylon-edges-home.XXXXXX)"
bun test tests/edges_worker.test.ts
```
