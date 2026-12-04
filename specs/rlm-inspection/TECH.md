# RLM 会话历史与子任务收集

## 使用场景

父 Agent 并行派发测试和源码调查后，可以先收集已经结束的工作，再回到子会话核对某次工具调用及其输出。模型从 `rlm.spawn()` 得到的 `id` 可以直接传给两个接口。

```python
rows = await rlm.collect([tests["id"], changes["id"]], timeout_ms=1000)
evidence = await rlm.messages(task_id=tests["id"], role="tool", start=-3, limit=3)
```

## 接口契约

- `rlm.collect(task_ids=None, *, timeout_ms=0)` 返回直接子任务的快照。省略 ID 时选取调用开始时已登记的全部直属子任务，按登记顺序排列；显式列表保持输入顺序并去重。空列表返回空列表。先验证整批 ID，再等待。
- 零超时立即返回。正超时在一个共同期限内等待全部目标结束，到期返回各自最新状态。负超时报错。重复读取保留结果。等待可中断，沿用会话的中断语义。
- 结果沿用调度器任务格式，包含 `id`、`name`、`status`、`ok`、`elapsed_ms`、`result`。`queued` 和 `running` 仍在进行，`done`、`failed`、`killed` 是终态。
- `rlm.messages(*, task_id=None, role=None, start=-10, limit=10)` 查询当前会话，传入 ID 时查询直属子会话。先过滤角色，再按时间顺序取页。负起点从末尾计，越过开头从第一条开始。零长度或起点超过末尾返回空列表。负长度及未知角色报错。
- 每条包含 `entry_id`、`role`、`kind`、`text`。普通消息保留角色；工具调用和结果分别使用 `assistant/function_call` 与 `tool/function_call_output` 并附上 `call_id`。调用文本以 `工具名(参数)` 展示，结果文本保留发回模型的原始内容。压缩摘要使用 `developer/compaction`，撤销和重做通知使用 `developer/notice`。
- 读取当前分支已落盘的条目，包括压缩前的证据。进行中的调用可以暂时只有调用记录。显式任务 ID 必须属于当前 daemon 登记的直属子任务；Shell、其他所有者及未知 ID 返回 `UnknownTask`。

## 实现与验证

1. 在 Zig 调度器里复用任务表和结果序列化，在同一把锁下选择目标并检查状态。任务归属按 `owner` 和 `kind` 判断。历史读取先解析目标，再释放调度器锁。
2. 会话查询沿用 journal 的 `pathSet`、`forEachIn` 和文件锁。分支决定可见范围，分页在角色过滤之后进行。实现无需修改存储格式。
3. 在 Python SDK、Zig host dispatcher、内置 harness 说明中注册两个方法。只读调用在最大派发深度仍然可用。
4. 用真实 daemon 和 mock 模型核验父子会话的证据链、部分完成、分页、分支切换和任务归属。运行 Zig 和 Python 单测、重建 daemon，再运行 Bun 测试与类型检查。
