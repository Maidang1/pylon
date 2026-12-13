import { useRef, useState } from "react"
import { Icon } from "./Icon"

const commands = [
  ["/goal", "重新演示分页修复"],
  ["/diff", "查看工作区改动"],
  ["/undo", "撤销上次修复"],
  ["/redo", "重做已撤销的修复"],
  ["/help", "查看演示操作"],
] as const

export type DemoCommand = (typeof commands)[number][0]

export function DemoPrompt({ onRun, disabled }: { onRun: (command: DemoCommand) => void; disabled: boolean }) {
  const input = useRef<HTMLInputElement>(null)
  const [text, setText] = useState("")
  const [selected, setSelected] = useState(0)
  const [focused, setFocused] = useState(false)
  const query = text.trim().toLowerCase()
  const matches = commands.filter(([name]) => name.startsWith(query))
  const open = focused && !!query

  function edit(value: string) {
    setText(value)
    setSelected(0)
  }

  function run(command: DemoCommand) {
    edit("")
    onRun(command)
  }

  function showMenu() {
    input.current?.focus()
    edit("/")
  }

  return (
    <form className="demo-prompt" onSubmit={event => {
      event.preventDefault()
      if (!query) showMenu()
      else if (matches[selected]) run(matches[selected][0])
    }}>
      {open && (
        <div className="command-menu" id="demo-commands" role="listbox" aria-label="演示命令">
          {matches.map(([name, description], i) => (
            <button type="button" key={name} role="option" id={`cmd-${i}`} aria-selected={i === selected}
              tabIndex={-1} onMouseDown={event => event.preventDefault()} onClick={() => run(name)}>
              <strong>{name}</strong>{description}
            </button>
          ))}
          {!matches.length && <p>没有匹配的演示命令。输入 / 查看列表。</p>}
        </div>
      )}
      <span aria-hidden="true">❯</span>
      <input ref={input} role="combobox" aria-label="输入演示命令" aria-expanded={open} aria-autocomplete="list"
        aria-controls={open ? "demo-commands" : undefined}
        aria-activedescendant={open && matches.length ? `cmd-${selected}` : undefined}
        placeholder="输入 / 试试终端命令" autoComplete="off" autoCapitalize="off" spellCheck={false}
        value={text} disabled={disabled} onChange={e => edit(e.target.value)}
        onFocus={() => setFocused(true)} onBlur={() => setFocused(false)}
        onKeyDown={e => {
          if (e.nativeEvent.isComposing) return
          if (e.key === "Escape") edit("")
          if (!open || !matches.length || !["ArrowUp", "ArrowDown"].includes(e.key)) return
          e.preventDefault()
          setSelected((selected + (e.key === "ArrowUp" ? -1 : 1) + matches.length) % matches.length)
        }} />
      <button type="submit" disabled={disabled} aria-label={query ? "执行演示命令" : "查看演示命令"}
        onMouseDown={e => e.preventDefault()}>
        {query ? <Icon name="enter" size={16} /> : "/"}
      </button>
    </form>
  )
}
