import { Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Sequence } from "../figures/workflows"

export const models: Workflow = {
  slug: "models",
  title: "切换模型，带截图或录屏提问",
  summary: "用 /config 切换 Responses 与 Anthropic Messages，用 /models 选模型。排查界面问题时可以粘贴截图，或用 /attach-video 从录屏中提取最多六帧随问题发送。",
  sections: [
    { title: "从配置到原生 Messages 请求", body: <>
      <p>在 <code>/config</code> 里选择 provider、填写端点和密钥，再用 <code>/models</code> 选择模型。新安装也可在启动 daemon 的环境中设置 <code>PYLON_PROVIDER=anthropic</code> 和 <code>ANTHROPIC_API_KEY</code>。已有配置优先。模型发现按 provider 和端点匹配凭证。</p>
      <p>按下模型选择器的刷新键时，TUI 生成 request_id 并保存到 modelRequest。收到 config.models.result 时先比对这个 ID，所以先前请求即使稍晚返回也不会覆盖当前列表。模型目录请求由 models.zig 生成认证头，Messages 使用 x-api-key 和 anthropic-version，Responses 使用 Bearer 认证。</p>
      <p>daemon 将对话和 Python 工具调用转换为 Anthropic 的 messages、tool_use 和 tool_result 内容块。流式读取时按块组装工具参数，保留带签名的 thinking 供下一次请求回放。<code>/effort</code> 调整推理设置，支持程度随模型变化。Messages 的 <code>/tier auto</code> 使用服务默认，<code>/tier default</code> 请求 standard_only。Responses 可用 <code>/fast</code> 切换 priority。</p>
    </> },
    { title: "同一次工具调用，为什么要在历史里留两种表示", body: <>
      <p>沿用 <code>tests/anthropic.test.ts</code> 的输入。用户发送图片和 “Calculate both”，模型返回签名思考、一块不透明的 redacted_thinking、一句 “Checking.”，再要求 Python 计算 6×7 和 7×7。下一次请求既要带两个结果，也要把原来的思考块按顺序送回服务端。仅保存屏幕上可见的文字会丢失签名和工具 ID。</p>
      <p><code>responses.stream</code> 根据 provider 选择 payload 构造器和 SSE 读取器。<code>anthropic.buildPayload</code> 把组装好的指令放进顶层 system，把 Python 工具的 parameters 映射为 input_schema。普通 function_call 的 call_id 变成 tool_use.id，function_call_output 变成 user 消息里的 tool_result，tool_use_id 仍指向同一个调用。连续同角色的内容块交给 <code>appendBlock</code> 合并。</p>
      <Sequence id="messages-tool" n={1} lanes={["Anthropic Messages", "readStream / agent loop", "Python 内核"]} steps={[
        [0,1,"签名思考与两个 tool_use 块"],[0,1,"message_stop，组装 calls"],[1,2,"toolu_a · print(6*7)"],[2,1,"42"],[1,2,"toolu_b · print(7*7)"],[2,1,"49"],[1,0,"原始 assistant 块 + 两个结果"],
      ]} caption="同一响应发起两次工具调用。下一次 Messages 请求按 tool_use_id 将 42 和 49 分别交还给 toolu_a 和 toolu_b。" />
      <p>有 thinking 或 redacted_thinking 时，readStream 把这次完整的 assistant 内容另存为 <code>pylon_anthropic_content</code>。agent loop 先写原生记录，再照常写可移植的文字和 function_call。下次走 Messages 时，buildPayload 读到原生记录就采用原块，跳过紧随的同轮文字和调用，直到遇到工具结果。切回 Responses 时，构造器直接跳过原生记录，继续读通用条目。这样同一回合在两个协议里都只出现一次。</p>
    </> },
    { title: "流里只到了一半 JSON 时，Python 会执行吗", body: <>
      <p>工具参数可能散在多个 input_json_delta 里。<code>readStream</code> 用块下标保存每个 Block 的初始 value、累计 pieces、signature 和 closed。新块的 index 必须等于当前数组长度。text_delta、thinking_delta 会同时累积并通知 TUI；signature_delta 追加到独立缓冲；工具参数暂时保留原始片段。</p>
      <Example>{`content_block_start   index=3  type=tool_use  id=toolu_a
input_json_delta      index=3  partial_json → {"code":
input_json_delta      index=3  partial_json → "print(6*7)"}
content_block_stop    index=3  closed = true
message_stop                   完整参数 → {"code":"print(6*7)"}`}</Example>
      <p>到 message_stop 后，读取器逐块核对 closed，再解析完整的工具输入，检查它是对象，填入 <code>TurnResult.calls</code> 交给循环。提前断流返回失败，未关闭的块产生 IncompleteContentBlock。测试用例故意发完一个 tool_use 就断开，验证错误路径。即使界面已经显示部分回复，内核也只会在完整、成功的模型步骤后收到调用。</p>
    </> },
    { title: "把录屏变成模型能看的帧", body: <>
      <Example>{`/attach ./screenshots/首页.png
/attach-video ./recordings/滚动问题.mp4`}</Example>
      <p>客户端按文件签名识别 PNG、JPEG、GIF、WebP，图片也可从剪贴板粘贴。录屏通过本地 ffmpeg 转为最多六张 JPEG。ffprobe 能读到时长时取六个等长区间的起点，否则从第 0 秒起每两秒取一帧。帧按时间排序并等比缩放到 1024 × 1024 以内。短片可能只有几帧，音轨会被略过。附件先加入草稿，可写好问题再提交。</p>
    </> },
    { title: "一段 18 秒录屏怎样进入 prompt.submit", body: <>
      <p><code>loadMediaAttachments</code> 先把路径解析到工作区或用户给的绝对位置。对视频，<code>samplingInterval</code> 优先读视频流时长，再尝试容器时长。假设返回 18 秒，间隔就是 18 ÷ 6 = 3 秒。解码器先将时间戳归零，然后使用下面的 select 条件。</p>
      <Example>{`setpts=PTS-STARTPTS
select='gte(t,selected_n*3)'`}</Example>
      <p>selected_n 是已选帧数。选完第一帧后门槛变为 3 秒，随后是 6、9、12、15 秒。实际选中的是达到门槛的可解码帧，所以这些数是目标时刻。ffmpeg 将 JPEG 写成 frame-01.jpg 等文件。客户端按文件名排序，逐个交给 <code>imageFromBytes</code> 校验文件签名并构造 data URL，最后在 finally 中清理临时目录。</p>
      <Figure n={2} width={720} height={175} label="18 秒视频的六个取帧门槛，以及生成的 JPEG 文件序号" caption="ffmpeg 根据上一帧是否已选更新 selected_n。横线表示媒体时间，每个竖标表示下一张 JPEG 最早可以来自哪里。">
        <text x="28" y="28" className="d-label-muted">18 秒视频 · interval = 3 秒</text>
        <path d="M40 77 H680" className="d-line" />
        {[0, 3, 6, 9, 12, 15].map((second, i) => <g key={second} transform={`translate(${40+i*106} 77)`}>
          <path d="M0 -11 V13" className="d-line" />
          <text y="-18" className="d-text-strong">{second} s</text>
          <rect x="-9" y="25" width="88" height="34" rx="4" className="d-module" />
          <text x="35" y="47" textAnchor="middle" className="d-label">帧 0{i+1} · JPEG</text>
        </g>)}
        <text x="680" y="59" textAnchor="end" className="d-label-muted">18 s</text>
      </Figure>
      <p>草稿持有图片和文字，提交时图片数组随 prompt.submit 发往 daemon。在通用历史中它是 input_image；走原生 Messages 时，<code>imageBlock</code> 从 data URL 拆出 media_type 和 base64 数据，转换成 image.source。截屏和视频帧到这里走的是同一条请求路径。</p>
    </> },
    { title: "在窄终端查看执行状态", body: <>
      <p>标题栏按终端列宽分配路径和模型名的空间，状态栏按字符显示宽度保留权限模式等信息，在窄屏收起进度条。命令候选数与输入框高度随终端行数调整。输入 <code>@</code> 可检索工作区文件路径。</p>
      <p><code>StatusBar</code> 先保留权限、沙箱、连接、上下文和帮助所需的列数。终端宽度小于 90 列时收起条形进度，再用 <code>Bun.stringWidth</code> 按终端单元格计算剩余空间，后台任务、MCP、变量和技能指示器逐项尝试放入。中文字符通常占两列，直接用字符串 length 会低估宽度。</p>
      <p><code>/context</code> 查看上下文用量，<code>/speed</code> 查看最近回答的输出速率。设置 <code>PYLON_TERMINAL_STATUS=1</code> 后，交互 TUI 会探测终端支持的状态，向兼容终端报告空闲、工作中、完成或错误。</p>
    </> },
    { title: "终端角标为什么晚一步才显示完成", body: <>
      <p><code>terminal-status.ts</code> 同时保留 busy 和 settled。turn.finished 先把 settled 设成 done 或 error；只要 busy 仍为真，publish 就选 working。等 daemon.status 变成 idle 才能显示 settled。若有排队的 follow-up 接手，就不会在两轮之间闪出一次完成。</p>
      <p>启动时只有交互 TTY 且显式开启上报才安装探测处理器。终端回应支持的状态集合后，publish 还会核对 OpenTUI 的 program_status 能力；收到不支持的状态时尝试 idle。相同状态不会重复写出。断开或重新附加时清理旧会话的状态，后续事件按 session_id 过滤。</p>
    </> },
  ],
  files: ["zig/engine/llm/responses.zig", "zig/engine/llm/anthropic.zig", "src/client/media-attachments.ts", "src/components/StatusBar.tsx", "src/client/terminal-status.ts", "tests/anthropic.test.ts", "tests/terminal_status.test.ts"],
}
