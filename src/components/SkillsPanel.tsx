/** @jsxImportSource @opentui/react */
import type { SkillVisibility, SkillVisibilityScope, SkillsState } from "../client/protocol"
import { onLeftClick } from "./mouse"
import { TUI_COLORS } from "./theme"

export const SKILL_VISIBILITY_ORDER: SkillVisibility[] = ["auto", "manual", "model", "off"]

export function nextSkillVisibility(cur: SkillVisibility): SkillVisibility {
  const idx = SKILL_VISIBILITY_ORDER.indexOf(cur)
  return SKILL_VISIBILITY_ORDER[(idx + 1) % SKILL_VISIBILITY_ORDER.length]!
}

export function nextSkillScope(cur: SkillVisibilityScope): SkillVisibilityScope {
  return cur === "session" ? "project" : cur === "project" ? "user" : "session"
}

export interface SkillsPanelProps {
  visible: boolean
  skillsState: SkillsState | null
  selectedIndex?: number
  scope?: SkillVisibilityScope
  expanded?: boolean
  onDetailsChange?: (index: number, expanded: boolean) => void
}

const VIS_COLORS: Record<SkillVisibility, string> = {
  auto: TUI_COLORS.green,
  manual: TUI_COLORS.cyan,
  model: TUI_COLORS.purple,
  off: TUI_COLORS.dim,
}

export function SkillsPanel({
  visible,
  skillsState,
  selectedIndex = 0,
  scope = "session",
  expanded = false,
  onDetailsChange,
}: SkillsPanelProps) {
  if (!visible) return null

  const skills = skillsState?.skills ?? []
  const clampedIdx = skills.length > 0 ? Math.min(Math.max(0, selectedIndex), skills.length - 1) : 0
  const selectedSkill = skills[clampedIdx]

  function toggleRow(index: number) {
    onDetailsChange?.(index, index !== clampedIdx || !expanded)
  }
  const onHeaderMouseUp = onLeftClick(selectedSkill ? () => toggleRow(clampedIdx) : undefined)

  return (
    <box
      border={["top"]}
      borderColor={TUI_COLORS.dimBorder}
      paddingLeft={1}
      paddingRight={1}
      paddingTop={0}
      paddingBottom={0}
      flexDirection="column"
      flexShrink={0}
    >
      <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0} onMouseUp={onHeaderMouseUp}>
        <text fg={TUI_COLORS.purple}>
          {`Skills (/skills · ${skillsState?.model_visible ?? 0}/${skillsState?.total ?? 0} model · save: ${scope})`}
        </text>
        <text fg={TUI_COLORS.dim}>
          ↑/↓ 选择 · v/Enter 切换可见性 · s 保存范围({scope}) · * 全部设为manual · d 详情 · Esc 关闭
        </text>
      </box>

      {skillsState?.index_truncated ? (
        <text fg={TUI_COLORS.amber} wrapMode="word">
          ⚠ Skill 索引超出 8KB 上限，system prompt 已省略描述（模型可调用 skills.list() 查看）。
        </text>
      ) : null}

      {(skillsState?.diagnostics ?? []).map((diag, i) => (
        <text key={`sk-diag-${i}`} fg={TUI_COLORS.amber} wrapMode="word">
          {`⚠ ${diag}`}
        </text>
      ))}

      {skills.length === 0 ? (
        <text fg={TUI_COLORS.dim}>No skills discovered.</text>
      ) : (
        <scrollbox focusable={false} height={Math.min(10, Math.max(2, skills.length * 2))}>
          <box flexDirection="column">
            {skills.map((sk, idx) => {
              const isSel = idx === clampedIdx
              const visColor = VIS_COLORS[sk.visibility] ?? TUI_COLORS.fg
              const originNote =
                sk.visibility_origin && sk.visibility_origin !== "default" ? `@${sk.visibility_origin}` : ""
              const shadowNote = sk.shadowed_by ? ` [shadowed by ${sk.shadowed_by}]` : ""
              const forkNote = sk.context === "fork" ? " [fork]" : ""
              const invalidNote = !sk.valid ? ` [INVALID: ${sk.error || "parse error"}]` : ""
              return (
                <box
                  key={`${sk.source}-${sk.name}-${idx}`}
                  onMouseUp={onLeftClick(() => toggleRow(idx))}
                  backgroundColor={isSel ? TUI_COLORS.hl : undefined}
                  paddingLeft={0}
                  paddingRight={1}
                  flexDirection="column"
                  flexShrink={0}
                >
                  <box flexDirection="row" gap={1} flexShrink={0}>
                    <text fg={isSel ? TUI_COLORS.accent : TUI_COLORS.dim} flexShrink={0}>
                      {isSel ? "❯" : " "}
                    </text>
                    <text fg={sk.valid ? TUI_COLORS.fgBright : TUI_COLORS.red} flexShrink={0}>
                      {`${isSel && expanded ? "▾" : "▸"} ${sk.name}`}
                    </text>
                    <text fg={visColor} flexShrink={0}>
                      {`[${sk.visibility}${originNote}]`}
                    </text>
                    <text fg={TUI_COLORS.dim} flexShrink={0}>
                      {`[${sk.source}]${forkNote}${shadowNote}${invalidNote}`}
                    </text>
                  </box>
                  {sk.description || sk.argument_hint ? (
                    <box paddingLeft={2} flexShrink={0}>
                      <text fg={TUI_COLORS.muted} wrapMode="none">
                        {`${sk.argument_hint ? `${sk.argument_hint} · ` : ""}${sk.description}`}
                      </text>
                    </box>
                  ) : null}
                </box>
              )
            })}
          </box>
        </scrollbox>
      )}

      {expanded && selectedSkill ? (
        <box
          onMouseUp={onHeaderMouseUp}
          paddingLeft={1}
          paddingRight={1}
          marginTop={0}
          flexDirection="column"
          flexShrink={0}
        >
          <text fg={TUI_COLORS.cyan} wrapMode="word">{`Path: ${selectedSkill.path}`}</text>
          {selectedSkill.ignored_fields.length > 0 ? (
            <text fg={TUI_COLORS.amber} wrapMode="word">
              {`Ignored fields: ${selectedSkill.ignored_fields.join(", ")}`}
            </text>
          ) : null}
          {selectedSkill.body ? (
            <text fg={TUI_COLORS.fg} wrapMode="word">
              {selectedSkill.body.slice(0, 600) + (selectedSkill.body.length > 600 ? "\n…" : "")}
            </text>
          ) : null}
        </box>
      ) : null}
    </box>
  )
}
