# H：Python 内核与 SDK 评审

## 概述

- 评审基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`。
- 范围：`python/ptc_worker/` 全部 Python 文件、对应 README，以及 `python/tests/` 全部测试文件。
- 结果：P0 0 条，P1 3 条，P2 2 条。没有修改源码、依赖或运行常量。
- 验证环境：项目原有 `python3`，Python 3.12.16，dill 0.4.1。没有向评审 REPL 安装项目依赖。
- 基线验证：`PYTHONDONTWRITEBYTECODE=1 bun run test:py`，148 tests，OK，3 skipped；该命令在收到父评审员统一跑测试的通知前启动，此后未重复跑全量测试。
- 方法：完整阅读源码和测试，沿 RPC、SIGINT、输出捕获、快照与进程生命周期核对；使用 `python3 -c` 做无源码写入的小型复现。
- 复现结果分别标注为“真实 worker”“组件/算法复现”或“代码路径推断”。没有把模拟宿主的单元测试当作 daemon E2E。

## P0

未发现有足够证据判为 P0 的问题。

## P1

### H-P1-1：变量检查会执行用户属性，并使 worker 直接退出

**位置**：`python/ptc_worker/runtime.py:294-297`、`:312-318`、`:424`、`:465-468`。  
**置信度**：高。**验证**：真实 worker 协议复现。

`inspect_variables()` 先调用 `inspect.ismodule(val)`，后续还使用 `isinstance()` 和 `inspect.isfunction()`。这些调用不都等价于 `type(val)`：对象若定义 `__class__` 属性，`isinstance()` 可调用该属性。懒加载代理、mock 或用户定义代理对象都可能有此行为。

`execute_turn()` 在异常处理和 stdout 恢复完成后，通过返回值中的 `"vars": self.inspect_variables()` 再次触发该路径。这里没有异常保护，`run_forever()` 也没有捕获 `execute_turn()` 抛出的异常，所以一个变量就能终止 worker，连本轮 `exec_result` 都发不出去。

真实 worker 收到的最小 cell：

```python
class Lazy:
    @property
    def __class__(self):
        raise RuntimeError("user property executed by vars")
data = Lazy()
answer = 42
```

观察结果：先收到 `ready`，随后 worker 以状态 1 退出；后续协议输出为 `b''`，stderr 最后一行是上述 `RuntimeError`。组件复现也确认 `answer` 已赋值，错误来自执行结束后的变量检查。

`inspect_vars` 请求还会在 RPC reader 线程上调用同一个函数（`runtime.py:257-260`）。虽然 `_send_vars_snapshot()` 会捕获异常（`:321-327`），它无法防止属性求值阻塞 reader；reader 被卡住后也不能继续交付宿主 RPC 结果。这与 `python/ptc_worker/README.md:23` 所述“用户代码不会在 RPC reader 线程运行”不符。

**建议**：变量检查统一基于已经取得的真实 `type(val)` 判断类型，不要通过会访问对象属性的 `inspect`/`isinstance` 路径识别任意用户对象。类名称读取也要避免用户元类拦截。执行结果中的变量摘要应采用同一条不会因预览失败而丢失 `exec_result` 的路径。补充真实 worker 用例，断言该 cell 不导致 worker 退出，下一轮仍可执行。

### H-P1-2：恢复的函数与 REPL 使用不同的全局变量

**位置**：`python/ptc_worker/state.py:74`、`:101-115`、`:226-228`。  
**置信度**：高。**验证**：项目解释器下的序列化/反序列化算法复现；未做 daemon 重启 E2E。

快照对每个变量独立调用 `dill.dump()`，并开启 `recurse=True`。函数依赖的全局变量因此被序列化进函数自己的 globals。恢复时只把函数对象放回 `ns[name]`，没有将它重新绑定到当前 REPL namespace。

使用与源码相同的 `dill.settings["recurse"] = True`、逐变量序列化和 `_guarded_unpickler(...).load()`，复现如下：

```python
x = 1
def get_x():
    return x
def set_x(v):
    global x
    x = v
# 对 x/get_x/set_x 分别保存并恢复到新的 ns
ns["x"] = 9
print(ns["get_x"]())   # 1，预期为 9
ns["set_x"](20)
print(ns["x"])         # 9，预期为 20
print(ns["get_x"]())   # 1
```

**影响**：恢复后的 helper 函数持续读取旧配置或旧集合；在 helper 内更新全局状态也不会反映到下一轮 REPL。整个恢复过程可以返回成功，后续计算却悄悄使用旧状态。`state.py:5-6` 已说明不保留变量间共享引用，但函数仍能读取“快照时的 x”、之后却不能读取“本轮 x”，是持久 REPL 的可观察行为错误，不能仅靠该别名说明解释。

**测试缺口**：`python/tests/test_state.py:38-78` 保存了依赖全局 `x` 的 `add_k`，只检查恢复后第一次调用；未修改 `x` 后再调用，也未检查函数写回全局变量。

**建议**：恢复 REPL 定义的函数时保留它们与当前 namespace 的绑定关系，并处理方法等相关对象。若暂时无法保留语义，应明确报告这类函数无法恢复，不要将行为改变的函数当作完全恢复成功。至少补“恢复后重赋全局变量”和“恢复后 helper 修改全局变量”的回归用例。

### H-P1-3：强制停止 kernel 后，Factory Python 节点进程仍继续运行

**位置**：`python/ptc_worker/sdk/factory_python.py:33-47`。  
**对照**：`python/ptc_worker/sdk/terminal.py:29-39`、`:82-86`。  
**置信度**：高。**验证**：实际 POSIX 进程生命周期复现，宿主审批替身；daemon 强杀方式由并行 kernel-bridge 评审员核对。

`call_python()` 用 `start_new_session=True` 启动节点进程，使它拥有与 worker 不同的进程组。取消清理只放在正在运行的 Python 协程的 `except BaseException` 中。worker 若被 SIGKILL，这段清理根本不会执行；daemon 杀 worker 原进程组也不会命中新进程组。

同仓库的 `Terminal` 已经为相同场景实现独立 EOF watcher，但 Factory Python 路径未复用它，也没有等价的宿主进程管理。

最小复现调用真实 `call_python()`，只把最终 subprocess argv 替换为 `python3 -c 'import time; time.sleep(30)'`，保留生产代码给出的 `start_new_session` 与 stdin/stdout/stderr 参数，避免创建节点源码或写入工作区。节点启动后，对调用它的 owner 整个进程组发送 SIGKILL。输出：

```text
owner pgid 77951 factory node pgid 78027
FACTORY_NODE_SURVIVES_OWNER_SIGKILL True
```

复现结束后已显式杀掉节点进程组。

**影响**：`stop_cell` 升级为强杀、kernel 重置或崩溃后，原本应取消的 Python 节点仍可能运行及写入工作区。恢复 Factory 时，新旧尝试可能同时操作相同文件。

**测试缺口**：`python/tests/test_factory_graph.py:277-283` 只验证协作式 asyncio timeout。强杀 worker 的测试仅覆盖 `sh.start`（`python/tests/test_terminal.py:144-187`），没有覆盖 Factory Python 节点。

**建议**：让 Factory Python 节点复用已有的进程生命周期管理，或为其增加与 Terminal 相同的 owner-EOF 回收机制。补真实 worker 强杀用例，断言节点及其进程组已退出。不要只再加一个协程 `finally`；SIGKILL 下它仍不会执行。

## P2

### H-P2-1：已注册 Factory 的 validate 不解析 harness 子代理引用

**位置**：`python/ptc_worker/sdk/factory.py:63-66`；对照 `python/ptc_worker/sdk/factory_runs.py:106-107`、`:158-160`。  
**置信度**：高。**验证**：SDK 组件复现，内存 harness 替身。

`validate()` 找到已注册 entry 后，直接把 `entry.spec` 传给 `runtime_machine()`。该函数最终调用 `load_markdown()`，但没有传 harness（`factory_runtime.py:36-42`）。包含 `subagent: "reviewer"` 的 spec 会被当作离线调用处理，即使当前 `rlm.harness` 中确实已有对应子代理定义。

组件复现中同时提供 `review` Factory entry 和 `reviewer` 子代理 entry，`sdk.validate("review")` 仍抛出：

```text
MachineError: Harness subagent references require an active session.
Run with rlm.factory or inline the prompt.
```

同一 spec 的 `start()` 和 `graph()` 路径会先调用 `resolve_subagents(spec, harness)`，所以验证接口和实际启动接口不一致，报错内容也误导调用者。

**建议**：`validate()` 使用与 `graph()`/`_start_spec()` 相同的引用解析入口。增加覆盖已注册 harness 引用的 validate 测试；目前 `test_factory_runtime.py:114-124` 的 validate 用例只有内联 prompt。

### H-P2-2：stdout 捕获器缺少标准文本流接口

**位置**：`python/ptc_worker/runtime.py:107-156`、`:359-361`。  
**置信度**：高。**验证**：实际 `PtcRuntime.execute_turn()` 组件复现。

`BoundedStreamCapture` 被直接赋给 `sys.stdout` 和 `sys.stderr`，却只实现 `write/flush/isatty`，没有 `encoding`、`errors` 或 `fileno()`。读取标准输出编码或显式把标准输出传给 subprocess 的正常 Python 代码会失败：

```text
print(sys.stdout.encoding)
=> AttributeError: 'BoundedStreamCapture' object has no attribute 'encoding'

subprocess.run(['true'], stdout=sys.stdout)
=> AttributeError: 'BoundedStreamCapture' object has no attribute 'fileno'
```

默认继承 fd 1 的 subprocess 不受此条影响。问题限定于依赖 Python 文件对象接口的库/调用；不是协议 fd 隔离失效。

**建议**：提供必要的文本流属性，并明确处理需要 fd 的调用。若暴露 `fileno()`，只能指向已经隔离的用户输出 fd，不能返回协议 fd。增加标准库 subprocess 和读取 stdout 编码的用例，避免只用 `print()` 验证捕获器。

## P3

本轮不单列清理项。以下文档漂移可随相关修复一起改：

- `python/ptc_worker/README.md:4,9` 把 `rewind.py` 描述为“checkpoint/restore、live-namespace reset”；实际文件负责审计文件读写和采样 inode（`python/ptc_worker/rewind.py:1-5,140-152`）。
- `python/ptc_worker/sdk/README.md:26` 仍说机器必须是无环 DAG；当前 `factory_machine.py:501-539` 支持有界回环，`test_factory_graph.py:158-174` 已覆盖 route loop。应更新该不变量，避免读文档误判合法机器。

## 待确认

- **快照 payload/manifest 的二文件提交保证**：`state.py:134-137` 先替换 payload 再替换 manifest，第二次替换失败时没有回滚第一份文件；`state.py:68-69` 和 worker README 的原子性描述容易被理解成二者总是同一代。尚未验证真实 daemon 路径下的可达失败条件，因此不作为 P1；建议描述清楚“单文件原子替换”和“二文件事务”的区别，确认宿主如何处理 manifest 不匹配。
- **取消后的后台 asyncio task**：`runtime.py:383-388` 仅取消本轮顶层 task，`:483` 关闭 loop 前没有统一 drain 其他 task。但常驻 REPL 可能刻意允许 task 跨 cell；未确认产品要求，不以“没有 cancel_all_tasks”直接判 bug。
- **持久 Bash 的显式 exit/exec**：`bash_process.py:154` 把 `wait` 追加到用户脚本末尾；用户提前 `exit/exec` 可以跳过它，后台作业仍留在该组。持久作业本来就允许跨 kernel 存活，因此没有把“存活”本身当成泄漏；是否需要继续追踪这种组内后台作业，待产品语义确认。

## 已检查清单

以下文件均已完整阅读；不包含旧评审报告，没有沿用旧报告结论。

### 根目录与 Python 说明

- `AGENTS.md`
- `README.md`
- `package.json`
- `python/README.md`
- `python/ptc_worker/README.md`
- `python/ptc_worker/sdk/README.md`

### 内核和宿主 helper

- `python/ptc_worker/__init__.py`
- `python/ptc_worker/runtime.py`
- `python/ptc_worker/rpc.py`
- `python/ptc_worker/state.py`
- `python/ptc_worker/rewind.py`
- `python/ptc_worker/host_services.py`
- `python/ptc_worker/skill_modules.py`
- `python/ptc_worker/factory_validate.py`

### SDK

- `python/ptc_worker/sdk/__init__.py`
- `python/ptc_worker/sdk/agent_family.py`
- `python/ptc_worker/sdk/artifact.py`
- `python/ptc_worker/sdk/bash.py`
- `python/ptc_worker/sdk/bash_process.py`
- `python/ptc_worker/sdk/board.py`
- `python/ptc_worker/sdk/browser.py`
- `python/ptc_worker/sdk/continual_harness.py`
- `python/ptc_worker/sdk/display.py`
- `python/ptc_worker/sdk/edit.py`
- `python/ptc_worker/sdk/factory.py`
- `python/ptc_worker/sdk/factory_compile.py`
- `python/ptc_worker/sdk/factory_convert.py`
- `python/ptc_worker/sdk/factory_files.py`
- `python/ptc_worker/sdk/factory_graph.py`
- `python/ptc_worker/sdk/factory_legacy.py`
- `python/ptc_worker/sdk/factory_library.py`
- `python/ptc_worker/sdk/factory_machine.py`
- `python/ptc_worker/sdk/factory_markdown.py`
- `python/ptc_worker/sdk/factory_python.py`
- `python/ptc_worker/sdk/factory_runs.py`
- `python/ptc_worker/sdk/factory_runtime.py`
- `python/ptc_worker/sdk/factory_seeds.py`
- `python/ptc_worker/sdk/factory_spec.py`
- `python/ptc_worker/sdk/fs.py`
- `python/ptc_worker/sdk/harness.py`
- `python/ptc_worker/sdk/host_bridge.py`
- `python/ptc_worker/sdk/inbox.py`
- `python/ptc_worker/sdk/mcp.py`
- `python/ptc_worker/sdk/mcp_discovery.py`
- `python/ptc_worker/sdk/rlm.py`
- `python/ptc_worker/sdk/search.py`
- `python/ptc_worker/sdk/session_controls.py`
- `python/ptc_worker/sdk/sh.py`
- `python/ptc_worker/sdk/skills.py`
- `python/ptc_worker/sdk/tasks.py`
- `python/ptc_worker/sdk/terminal.py`
- `python/ptc_worker/sdk/user.py`
- `python/ptc_worker/sdk/websearch.py`

### Python 测试

- `python/tests/test_artifacts_search.py`
- `python/tests/test_bash_sdk.py`
- `python/tests/test_browser.py`
- `python/tests/test_continual_harness.py`
- `python/tests/test_factory.py`
- `python/tests/test_factory_compile.py`
- `python/tests/test_factory_files.py`
- `python/tests/test_factory_graph.py`
- `python/tests/test_factory_library.py`
- `python/tests/test_factory_runtime.py`
- `python/tests/test_mcp_discovery.py`
- `python/tests/test_media_attachments.py`
- `python/tests/test_rewind.py`
- `python/tests/test_rlm_fanin.py`
- `python/tests/test_rlm_handles.py`
- `python/tests/test_runtime.py`
- `python/tests/test_skill_modules.py`
- `python/tests/test_state.py`
- `python/tests/test_terminal.py`
