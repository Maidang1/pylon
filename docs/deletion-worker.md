# 删除本机持久会话

在 `pylon-agent rpc --prime --daemon` 中调用 `delete_saved_session`。将
`list_saved_sessions` 返回的根会话 `path` 原样放进 `sessionPath`。
可选的 `activeSessionId` 只选择控制会话，不能指定删除目标。

```json
{"id":"d1","type":"delete_saved_session","sessionPath":"/tmp/example-home/sessions/old.jsonl"}
```

## 边界

- 只删除当前工作区、当前持久存储中的未加载根。归档标记不影响删除资格。
  指定 ID、前缀、标题、相对路径、外部导出文件或子会话路径都会被拒绝。
- daemon 对照存储目录生成的绝对路径检查目标。删除前检查普通文件、原生日志头、
  工作区、父子 ID、深度和产物目录。目标或子树中的日志链接、产物目录链接、
  重复 ID、子会话与独立根同名都会阻止操作。
- Pylon 在 daemon 退出前保留已加载的会话指针。已加载的会话即使空闲、
  切换到后台或已归档也不能删除。不会停止共享进程，也不会自动切换会话。
- 原生命令 `session.delete_saved` 在管理器锁内完成检查和删除。
  先 unlink 根日志，再从内存及磁盘索引移除根，最后从叶到根清理
  `session-artifacts/<id>`。子日志位于各自父会话的 `rlm/` 目录。
  操作不会移入废纸篓，不会删除工作区文件。

## 返回值

| 情况 | Prime 回复 |
| --- | --- |
| 删除成功 | `success:true` 和 `data:{"ok":true,"method":"unlink"}` |
| 正在使用、路径或归属校验失败 | `success:false`，原因在顶层 `error` |
| 合法位置的文件不存在或 unlink 失败 | `success:true` 和 `data:{"ok":false,"error":"FileNotFound"}` 等文件系统错误，保留索引和产物 |
| 根日志已删除，索引保存或产物清理失败 | `data.ok:false`，错误为 `SessionDeletedButIndexWriteFailed` 或 `SessionDeletedButArtifactCleanupFailed`，根日志无法回滚 |

与 Prime Agent 35ca7fa 的区别包括只接受根路径、保留已加载对象、直接 unlink。
Pylon 没有对应的独立 RLM 删除墓碑和历史消费账本迁移步骤。

## 验证

`tests/deletion_worker.test.ts` 使用独立的临时 HOME、存储、工作区和 socket。
指定测试构建的 `PYLON_CLI_BINARY` 和 `PYLON_DAEMON_BIN` 后运行
`bun test tests/deletion_worker.test.ts`。
