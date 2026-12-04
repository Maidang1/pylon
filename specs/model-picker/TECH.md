# 模型列表与思考强度

## 背景

用户行为见 [PRODUCT.md](PRODUCT.md)。基线版本为 `232dbc7d93bbacecb932cf0d9403aa9b8572bc58`。

原配置面板把模型作为文本输入。daemon 的 `config.set` 接收地址、密钥、模型，随后广播配置快照。Responses 请求构造函数接收模型字符串。[原配置面板](https://github.com/Maidang1/pylon/blob/232dbc7d93bbacecb932cf0d9403aa9b8572bc58/src/components/ConfigModal.tsx#L83-L95) · [配置命令](https://github.com/Maidang1/pylon/blob/232dbc7d93bbacecb932cf0d9403aa9b8572bc58/zig/daemon/server.zig#L409-L419) · [请求构造](https://github.com/Maidang1/pylon/blob/232dbc7d93bbacecb932cf0d9403aa9b8572bc58/zig/llm/responses.zig#L210-L229)

## 实现

- TUI 打开面板时发送 `config.models.list`，携带 `request_id`。首次查询由 daemon 读取保存的连接信息。编辑连接字段使旧请求失效，按 Ctrl+R 时才传入草稿地址和密钥。面板用模型 ID 维护选择，从而保留当前列表以外的配置值。键盘交互见 `src/components/ConfigModal.tsx:41`，结果匹配见 `src/index.tsx:643`。
- daemon 在后台任务中向 `<base_url>/models` 发送 GET，从响应 `data[].id` 读取列表。结束时按连接 ID 向请求方发送 `config.models.result`，字段为 `request_id`、`models` 和可选 `error`。连接关闭后丢弃结果。见 `zig/daemon/server.zig:377` 和 `zig/llm/models.zig:16`。
- 查询使用系统 curl 提供总超时，限制为 10 秒、4 MiB。密钥随标准输入传给 curl，禁用跳转和 curlrc。草稿密钥优先，只有地址一致才复用保存的密钥，比较时忽略末尾的斜线。错误映射为固定文本，避免显示供应商响应中的凭据。见 `zig/llm/models.zig:7`、`zig/llm/models.zig:25` 和 `zig/llm/models.zig:58`。
- `config.set` 同时保存模型和 `reasoning_effort`，更新持久化文件成功后才发布内存配置。`default` 交给供应商处理，省略整个 `reasoning` 字段。其他档位写入 `reasoning.effort`。列表协议只读取模型 ID，具体模型支持的强度由供应商决定。见 `zig/runtime.zig:274`、`zig/llm/responses.zig:219` 和 `zig/llm/models.zig:50`。

## 验证

| 产品行为 | 检查 |
|---|---|
| 1、2 | OpenTUI 键盘测试通过命令和补全打开面板、预览凭据、处理乱序响应并选择第二个模型。见 `tests/ui_layout.test.tsx:318`。 |
| 2、3 | 隔离的 HTTP 服务验证已保存和草稿鉴权、切换地址和拒绝跳转。面板测试覆盖失败状态。见 `tests/e2e_daemon.test.ts:773`、`tests/ui_layout.test.tsx:318`。 |
| 4 | Zig 测试覆盖每个档位的 JSON 编码和配置重载。端到端测试检查保存后实际发出的两次 Responses 请求。见 `zig/llm/responses.zig:409`、`zig/runtime.zig:480`和 `tests/e2e_daemon.test.ts:773`。 |
