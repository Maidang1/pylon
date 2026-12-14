# Prime daemon 的 MCP 连接管理

使用 `pylon-agent rpc --prime --daemon`，通过标准输入发送 JSON 行。三个方法都在已选会话中执行，支持现有的 `activeSessionId` 校验。不要把令牌放进命令行、工作区配置、对话或日志。

| 方法 | 参数 | 效果 |
| --- | --- | --- |
| `set_mcp_static_token` | `server`、`token` | 安装 Bearer 凭据，重连实际的 HTTP 服务，返回 `server`、`endpoint`、`verified`、`toolCount`、`error` |
| `remove_mcp_connection` | `server` | 删除本地凭据及端点绑定并使连接失效。返回 `server`、`removed`，未找到凭据时为 false |
| `replace_acp_mcp_servers` | `ownerId`、`servers` | 用完整数组替换当前会话的 ACP 服务，成功时无 data。空数组释放本方服务 |

## 设置和移除凭据

Prime 35ca7fa 的安装入口选择支持单个令牌的服务目录项。Pylon 的目录只有发现元数据，因此这里使用已启用、受信任的用户级 HTTP 注册。项目定义、ACP 临时服务、禁用项、stdio 和已有 Authorization 请求头的定义不能安装。请求不能指定目标 URL。删除凭据不删除服务定义，也不修改配置文件中的请求头。

沿用 `$PYLON_HOME/mcp-oauth/<SHA256(server)>.json`、目录锁和权限 0600 的原子写入。静态令牌与 OAuth 共用该名称的一个凭据位置，安装会替换旧凭据，移除同样适用于 OAuth。HTTP 客户端每次使用前检查文件和完整 URL，静态令牌不触发 OAuth 刷新。验证经过 initialize、notifications/initialized 和 tools/list。验证失败保留凭据，调用者应检查 verified 和 error。写回结果前重新核对令牌与端点。响应省略 URL 查询串和片段，验证错误只包含分类。

## 会话服务

传入 Prime worker 已解析的条目。HTTP 使用 `{type:"http",name,url,headers}`，stdio 使用 `{type:"stdio",name,command,cwd,args,env}`。headers 和 env 是字符串映射，按字面值使用。使用 Pylon 的服务名规则。stdio 启动前需已有该工作区、名称、命令、参数和 cwd 匹配的 mcp_trust 记录。HTTP 服务使用调用者给出的 URL 和请求头，不能读取本机凭据。已配置名称不能被覆盖。

非空替换要求会话空闲，且仅当前所有者能修改。其他所有者清空时成功但不改变状态。整批验证通过后切换，失败保留原有服务。相同配置复用已建立连接。连接异步启动，可通过 `get_mcp_connections` 检查 connected。提示词、Python MCP 发现与工具调用都使用当前会话的服务。客户端结束使用时应以相同 ownerId 发送空数组。配置只随内存会话存在，切换会话不会写入工作区配置或会话日志。

定向测试位于 `tests/connections_worker.test.ts`，使用临时 HOME、回环 HTTP 服务和假凭据。
