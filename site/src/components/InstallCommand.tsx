import { useEffect, useState } from "react"
import { Icon } from "./Icon"

export const installCommand = "npm install -g @madinah/pylon-agent"

export function InstallCommand() {
  const [message, setMessage] = useState("")

  useEffect(() => {
    if (!message) return
    const timer = window.setTimeout(() => setMessage(""), 2400)
    return () => window.clearTimeout(timer)
  }, [message])

  async function copy() {
    try {
      await navigator.clipboard.writeText(installCommand)
      setMessage("已复制")
    } catch {
      setMessage("复制失败，请手动选择命令")
    }
  }

  return (
    <div className="install-command">
      <span aria-hidden="true">$</span>
      <code>{installCommand}</code>
      <button type="button" aria-label="复制安装命令" onClick={copy}>
        <Icon name={message === "已复制" ? "check" : "copy"} size={16} />
      </button>
      <span role="status">{message}</span>
    </div>
  )
}
