type Guide = "models" | "workspace" | "sessions" | "goals" | "factory" | "clients"

// Explicit links keep every feature's instructions discoverable as wording changes.
export const featureGuides: Record<string, Guide> = {
  "新会话与首条提示": "sessions",
  "空回复恢复与输出截断": "models",
  "交互、恢复与脚本执行": "clients",
  "会话分叉与历史导航": "sessions",
  "本地迁移、复制与分享": "sessions",
  "工作树、旁问与审查": "workspace",
  "忙碌时投递与中断": "sessions",
  "目标预算与完成检查": "goals",
  "定时任务与心跳": "goals",
  "委派偏好与递归深度": "factory",
  "批量启动与按完成顺序处理": "factory",
  "会话协作板": "factory",
  "家族消息与未读收件箱": "factory",
  "模型路由与额度恢复": "models",
  "模型协议、费用与速率": "models",
  "上下文、压缩与本地记录": "sessions",
  "编辑器 ACP": "clients",
  "图片与视频": "models",
  "Factory 机器执行": "factory",
  "工作区规则、模板与本地包": "workspace",
  "Refine 提案与文件修订": "workspace",
  "MCP、技能和服务目录": "workspace",
  "持久内核、编辑与任务观察": "sessions",
  "终端输入和个性化": "sessions",
  "诊断与发布渠道": "clients",
  "本地追踪预览": "workspace",
  "远程服务和云端观测": "clients",
  "内核 Bash 任务": "sessions",
  "本机 JSONL RPC": "clients",
  "会话连接、分页与退出": "clients",
  "模型传输与中止重试": "models",
  "自定义消息和请求关联": "clients",
  "控制器暂停输入和取消请求": "clients",
  "控制器恢复队列和管理会话": "clients",
  "控制器查询会话和上下文": "clients",
  "控制器查询资源与搜索历史": "clients",
  "控制器浏览分支和取消摘要": "clients",
  "模型提示词和加载顺序": "workspace",
  "模型发起的新会话和进度": "factory",
  "从 Python 技能调用宿主": "factory",
  "模型目录的后台刷新": "models",
  "控制器管理子任务和会话设置": "clients",
}

export function commandGuide(usage: string): Guide {
  const entry = usage.split(/\s/)[0]!
  if (entry.startsWith("--a2a-")) return "clients"
  if (entry === "config") return "workspace"
  // Classify the entry itself. Argument words such as --oauth and [prompt]
  // do not change where an MCP or session command is documented.
  if (/factory|rlm|subagent|board|agent-message|agent-observe/.test(entry)) return "factory"
  if (/goal|cron|schedule|heartbeat|loop|autonomous/.test(entry)) return "goals"
  if (/model|provider|thinking|effort|tier|fast|login|logout|auth|attach-video|attach-image|usage|api-key|speed/.test(entry) || entry === "/settings") return "models"
  if (/mcp|plugin|skill|prompt|context-files|package|configure|review|diff|refine|traces|telemetry|worktree|reload/.test(entry) || ["-ns,", "-np,", "-nc,"].includes(entry)) return "workspace"
  if (/session|resume|fork|import|export|copy|share|tree|new|clear|compact|context|steer|queue|btw|side|shell|hotkeys|theme/.test(entry) || ["/name", "/rename", "/clone", "-c,", "-r,"].includes(entry)) return "sessions"
  return "clients"
}
