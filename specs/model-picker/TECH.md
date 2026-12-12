# 模型列表与思考强度

用户行为见 [PRODUCT.md](PRODUCT.md)。

## 连接与查询

`/config` 保存连接信息。`/models` 打开或按 Ctrl+R 时，[面板状态](../../zig/clients/tui/state/state_panels.zig) 通过 `config.models.list` 发送新的 `request_id` 和当前供应商。面板只接受当前查询的 `config.models.result`，关闭后丢弃迟到的结果。TUI 查询使用已保存的连接，不发送配置草稿。

[模型查询](../../zig/engine/llm/models.zig) 通过 curl 请求 `<base_url>/models`，超时为 10 秒，输出上限为 4 MiB。请求头通过标准输入传给 curl，禁用 curlrc 和重定向。daemon 还支持其他客户端显式提交查询地址与密钥，仅在供应商与规范化地址均匹配时复用保存的密钥。

## 选择与保存

[模型面板](../../zig/clients/tui/panel_ui.zig) 把已保存的模型放在首行，跳过目录中的同名项。搜索会同时过滤当前模型和目录，精确匹配不到时可以提交自定义 ID。左右键切换强度，优先使用供应商返回的选项。回车通过 `config.set` 一起保存模型和 `reasoning_effort`。`default` 交给供应商处理。

## 验证

- [原生终端测试](../../tests/native-tui.test.ts) 覆盖列表异步到达、筛选、自定义 ID 和仅调整强度。
- [面板状态测试](../../zig/clients/tui/state/state_panels.zig) 覆盖乱序响应、空目录、失败和关闭后重开。
- [daemon 端到端测试](../../tests/e2e_daemon.test.ts) 和 [Messages 测试](../../tests/anthropic.test.ts) 覆盖鉴权、供应商切换及下一次实际提交的模型请求。
