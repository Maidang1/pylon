# 修复清单（2026-12-16 评审）

全部已确认问题均已修复；状态见下。最终验证：`bun run build:zig` 通过；Zig 单元测试全绿（daemon 262/262、CLI/TUI 通过，2 skipped）；`python3 -m unittest discover -s python/tests -v` 148 OK（3 skipped）；`bun test` 588 pass / 1 skip / 0 fail（130 files）；`bun run typecheck` 通过。

## P0
- [x] D-01 项目 hook 在会话沙箱内执行：hooks.zig 增加 RunContext.sandbox/SandboxScope，project scoped hook 经 sandbox.wrap（Session.hookContext 传入当前模式 profile）。
- [x] D-02 仅用户作用域配置可读 always_allow：mcp/config.zig parseServerEntry 限制 source == .user。
- [x] D-03 审批后重新解析路径并比对真实目标；同时 C-4 写入使用解析后的真实目标（kernel/tools.zig recheckTarget + target.real）。

## P1
- [x] A-01 同父并发 wait 过早恢复执行槽：Task.waiter_count，yield/resume 计数，最后一个等待退出才恢复槽。
- [x] A-02 Factory 取消尚未退出即 resume：Task.worker_running + scheduler.hasLiveWorkers，resume 检查之。
- [x] A-03/E-05 /review Git 关闭 core.fsmonitor：core/git.zig 参数。
- [x] A-04 自主验收输出排除出真实用户消息：context_window.extractRealUserMessage 跳过 [autonomous-continuation。
- [x] A-05 自主验收快照：移除硬编码排除，纳入 HEAD OID。
- [x] A-06 自主验收等待整棵子代理树：scheduler.waitSubagentTree + hasActiveSubagentLocked，autonomous.afterAnswer 使用它。
- [x] A-07 steer 附图启用 imageModel：Batch.syncHistory 于 forStep 前检查最新 user 图片项。
- [x] A-08 旧回合 idle 覆盖新回合：finish 在 busy 锁内发布 idle。
- [x] B-01 归档保留 compaction retained：archive compaction_window 新行类型，捕获/还原 retained。
- [x] B-02 恢复失败保留 pending：apply 后按 files_failed/kernel 结果决定删除；rename/delete 失败保留重试。
- [x] B-03 undo/redo 后元数据：recoverPending 用 pathSet 判断 entry 在活动路径上而非 leaf 相等。
- [x] B-04 权限模式/技能可见性落盘顺序：在 Session 锁内 append session_info；resolveApproval 的 auto_edit 升级同样。
- [x] C-1 rlm.wait 取消：scheduler.wait/gather/spawnSkillFork 接收 CancelToken；wait 用 25ms 超时等待检查 token；tools/loop 传入。
- [x] C-2 kernel stderr：按原始 chunk 转发（UTF-8 尾字节暂存），不再无界整行缓冲；无换行输出实时可见。
- [x] C-3 脱组子进程阻塞 kernel 回收：bridge stderr reader 改为 poll+stderr_stop，reap 时置位使 reader 退出。
- [x] D-04 plugin --local 软链接：lockHome 拒绝 .pylon/plugins/registry.json/installed 为 symlink。
- [x] D-05 npm hoist 依赖：fetch 后 nestHoistedDeps 将 hoist 依赖移入插件目录 node_modules。
- [x] D-06 MCP stdio 缓冲上限：stdout 逐块解析并限制 MAX_LINE_BYTES；stderr 改 chunk 追加有界 tail。
- [x] E-01 plan.implement：先 attach（应用 launch options）再 tryBeginPrompt；attach 返回 bool。
- [x] E-02 session.close 与新 turn 竞争：TurnController closing 状态 + tryBeginClose/cancelClose，close 全程拒绝新 turn。
- [x] F-01 API key 输入被 question 抢占：config secret 字段独占输入（secretActive/secretKey），隐藏决策浮层，保存/取消/断线/切换清除按键内存。
- [x] F-02 /search /verify 清空草稿：may_submit 内置命令复用 markPending/rejected 生命周期，忙碌时保留草稿并提示。
- [x] F-03 timeline 内存：State.timeline_arena，compact.summary 清理条目并 reset arena。
- [x] F-04 外部编辑器 Ctrl+Z：交接期间恢复 SIGTSTP 默认处置并在退出后还原。
- [x] F-05 模型刷新覆盖选择：Picker.refresh_moved，刷新期间导航不再回跳，搜索/切源/清除使失效。
- [x] G-01 headless --jsonl 内存：jsonLine 用临时 arena 序列化并释放。
- [x] G-02 ACP launch 覆盖：workspace.select 携带 launch_options。
- [x] G-03 A2A 后台审批：observe 移出 started 门禁，outcome 后仍拒绝审批/取消问题。
- [x] G-06 Trace 跨 cell 顺序：trace_improvements 以 journal entry id 比较 edit/check 先后。
- [x] H-1 变量预览执行 __class__：runtime.py 仅基于 type(val) 判断并兜底 inspect_variables 异常。
- [x] H-2 恢复函数绑定旧 globals：state.py 对 <ptc> 函数/类方法/property 重建绑定到当前 ns。
- [x] H-3 Factory Python 节点泄漏：factory_python.py 增加 owner-EOF watcher（独立进程组，正常退出先 disarm）。

## P2
- [x] A-09 review/reviewer usageConfig 计费。
- [x] B-05 可移植导出包含 session.custom_message（portableEvent 白名单 + decode 校验）。
- [x] C-5 LLM README 修正 response.incomplete 描述。
- [x] D-07 plugin setEnabled 先 locateScope 再锁正确 scope（CLI 与 store 都先确定 scope）。
- [x] D-08 plugin list 输出 discovery diagnostics（text/json）。
- [x] D-09 marketplace manifest 重复 free（manifest_owned / src_owned 标记）。
- [x] D-10 项目插件技能 workspace 边界：project=true 扫描。
- [x] D-11 YAML Unicode/hex 转义解析与非法转义报错。
- [x] D-12 names-only 技能索引也受 MAX_INDEX_BYTES 约束并提示省略数量。
- [x] D-13 refinement 内容上限按消费者校验（memory 128KiB，其余 256KiB），make/apply 都检查。
- [x] E-03 unifiedDiff 保留末尾换行并输出 No newline 标记。
- [x] G-04 ACP 拒绝 --no-session。
- [x] G-07 Trace 投影 branch_summary + 上下文统计（journal traceJson context_bytes + trace_history step/history）。
- [x] G-08 Trace compaction after_items/summary/retained/native 元数据与上下文分类统计、viewer 展示。
- [x] G-09 Trace custom_message 投影与延迟交付计入（journal context_bytes + steps/analyzeContext）。
- [x] G-10 Prime steer admissionId 记入 running_ids 直到 turn 结束（可查询/取消/去重）。
- [x] G-11 Prime 任意 committed compact.summary 在公共实时事件路径应用。
- [x] G-12 Prime 其他客户端切分支：session.attached 进入重建状态，回放重建历史，session.snapshot 结束。
- [x] G-13 Prime 本地队列使用独立 local_arena，清空/消费后回收（含 cleared 结果 dupe 防悬垂）。
- [x] G-14 Prime execute_bash 流式 bash_end 带最终 tail（truncated 时）。
- [x] H-P2-1 Factory validate 解析 harness 子代理引用。
- [x] H-P2-2 BoundedStreamCapture 暴露 encoding/errors/fileno/writable/closed 等文本流接口。

## P3 + 主评审补充
- [x] C-6 / E-04 / M-2 README/docs 符号与路径更新；llm README sse 路径修正。
- [x] G-05 临时 daemon 启停统一为 private_daemon.Instance.startWith（保留各入口环境差异）。
- [x] M-1 删除死文件 zig/clients/tui/state/span_activity.zig。
- [x] M-3 修正评审报告中关于 `zig build test` 输出的误判（该行为 Zig 对成功步骤的 stderr 上下文打印）。

## 验证说明与测试调整

- 修正 `tests/trace_daemon.test.ts` 的 compaction 期望，加入新的 `after_items / summary_bytes / retained_items / retained_bytes / native_bytes` 元数据字段。
- 加固 `tests/codex_workflows.test.ts` 的 mock `git` wrapper：跳过全局 `-c key=value` 选项后再匹配子命令，兼容只读 Git 的 `core.fsmonitor=false` 参数。
- 加固 `tests/kernel_bash_rpc.test.ts`：杀掉进程组时 bash 可能竞态输出 `Terminated: 15` 作业提示，比较 tail 前归一化该诊断行。
- 加固 `tests/rlm_controls.test.ts`：等待心跳回合提交后同时确认 `session.inspect.busy == false` 再提交下一 cell。
- 加固 `tests/shell_sdk.test.ts` 与 `tests/host_management.test.ts` 的等待上限，避免全量并发运行时已有唤醒/启动等待过紧。
- 其余 `tests/**` 未改；全量 E2E 通过。
