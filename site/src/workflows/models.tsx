import { Code as Example } from "../components/Blog"
import type { Workflow } from "./types"
import { Sequence } from "../figures/workflows"

function Sources({ paths }: { paths: string[] }) {
  return <p>实现与核对依据见 {paths.map((path, i) => <span key={path}>{i > 0 && " · "}<a href={`https://github.com/Maidang1/pylon/blob/main/${path}`}><code>{path}</code></a></span>)}。</p>
}

function Fields({ rows }: { rows: [string, string, string][] }) {
  return <div className="table-scroll"><table><thead><tr><th>字段或入口</th><th>取值与作用</th><th>范围与生效方式</th></tr></thead><tbody>{rows.map(([name, meaning, scope]) => <tr key={name}><td><code>{name}</code></td><td>{meaning}</td><td>{scope}</td></tr>)}</tbody></table></div>
}

export const models: Workflow = {
  slug: "models",
  title: "配置模型、账号、上下文和媒体输入",
  summary: "从五种原生模型协议到命名账号，逐项说明配置文件、字段、优先级和请求流程。涵盖模型目录、推理与服务档位、压缩和备用路由，以及截图、视频、主题和终端状态。",
  sections: [
    { title: "先确定配置属于哪一层", body: <>
      <p>个人目录由 <code>PYLON_HOME</code> 指定，未设置时使用 <code>~/.pylon</code>。<a href="#tech/configuration">配置字典</a>提供按文件整理的字段索引。下面的 JSON 示例应合并到对应文件并保留已有字段。示例网关、账号名和私有模型 ID 需要替换为自己的配置。内置模型名和预算来自当前源码，表示 Pylon 的本地选择规则，服务端实际可用性由对应部署决定。</p>
      <Fields rows={[
        ["daemon 环境", "PYLON_PROVIDER 选择初始协议，各协议环境变量提供端点、模型和密钥", "daemon 启动时读取。修改终端环境后重启 daemon 才能传入新值"],
        ["config.json", "API Config 的 provider、base_url、api_key、model、subagent_model、reasoning_effort、service_tier", "用户持久配置覆盖环境初值。/config 保存后更新运行中的设置，直接编辑这些字段后重启 daemon"],
        ["providers.json / provider-auth.json", "前者声明命名账号，后者保存已登录凭据和当前选择", "选中的账号在请求解析时提供端点和凭据。auth use config 返回 API Config"],
        ["--provider / --model / --api-key / --thinking", "指定本次启动的账号、模型、密钥和推理等级", "显式值覆盖所选账号或 API Config 的对应值，送往已运行的 daemon，不写入默认配置"],
        ["settings.json", "模型路由、模型选择记录和 Codex transport 等各自定义的设置", "各功能分别读取，覆盖顺序需按具体字段查看"],
        ["models.json", "私有模型的名字、输入能力、推理等级和上下文元数据", "提供目录信息，端点与凭据仍由账号配置解析"],
      ]} />
      <Example>{`pylon-agent auth list --json
pylon-agent auth status team --json
pylon-agent --provider team --model team-model --thinking high exec "概述当前项目"
pylon-agent auth use config
pylon-agent daemon restart`}</Example>
      <p>普通启动的同提供方模型切换会沿用保存默认值的行为。命名登录、带启动覆盖的客户端，以及跨提供方选择使用当前客户端和附加会话的覆盖。同一活跃根会话的客户端共享这项设置，忙碌时修改可能被拒绝。重新普通附加到空闲会话会回到已保存设置。切换提供方后，上一提供方的临时密钥会被清除。发送下一条问题前等待 daemon 的确认。</p>
      <Sources paths={["zig/daemon/main.zig", "zig/engine/runtime.zig", "zig/clients/tui/state/state_panels.zig", "docs/launch-options.md", "tests/provider_login.test.ts"]} />
    </> },
    { title: "API Config 的字段和五种协议", body: <>
      <Example>{`{
  "provider": "chat_completions",
  "base_url": "http://127.0.0.1:8000/v1",
  "model": "local-chat",
  "subagent_model": "",
  "reasoning_effort": "default",
  "service_tier": "auto"
}`}</Example>
      <p>将这段内容合并到 <code>$PYLON_HOME/config.json</code>，再用 <code>/config</code> 的遮罩输入框填写网关接受的密钥。<code>/login</code> 不带参数也会打开 API Config。<code>/model ID</code> 选择模型，<code>/subagent-model ID</code> 设置子代理和原有压缩流程使用的模型，<code>/subagent-model inherit</code> 清空该字段。</p>
      <Fields rows={[
        ["provider", "responses、anthropic、chat_completions、google、bedrock 五个协议枚举", "缺少环境和配置选择时为 responses。命名账号 ID 放在 --provider 或 /provider，此字段保存协议"],
        ["base_url", "API 路径之前的根地址，适配器追加 responses、messages、chat/completions 或云端路径", "省略时来自协议默认值或环境。改变端点会丢弃不匹配的继承密钥"],
        ["api_key", "API Config 的明文凭据，TUI 只显示遮罩，OAuth 另存于 provider-auth.json", "省略可沿用相同端点的环境凭据，显式空字符串会清空。保存时采用 0600 文件权限"],
        ["model", "实际发送给提供方的模型 ID", "使用协议或账号默认模型。目录获取失败时仍可直接填写 ID"],
        ["subagent_model", "子代理与原有摘要流程的模型 ID，默认空字符串", "空值继承会话模型。显式子代理模型、角色定义模型、auxiliaryModel 各有覆盖规则"],
        ["reasoning_effort", "默认 default，由服务端决定。可用等级经模型能力和适配器共同筛选", "通过 /effort 或 /thinking 修改，独立于是否显示推理文本"],
        ["service_tier", "默认 auto。类型定义含 auto、default、flex、priority、scale", "TUI 只开放已识别目标支持的档位，scale 当前不在选择列表中"],
      ]} />
      <div className="table-scroll"><table><thead><tr><th>协议</th><th>源码中的端点与模型初值</th><th>环境与鉴权</th></tr></thead><tbody>
        <tr><td><code>responses</code></td><td><code>https://api.openai.com/v1</code><br /><code>gpt-5.2-codex</code></td><td><code>OPENAI_BASE_URL</code>、<code>OPENAI_MODEL</code>、<code>OPENAI_API_KEY</code>，Bearer</td></tr>
        <tr><td><code>chat_completions</code></td><td><code>https://api.openai.com/v1</code><br /><code>gpt-4o-mini</code></td><td>同一组 <code>OPENAI_*</code> 变量，Bearer</td></tr>
        <tr><td><code>anthropic</code></td><td><code>https://api.anthropic.com/v1</code><br /><code>claude-sonnet-4-6</code></td><td><code>ANTHROPIC_BASE_URL</code>、<code>ANTHROPIC_MODEL</code>、<code>ANTHROPIC_API_KEY</code>，<code>x-api-key</code> 和版本头 <code>2023-06-01</code></td></tr>
        <tr><td><code>google</code></td><td><code>https://generativelanguage.googleapis.com/v1beta</code><br /><code>gemini-2.5-flash</code></td><td><code>GEMINI_BASE_URL</code>、<code>GEMINI_MODEL</code>、<code>GEMINI_API_KEY</code>，密钥缺省再读 <code>GOOGLE_API_KEY</code>，使用 <code>x-goog-api-key</code></td></tr>
        <tr><td><code>bedrock</code></td><td>根据区域构造 runtime 端点，最终区域初值 <code>us-east-1</code><br /><code>us.anthropic.claude-sonnet-4-6</code></td><td><code>BEDROCK_MODEL</code>、<code>AWS_ENDPOINT_URL_BEDROCK_RUNTIME</code>，Bearer 或 SigV4</td></tr>
      </tbody></table></div>
      <p>通用 API Config 没有 temperature 或通用输出上限字段。<code>PYLON_MAX_OUTPUT_TOKENS</code> 用于本地预算预留。Messages 适配器当前固定发送 <code>max_tokens=8192</code>，各协议的请求字段应分别核对。</p>
      <Sources paths={["zig/core/provider_auth.zig", "zig/engine/llm/responses.zig", "zig/engine/llm/anthropic.zig", "zig/engine/llm/models.zig", "tests/create_config_worker.test.ts"]} />
    </> },
    { title: "命名账号、API Key 与 OAuth 登录", body: <>
      <p>在 <code>$PYLON_HOME/providers.json</code> 注册账号。仅用 API Key 时保留 provider、base_url 和可选 model 即可。下面同时展示公共客户端 OAuth 字段。</p>
      <Example>{`{
  "team": {
    "provider": "responses",
    "base_url": "https://models.example.org/v1",
    "model": "team-model",
    "client_id": "your-registered-public-client",
    "scope": "inference offline_access",
    "device_authorization_endpoint": "https://accounts.example.org/device",
    "authorization_endpoint": "https://accounts.example.org/authorize",
    "token_endpoint": "https://accounts.example.org/token",
    "redirect_port": 8901
  }
}`}</Example>
      <Fields rows={[
        ["client_id / scope", "自己注册的公共客户端标识与空格分隔权限", "用于授权请求，不保存 client secret"],
        ["device_authorization_endpoint", "设备码授权入口", "login ID --device 显示验证链接与用户码，随后按服务端间隔轮询"],
        ["authorization_endpoint / redirect_port", "浏览器授权入口和本地回调端口", "login ID --oauth 使用 PKCE S256 与 state，监听 127.0.0.1。未设端口时由系统分配"],
        ["token_endpoint / issuer", "令牌交换入口，或用于发现元数据的 issuer", "显式端点优先，发现结果会核对 issuer。过期凭据可在模型请求和目录查询前刷新"],
        ["resource", "可选的授权资源标识", "随授权请求发送，按服务端要求配置"],
      ]} />
      <Example>{`# 从标准输入读取密钥，可接自己的密钥管理器管道
pylon-agent login team --api-key-stdin
pylon-agent login team --device
pylon-agent login team --oauth
pylon-agent auth refresh team
pylon-agent auth use team
pylon-agent logout team

# TUI 中的对应操作
/login list
/login team device
/login team oauth
/login cancel
/provider team
/provider config
/logout team`}</Example>
      <p>以上登录方式按需选择一种。无 flow 参数时优先设备码，其次浏览器授权。授权入口要求 HTTPS 或回环 HTTP，嵌入的 Python 标准库 helper 完成协议交换。成功登录会选中账号，<code>provider-auth.json</code> 以 0600 权限原子写入，保存登录时的协议、端点、模型及刷新参数。修改 profile 后重新登录才能更新绑定。</p>
      <p><code>auth status</code> 展示 stored、config、environment 或 none 来源以及本地到期状态，实际请求才能验证服务是否接受凭据。退出删除本地授权，环境变量和远端授权仍需各自管理。Pylon 使用用户注册的客户端，不附带其他产品的客户端 ID，也不读取其他应用登录数据。</p>
      <Sources paths={["zig/clients/cli/provider_login.zig", "zig/core/provider_auth.zig", "zig/core/provider_oauth.py", "docs/provider-login.md", "tests/provider_login.test.ts"]} />
    </> },
    { title: "Azure、Vertex、Bedrock、Mistral 与 Codex 路由", body: <>
      <p>云端差异由账号协议和 transport 共同决定。将所需条目加入 providers.json，使用 <code>pylon-agent login ID</code> 登录，再通过 <code>--provider ID</code> 或 <code>/provider ID</code> 选择。</p>
      <Example>{`{
  "azure-west": {
    "provider": "responses", "transport": "azure",
    "azure_resource_name": "my-resource", "azure_api_version": "v1",
    "model": "my-deployment"
  },
  "vertex-us": {
    "provider": "google", "transport": "vertex",
    "project": "my-project", "location": "us-central1",
    "model": "gemini-2.5-flash"
  },
  "mistral": {
    "provider": "chat_completions",
    "base_url": "https://api.mistral.ai/v1", "model": "mistral-small-latest"
  }
}`}</Example>
      <ul className="bullets">
        <li>Azure 使用 <code>AZURE_OPENAI_API_KEY</code> 和 api-key 请求头，OAuth 使用 Bearer。显式 base_url 或 <code>AZURE_OPENAI_BASE_URL</code> 优先于资源名。版本依次取 azure_api_version、URL 中的 api-version、<code>AZURE_OPENAI_API_VERSION</code>、v1。请求到 <code>/openai/v1/responses</code>，model 填部署名，也可用 <code>AZURE_OPENAI_DEPLOYMENT_NAME_MAP</code> 配置出站映射。</li>
        <li>Vertex 的 project 可取 <code>GOOGLE_CLOUD_PROJECT</code> 或 <code>GCLOUD_PROJECT</code>，location 可取 <code>GOOGLE_CLOUD_LOCATION</code>。未配置 OAuth 客户端时，先取 <code>GOOGLE_CLOUD_API_KEY</code>，否则用 <code>GOOGLE_OAUTH_ACCESS_TOKEN</code> 或 <code>gcloud auth print-access-token</code>。短期 Bearer 在 daemon 请求时重新解析。自定义 base_url 应提供 models 之前的路径前缀。</li>
        <li>Bedrock 优先用 <code>AWS_BEARER_TOKEN_BEDROCK</code>，否则需要 <code>AWS_ACCESS_KEY_ID</code> 与 <code>AWS_SECRET_ACCESS_KEY</code>，临时凭据再加 <code>AWS_SESSION_TOKEN</code>。区域顺序为 <code>AWS_REGION</code>、<code>AWS_DEFAULT_REGION</code>、us-east-1。当前签名器读取 daemon 环境，不加载 AWS profile 或实例元数据。推理使用 ConverseStream，目录查询转换到控制面的 <code>/foundation-models</code>。</li>
        <li>Mistral 使用 Chat Completions。profile ID 为 mistral 或端点属于 mistral.ai 时启用方言，包含会话 x-affinity、原生思考块回放和调用 ID 规范化。该方言省略通用 service_tier，识别到的推理模型只开放相应开关。</li>
      </ul>
      <p>Codex 账号需在上一节 OAuth profile 中额外设置 <code>"transport": "codex"</code>。它要求 access token 中存在账号 claim，拒绝 API Key 登录和临时 key 替换。请求使用 <code>/codex/responses</code>、Bearer 与 chatgpt-account-id，会话请求带缓存标识。用户 settings.json 的 <code>transport</code> 可选 auto、sse、websocket、websocket-cached，默认 auto 优先 WebSocket。已附加的原生 RPC 客户端可实时修改。</p>
      <Example>{`pylon-agent rpc
{"type":"config.transport.set","payload":{"transport":"sse"}}
{"type":"config.transport.get","payload":{}}`}</Example>
      <p>transport 写入用户 settings.json，影响下一次请求。WebSocket 在升级失败或尚未输出时断线可回退完整 HTTP SSE 请求。输出开始后的错误会报告失败。缓存只在同一连接、端点、账号、模型和历史前缀匹配时续传，切换或中断会清理连接。完整 profile 示例和云端路径见下列文档。</p>
      <Sources paths={["zig/core/provider_transport.zig", "zig/engine/llm/bedrock_auth.zig", "zig/engine/llm/mistral.zig", "zig/engine/llm/codex_websocket.zig", "docs/azure-vertex.md", "docs/bedrock-auth.md", "docs/codex-responses.md", "docs/transport-worker.md", "tests/cloud_transport.test.ts", "tests/transport_worker.test.ts"]} />
    </> },
    { title: "模型目录、搜索和自定义能力", body: <>
      <Example>{`pylon-agent --provider team model list --json
/models
/model team-model
/reload`}</Example>
      <p>提示框按 Ctrl+L 或执行 <code>/model</code> 打开选择器，Alt+M / Alt+Shift+M 循环选择可用模型。选择器里 Tab 切换来源，Ctrl+R 刷新选中来源，上下键移动，Enter 确认，Esc 放弃。搜索匹配显示名、提供方和 ID，最近选择保存在当前客户端内存中。用户 settings.json 的 <code>recentModels</code> 可用完整选择器数组指定初始顺序。</p>
      <p>打开面板会请求当前提供方目录，同时合并本地目录与可用账号。切换来源过滤本身没有远端请求，选定其他来源后按 Ctrl+R 才会查询它。<code>--offline</code> 关闭自动在线发现，主动模型请求和 shell 联网仍按各自机制执行。请求通过 config.models.list 发给 daemon，响应携带 request_id，过期响应不会覆盖当前列表。</p>
      <Example>{`{
  "providers": {
    "team": {
      "models": [
        {
          "id": "gateway/large-2", "name": "Large",
          "input": ["text", "image"],
          "contextWindow": 64000, "maxTokens": 4096,
          "reasoning_levels": ["low", "high"]
        },
        { "id": "quick", "input": ["text"], "reasoning": false }
      ]
    }
  }
}`}</Example>
      <p>这段写入用户 models.json。<code>id</code> 是请求 ID，<code>name</code> 用于显示，<code>input</code> 声明文字和图片能力，<code>contextWindow</code>、<code>maxTokens</code> 为辅助模型预算提供元数据。<code>reasoning_levels</code> 供选择器读取，也支持 Prime 风格 <code>thinkingLevelMap</code>，其中 null 会禁用对应等级。目录里的端点和凭据字段不会成为请求配置。</p>
      <p>TUI 启动和 <code>/reload</code> 读取本地声明，远端目录成功后更新当前来源缓存。声明的能力还要经过适配器限制。未识别模型的已保存 effort 会保留，并在底栏显示问号。远端失败时可以手工输入模型 ID。切换提供方后，后续请求可能把当前对话历史发送到新服务。</p>
      <Sources paths={["zig/engine/llm/models.zig", "zig/clients/tui/model_picker.zig", "zig/clients/tui/state/model_catalog.zig", "zig/clients/shared/model_capabilities.zig", "docs/model-picker.md", "tests/model_picker.test.ts", "tests/bedrock_models.test.ts"]} />
    </> },
    { title: "推理等级与服务档位怎样进入请求", body: <>
      <Example>{`/effort
/effort high
/thinking off
/effort default
/tier
/tier default
/fast`}</Example>
      <p><code>/effort</code> 和 <code>/thinking</code> 打开同一选择器，off 归一为 none，default 清除显式等级。命令只接受当前目标支持的完整名称，错误值保持旧设置。模型选择器切换模型时可把旧等级调整到最近的更高可用值，再尝试更低值。Ctrl+T 仅控制界面是否显示推理文本。</p>
      <Fields rows={[
        ["Responses / Chat", "显式 effort 分别映射到 reasoning.effort / reasoning_effort", "default 省略推理覆盖，目录和适配器共同限制可选项"],
        ["Anthropic", "low、medium、high、xhigh、max 使用 adaptive thinking 与 output_config.effort，none 使用 disabled", "default 不写 thinking，max_tokens 固定为 8192"],
        ["Google", "Gemini 2.5 使用 token budget，Gemini 3 使用 thinking level", "default 由端点选择。2.5 Pro 最低预算为 128，细分等级按模型能力开放"],
        ["Bedrock / Mistral", "识别到的 Claude Bedrock 模型使用 additionalModelRequestFields，Mistral 使用 high effort 或 reasoning prompt_mode", "仅对适配器已识别的模型族发送相应字段"],
      ]} />
      <p><code>/tier</code> 展示档位并打开补全，<code>/fast</code> 在 priority 与 default 间切换，可用时底栏显示 fast。源码当前对标准 Responses 的 gpt-5.4、gpt-5.5、gpt-5.6、gpt-5.6-*、gpt-6-astra 开放 default、flex、priority、auto。识别到的 Codex 目标移除 flex。OpenRouter Chat 目标开放 default、flex、priority，其他目标显示 auto、default。可见选项依据本地模型 ID 和端点规则，账号权益由服务端判定。</p>
      <p>Anthropic 的 auto 省略字段，default 转为 standard_only。Google、Bedrock 和 Mistral 各走自己的字段处理。确认消息反映 daemon 接受了设置，费用和实际服务档位还应查看提供方响应及用量记录。</p>
      <Sources paths={["zig/clients/tui/effort_picker.zig", "zig/clients/shared/model_capabilities.zig", "zig/engine/llm/anthropic.zig", "zig/engine/llm/google.zig", "zig/engine/llm/bedrock.zig", "tests/model_settings.test.ts"]} />
    </> },
    { title: "流式工具调用、原生历史和协议切换", body: <>
      <p><code>responses.stream</code> 是统一入口，按实际 provider 选择 payload、认证头、端点和流式解析器。Responses 使用 input/function_call，Chat 使用 messages/tool_calls，Anthropic 使用 tool_use/tool_result，Google 使用 functionCall/functionResponse，Bedrock 使用 ConverseStream 事件。完整调用进入同一 agent loop，再送往 Python REPL。</p>
      <Sequence id="models-native-history" n={1} lanes={["模型适配器", "agent loop / journal", "Python 内核"]} steps={[
        [0, 1, "完整成功响应与工具参数"], [1, 2, "记录调用，通过审批后执行"], [2, 1, "结果、图片与执行状态"], [1, 0, "按调用 ID 配对下一次请求"],
      ]} caption="工具参数碎片先在适配器中累计。成功完成的模型步骤才会把完整调用交给执行循环。" />
      <p>Anthropic 签名 thinking、Google 签名 parts、Responses 加密推理和 Mistral 思考块通过各自的原生 journal 条目保存，同时保留可移植的文字与工具记录。兼容当前目标时回放原生内容并跳过镜像，切换不兼容模型或端点时使用通用历史。历史回放只构建请求，旧工具调用不会重新执行。</p>
      <p>断流、无效 JSON、内容过滤或输出截断会废弃该步骤尚未执行的调用。输出上限错误立即结束当前轮，之前已完成的工具效果仍在。exec 的流式 JSONL 可先出现临时文本，消费端应等到 turn.finished 再接受结果。</p>
      <Sources paths={["zig/engine/llm/responses.zig", "zig/engine/llm/responses_history.zig", "zig/engine/llm/chat_completions.zig", "zig/engine/llm/anthropic.zig", "zig/engine/llm/google.zig", "zig/engine/agent/loop.zig", "tests/anthropic.test.ts", "tests/gemini.test.ts", "tests/provider_replay_retry.test.ts"]} />
    </> },
    { title: "上下文预算和压缩的真实边界", body: <>
      <Example>{`/context
/compact 保留用户约束、复现步骤和未完成的验证
/subagent-model inherit

# 在新的 daemon 环境中设置部署的实际额度
export PYLON_CONTEXT_WINDOW=64000
export PYLON_MAX_OUTPUT_TOKENS=4096
export PYLON_AUTO_COMPACT_TOKENS=50000
pylon-agent daemon restart`}</Example>
      <p>这组数字是自定义部署示例。预算按 token 估算当前指令、工具 schema、历史和新媒体，并用提供方实际 input usage 校准。可用空间为窗口减去输出预留，默认压缩阈值为可用空间减去其十分之一。三个环境值均要求正的 u32 整数，非法值回到本地初值。显式阈值最多取可用空间，输出预留大于等于窗口时会收敛到较小预算。</p>
      <div className="table-scroll"><table><thead><tr><th>当前本地匹配规则</th><th>窗口</th><th>输出预留</th></tr></thead><tbody>
        <tr><td>Google Gemini 2.5 / 3</td><td>1,048,576</td><td>65,536</td></tr>
        <tr><td>Anthropic 已列出的 Sonnet 4.6、Opus 4.6/4.7/4.8、Opus 5、Sonnet 5 前缀</td><td>1,000,000</td><td>8,192</td></tr>
        <tr><td>其他 Anthropic</td><td>200,000</td><td>8,192</td></tr>
        <tr><td>GPT-4.1 / GPT-6 前缀</td><td>1,047,576 / 1,050,000</td><td>32,768 / 128,000</td></tr>
        <tr><td>GPT-5.4 / 5.5 且名称不含 mini、nano</td><td>1,050,000</td><td>128,000</td></tr>
        <tr><td>其他 GPT-5 / o3、o4</td><td>400,000 / 200,000</td><td>128,000 / 100,000</td></tr>
        <tr><td>其他模型</td><td>128,000</td><td>16,384</td></tr>
      </tbody></table></div>
      <p>自动压缩在预算允许时保留当前请求及至多两组近期完整工具调用，手动压缩重建窗口。两者都保留便携摘要、用户约束和仍可见的近期技能，Python 内核变量继续存在。旧 journal 可用 <code>harness.search_history()</code> 搜索。识别到上下文超限且存在前文时，该步骤可压缩后重试一次。</p>
      <p>标准 Responses 端点上的 GPT-5 / GPT-6 默认再尝试 <code>/responses/compact</code>，这会额外使用一次请求。<code>PYLON_NATIVE_COMPACT=0</code> 关闭它，设为 1 可让兼容代理尝试。原生压缩失败时已有便携摘要继续可用。辅助摘要路由生效时跳过这次原生请求。<code>await compact.run(instructions="保留验收标准")</code> 只登记请求，当前工具批次成功收尾后才执行压缩。</p>
      <p>Prime RPC 可发送 <code>{'{"type":"set_auto_compaction","id":"c1","enabled":false}'}</code> 修改自动压缩。它影响当前会话，并将 Prime RPC / print 默认值保存到 rpc-settings.json。TUI 的手动 /compact 使用独立入口。</p>
      <Sources paths={["zig/engine/llm/context_limits.zig", "zig/engine/agent/context_budget.zig", "zig/engine/agent/compaction.zig", "zig/engine/agent/native_compact.zig", "zig/engine/session/context_window.zig", "docs/harness-workflows.md", "tests/context_budget.test.ts"]} />
    </> },
    { title: "为图片轮次和摘要单独选模型", body: <>
      <p>在用户 settings.json 配置自动路由，也可写入用户 config.json，存在同名字段时 settings.json 优先。项目文件不能指定这些付费调用目标。下面的模型必须有对应凭据。</p>
      <Example>{`{
  "imageModel": "google/gemini-2.5-flash",
  "auxiliaryModel": "responses/gpt-4.1-mini",
  "allowedModels": ["google/gemini-2.5-flash", "responses/gpt-4.1-mini"],
  "images": { "blockImages": false }
}`}</Example>
      <Fields rows={[
        ["imageModel", "当前模型不支持图片或能力未知时，用指定模型处理图片轮次", "包括工具后续步骤，下一次纯文本轮回到会话模型，缺省保持原模型"],
        ["auxiliaryModel", "手动、自动和 Python 延迟压缩共用的摘要模型", "请求前核对凭据、允许列表和预算，配置检查不满足条件时提示并用会话模型"],
        ["allowedModels", "完整 provider/model-id 或裸 ID 的大小写无关 glob 数组", "缺省不加限制，空数组禁用自动路由。选择器和循环切换也检查它，直接 /model ID 保留自身行为"],
        ["images.blockImages", "true 时在模型调用中省略图片及原生视频并加入文字提示，默认 false", "原始媒体仍可能保存在 journal 中"],
      ]} />
      <p>选择器第一个斜杠分隔 provider 和模型，后续斜杠属于模型 ID。裸 ID 有多个目录匹配时必须补 provider。跨提供方解析目标自己的凭据，前台临时密钥只属于原提供方。路由按请求读取用户文件，不写回默认账号。图片目标缺少凭据、被限制或明确为纯文本模型时会报错，修正后重发。</p>
      <p>摘要预算取目录声明和本地模型限制中较小的已知额度，并预留输出。配置检查通过后，辅助模型发出一次无工具摘要请求。网络调用失败会保留当前历史并报错。图片和摘要路由都会让选中的服务收到相关对话，用量归到实际服务的协议与模型。</p>
      <Sources paths={["zig/engine/agent/model_routing.zig", "zig/engine/agent/compaction.zig", "docs/model-routing.md", "tests/model_routing.test.ts"]} />
    </> },
    { title: "重试、同模型备用账号和额度恢复", body: <>
      <p>普通短暂故障默认最多三次尝试，等待 250、500 毫秒，提供方 Retry-After 可覆盖本地等待，快速等待上限为 10 秒。网络断流、部分 4xx/5xx 和过载错误可重试，认证、付费、无效输入、过滤和上下文超限交给各自错误路径处理。已经观察到工具活动的失败步骤不会自动重放。空白回答另有每轮最多三次空回答重试，输出截断直接终止。</p>
      <p>要启用同模型备用账号，先在 providers.json 配置并登录每个账号，然后在用户 config.json 合并下列配置。profiles 是已经保存授权的 profile ID，每项模型必须与实际请求完全相同。</p>
      <Example>{`{
  "retry": {
    "failover": {
      "enabled": true,
      "profiles": ["west", "east"],
      "maxRetries": 3,
      "baseDelayMs": 1000,
      "maxDelayMs": 30000
    },
    "provider": {
      "waitForUsage": {
        "pauseUntilReset": true,
        "maxPauseMs": 86400000,
        "maxParks": 8
      }
    }
  }
}`}</Example>
      <Fields rows={[
        ["retry.failover.enabled / profiles", "备用路由默认关闭、列表默认空，开启后按列表顺序尝试", "失败时读取用户 config.json。缺失、过期、重复或模型不匹配账号被跳过，选择备用时不刷新 token"],
        ["maxRetries", "每条可用路由首次请求之后的本地重试数，默认 3，0 表示直接尝试下一路由", "整个模型请求最多八次额外尝试，切换路由也计数"],
        ["baseDelayMs / maxDelayMs", "默认 1000 / 30000 毫秒，指数退避加上下 20% 抖动", "服务端提示参与等待。真实 HTTP 429 且等待超过 10 秒时可跳过当前路由的本地重试"],
        ["pauseUntilReset / maxPauseMs / maxParks", "默认 true / 86400000 / 8，控制最终额度失败的延后恢复", "最终符合条件的 429 才能登记等待。加 30 秒缓冲，单次同时受配置和七天上限约束"],
      ]} />
      <p>备用账号获得当前指令、历史、附件和已完成工具结果，私有原生推理块被移除。切换只服务当前步骤，下一步回到主账号。原生 Google 视频限定 Google 备用，hosted search 排除当前不适合接续的 Chat 与 Anthropic 备用。每次已报告的失败用量仍会计费。</p>
      <p>最终额度等待会让当前轮失败并释放执行，再由 long-tasks.json 中的计划发起后续轮。普通会话的 <code>/schedule list</code> 显示 quota-resume，可用 <code>/schedule remove ID</code> 删除，目标任务可用 <code>/goal pause</code> 暂停。中断、新对话或模型变化会取消过期恢复。临时会话、子会话、Factory、离线覆盖、临时密钥、结构化输出和带 gate 等受限场景不会登记这种等待。</p>
      <p>Prime RPC 的 <code>{'{"type":"set_auto_retry","id":"r1","enabled":false}'}</code> 关闭当前循环自动重试及对应备用和额度恢复，并保存到用户 rpc-settings.json 供 RPC / print 后续启动使用。取消可打断流式请求和退避等待。</p>
      <Sources paths={["zig/engine/llm/provider_retry.zig", "zig/engine/llm/failover.zig", "zig/engine/agent/provider_park.zig", "zig/clients/rpc/prime.zig", "docs/provider-failover.md", "docs/quota-recovery.md", "tests/provider_failover.test.ts", "tests/quota_park.test.ts", "tests/retry_worker.test.ts"]} />
    </> },
    { title: "用量和费用估算", body: <>
      <p><code>/context</code> 或 <code>/usage</code> 展示最新输入、压缩阈值、缓存命中、本会话与子树用量，<code>/speed</code> 查看最近输出速率。input tokens 已包含缓存读写，累计时只计一次。unknown 表示缺少价格或用量，配置为零的价格是已知零费用。</p>
      <Example>{`{
  "model_prices": {
    "responses": {
      "team-model": {
        "base_url": "https://models.example.org/v1",
        "input": 2, "output": 10,
        "cache_read": 0.1, "cache_write": 2.5
      }
    }
  }
}`}</Example>
      <p>将示例费率换为部署实际值并合并到用户 config.json，单位为每百万 token 的美元金额。provider 和模型精确匹配，可选 base_url 再限制端点。input 和 output 必填，出现缓存桶时需要对应价格，Anthropic 可另填 cache_write_1h。每次记录请求时读取，历史 journal 已保存的估价保持原值。内置价格来自固定目录快照，其他端点和未知模型可能没有价格。</p>
      <p>估算按未缓存输入、输出、缓存读写分桶，并应用实现中的服务档位规则。它覆盖已报告的模型 token，用于检查请求开销。工具费用、订阅、折扣和税费需查服务账单。摘要、审查、改进及已报告用量的失败请求也可能增加累计值。</p>
      <Sources paths={["zig/core/model_prices.zig", "zig/engine/llm/pricing.zig", "zig/engine/session/usage.zig", "docs/usage-costs.md", "tests/usage_costs.test.ts"]} />
    </> },
    { title: "图片、剪贴板、原生视频和抽帧", body: <>
      <Example>{`/attach 'shots/before change.png'
/attach-image shots/after.png
/attach --clipboard
/attach-video recordings/repro.mp4
/attach-video --native recordings/repro.webm
/attach-video --frames 4 recordings/repro.mp4`}</Example>
      <p>图片命令接受 PNG、JPEG、GIF、WebP，按文件签名校验。路径相对工作区，也支持绝对路径、<code>~/</code>、本地 file URL 和带空格的引号路径。附件先加入草稿，输入问题并提交后一起发出。Ctrl+V 读取运行 TUI 的机器剪贴板，macOS 使用 AppKit，Linux 使用 wl-paste 或 xclip。直接粘贴独立图片路径、图片 data URL 或多行路径也可导入，混合文字保留为文本。</p>
      <Fields rows={[
        ["/attach-video FILE", "Google 会话附加原始 MP4 / WebM，其他协议默认最多抽六帧", "原生单片上限 5 MiB，检查容器和视频轨标记，音轨可以随原片进入请求"],
        ["--native", "明确要求原生视频", "当前仅 Google 支持，其他协议报错"],
        ["--frames N", "任意协议显式抽取 1–12 帧", "需要 ffmpeg。ffprobe 取得时长时按 N 个等分区间起点取样，否则从零秒每两秒取样"],
        ["采样图像", "按时间排序的 JPEG，等比缩放到 1024 × 1024 内", "短片可少于 N 帧，临时文件读取后清除，音频与帧间动作不包含在这些图片中"],
      ]} />
      <Example>{`# 模型的 Python 单元内
print(await attach_image("before.png", "after.png"))
print(await attach_video("screen.webm", frames=6))
display.image(png_bytes)`}</Example>
      <p>内核路径从当前 Python 目录解析，图片和视频共用每个单元 5 MiB 原始字节预算。attach_image 每个源文件最多读 20 MB，有 Pillow 时检查解码和 3600 万像素限制，并对超出 1200 像素长边或 262,500 字节的图像缩放转 JPEG。没有 Pillow 时保留签名合法且预算内的原始内容，并在返回摘要说明。原文件保持原样。</p>
      <p>同一次辅助函数调用有文件失败时不会添加这一批附件，此前成功调用仍保留。模型工具结果中的图片进入下一模型步骤，手动 <code>!python</code> 执行本身不会发起模型请求。daemon 通过 prompt.submit.images 接收有序 data URL，journal 使用 input_image/input_video，Google 转为 inlineData。切到其他协议时历史视频变成省略提示，回到 Google 且仍在上下文内时可继续使用。会话文件和导出可能包含原始媒体。</p>
      <Sources paths={["zig/clients/tui/prompt_media.zig", "zig/clients/tui/client_media.zig", "python/ptc_worker/sdk/display.py", "zig/core/image_url.zig", "docs/media-attachments.md", "tests/media_attachments.test.ts", "python/tests/test_media_attachments.py"]} />
    </> },
    { title: "主题、快捷键与执行状态", body: <>
      <p>内置主题为 dark 和 light。自定义 JSON 从工作区 .pylon/themes/、.prime/agent/themes/、用户 $PYLON_HOME/themes/ 依次发现，同名先到者生效。以下保存为 <code>.pylon/themes/river.json</code>，随后执行 <code>/reload</code> 与 <code>/theme river</code>。</p>
      <Example>{`{
  "name": "river", "base": "dark",
  "vars": { "primary": "#6DAEDB", "bg": "#141A22" },
  "colors": { "accent": "primary", "text": "#E5EDF5", "dim": 245 }
}`}</Example>
      <p>name 是选择名，base 决定基础色板，省略时走 dark。vars 可被颜色字段引用，colors 接受原生调色板键和兼容别名，颜色可以是 #RRGGBB 或 0–255 索引。省略或空颜色保留基础值。变量循环、非法颜色和缺失 colors 对象会报错。<code>--theme NAME|FILE.json</code> 可重复提供，最后选择生效，<code>--no-themes</code> 关闭自动发现但保留显式文件。</p>
      <Example>{`pylon-agent --theme ./river.json

# TUI
/theme light
/reload
/hotkeys
/context
/speed`}</Example>
      <p>快捷键先读用户 keybindings.json，再读项目 .pylon/keybindings.json，项目按动作覆盖。例如下面可放进项目文件，/reload 后生效。字符串设一组键，数组设多个，空数组关闭动作。</p>
      <Example>{`{
  "app.model.select": "ctrl+y",
  "app.reload": "f5",
  "app.hotkeys": "f2",
  "tui.input.newLine": ["shift+enter", "ctrl+j"]
}`}</Example>
      <p>原生状态栏按终端字符单元宽度排布模型、effort、fast、权限、沙箱和用量。小于 90 列时采用紧凑布局，执行区依据事件显示 Python、MCP、思考、输出或等待审批。终端角标通过 OSC 7501 Program Status Protocol 上报：OpenTUI 启动探测到终端应答后，按终端声明的状态集合发布 idle、working、done、blocked、error 状态，审批或信任提示记为 blocked/permission，提问记为 blocked/question，相同状态不重复写出。</p>
      <p>turn.finished 先保存 done 或 error，daemon 仍 busy 时继续显示 working，等 idle 才显示结束状态。排队轮次接手时因此保持工作状态。断开或切换会话会重置状态，其他会话的事件不会改写当前角标。配置重载失败时保留原有有效键位或颜色，并显示诊断。</p>
      <Sources paths={["zig/clients/tui/themes.zig", "zig/clients/tui/keybindings.zig", "zig/clients/tui/components/status.zig", "zig/clients/tui/state/state.zig", "zig/clients/tui/terminal_io.zig", "docs/terminal-bindings.md", "tests/terminal_bindings.test.ts", "tests/native-tui.test.ts"]} />
    </> },
  ],
  files: [
    "zig/core/provider_auth.zig", "zig/core/provider_transport.zig", "zig/engine/runtime.zig",
    "zig/engine/llm/responses.zig", "zig/engine/llm/anthropic.zig", "zig/engine/llm/chat_completions.zig",
    "zig/engine/llm/google.zig", "zig/engine/llm/bedrock.zig", "zig/engine/llm/models.zig",
    "zig/engine/llm/context_limits.zig", "zig/engine/llm/provider_retry.zig", "zig/engine/llm/failover.zig",
    "zig/engine/agent/model_routing.zig", "zig/engine/agent/compaction.zig", "zig/engine/agent/provider_park.zig",
    "zig/clients/tui/model_picker.zig", "zig/clients/tui/themes.zig", "zig/clients/tui/terminal_io.zig",
    "docs/provider-login.md", "docs/model-picker.md", "docs/model-routing.md", "docs/media-attachments.md",
    "tests/provider_login.test.ts", "tests/model_settings.test.ts", "tests/model_routing.test.ts",
    "tests/provider_failover.test.ts", "tests/media_attachments.test.ts",
  ],
}
