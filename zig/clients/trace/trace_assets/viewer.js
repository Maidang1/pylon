const byId = id => document.getElementById(id)
const sessionList = byId('session-list')
const search = byId('search')
const branch = byId('branch')
const followLive = byId('follow-live')
let refreshTimer = null
let currentLeaf = null
const timeline = byId('steps')
const detail = byId('detail-content')
const mobile = matchMedia('(max-width: 58rem)')
const paneButtons = document.querySelectorAll('.pane-nav button')
const toolKinds = new Set(['shell', 'python', 'mcp'])
const kinds = {
  user: 'User message', assistant: 'Agent response', reasoning: 'Reasoning', python: 'Python',
  shell: 'Shell', mcp: 'MCP', error: 'Error', notice: 'System notice', compaction: 'Compaction', turn: 'Turn', undo: 'Undo', redo: 'Redo',
  skipped: 'Not executed', custom: 'Custom message', branch_summary: 'Branch summary',
}
const firstCompaction = byId('first-compaction')
const nextCompaction = byId('next-compaction')
const isCompaction = step => step.kind === 'compaction'
const severityLabels = { high: 'High', medium: 'Medium', low: 'Low' }
const outcomeStatus = { completed: 'ok', failed: 'failed', interrupted: 'incomplete' }
let problemsByStep = new Map()
const jumps = [
  [byId('next-problem'), step => problemsByStep.has(step.id)],
  [firstCompaction, isCompaction],
  [nextCompaction, isCompaction],
  [byId('next-failure'), step => step.kind === 'error' || step.status === 'failed'],
  [byId('next-timeout'), step => step.status === 'timeout'],
  [byId('next-user'), step => step.kind === 'user'],
]
const dates = new Intl.DateTimeFormat(undefined, { year: 'numeric', month: 'short', day: 'numeric' })
const times = new Intl.DateTimeFormat(undefined, { hour: '2-digit', minute: '2-digit', second: '2-digit' })
let sessions = []
let activeSession = null
let request = null
let steps = []
let indexById = new Map()
let rows = []
let selected = -1

function el(tag, className, text) {
  const node = document.createElement(tag)
  if (className) node.className = className
  if (text !== undefined) node.textContent = text
  return node
}

function count(n, noun) {
  return `${n} ${noun}${n === 1 ? '' : 's'}`
}

const exactNumber = new Intl.NumberFormat()
const compactNumber = new Intl.NumberFormat(undefined, { notation: 'compact', maximumFractionDigits: 1 })
const scaledNumber = new Intl.NumberFormat(undefined, { maximumFractionDigits: 2 })
const byteUnits = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB']

function quantity(value, unit, signed = false) {
  if (value == null) return el('span', 'unrecorded', 'Unrecorded')
  const magnitude = Math.abs(value)
  const sign = signed && value !== 0 ? (value < 0 ? '−' : '+') : ''
  const exact = `${sign}${exactNumber.format(magnitude)} ${unit}`
  let display = compactNumber.format(magnitude)
  let showExact = magnitude >= 1000
  if (unit === 'bytes') {
    let scale = 0
    while (scale < byteUnits.length - 1 && magnitude >= 1024 ** (scale + 1)) scale++
    display = `${scaledNumber.format(magnitude / 1024 ** scale)} ${byteUnits[scale]}`
    showExact = scale > 0
  }
  const result = el('span', 'quantity', sign + display)
  if (showExact) result.append(el('small', 'exact', ` (${exact})`))
  return result
}

function renderContext(context) {
  byId('compaction-count').textContent = context ? count(context.compactions, 'compaction') : 'Compactions unrecorded'
  const history = byId('branch-history')
  history.hidden = context?.historyItems == null
  if (!history.hidden) {
    const size = context.historyBytes == null ? 'Size unknown' : quantity(context.historyBytes, 'bytes')
    history.replaceChildren(`History at branch end · ${count(context.historyItems, 'item')} · `, size)
  }
  byId('usage-input').replaceChildren(quantity(context?.usage.inputTokens, 'tokens'))
  byId('usage-output').replaceChildren(quantity(context?.usage.outputTokens, 'tokens'))
  byId('branch-context').hidden = false
}

function renderImprovements({ hints = [], checks = [], delegations = [] } = {}) {
  const items = []
  function evidence(text, ...ids) {
    const item = el('li', '', text)
    for (const id of new Set(ids)) {
      if (!indexById.has(id)) continue
      const button = el('button', '', `#${id}`)
      button.type = 'button'
      button.addEventListener('click', () => openLinkedStep(indexById.get(id)))
      item.append(' ', button)
    }
    items.push(item)
  }
  for (const hint of hints) {
    const bytes = hint.outputBytes ? ` (${exactNumber.format(hint.outputBytes)} bytes)` : ''
    evidence(hint.action + bytes, hint.relatedStepId, hint.compactionId, hint.stepId)
  }
  for (const check of checks) {
    const exit = check.exitCode == null ? '' : ` (exit ${check.exitCode})`
    const attempts = check.attempts == null ? '' : ' · ' + count(check.attempts, 'attempt')
    evidence([check.source, check.runner, check.result + exit + attempts].join(' · '), check.stepId)
  }
  for (const call of delegations) {
    evidence(`${call.operation} call ${call.ok ? 'returned' : 'failed'} · Check child results separately.`, call.stepId)
  }
  byId('improvements').hidden = !items.length
  byId('improvement-count').textContent = items.length
  byId('improvement-list').replaceChildren(...items)
}

function renderSpans(spans) {
  const list = byId('span-roots')
  byId('span-panel').hidden = !spans.length
  byId('span-count').textContent = spans.length
  const fragment = document.createDocumentFragment()
  const groups = new Map()
  const bySpanId = new Map(spans.map(span => [span.id, span]))
  for (const span of spans) {
    const item = el('li')
    const name = el('strong', '', span.name)
    const meta = [span.kind, `#${span.id}`, span.status === 'open' ? 'No end recorded' : span.status]
    if (span.durationMs != null) meta.push(duration(span.durationMs))
    if (span.parentId != null && !bySpanId.has(span.parentId)) meta.push(`Parent #${span.parentId} outside branch`)
    item.append(name, el('span', 'step-meta', meta.join(' · ')))
    if (span.callId) item.title = `Call ID: ${span.callId}`
    groups.set(span.id, { item })
  }
  for (const span of spans) {
    const { item } = groups.get(span.id)
    const parent = groups.get(span.parentId)
    if (parent) {
      if (!parent.children) {
        parent.children = el('ol')
        parent.item.append(parent.children)
      }
      parent.children.append(item)
    } else fragment.append(item)
  }
  list.replaceChildren(fragment)
}

function severityBadge(severity) {
  return el('span', `severity severity-${severity}`, severityLabels[severity])
}

function renderProblems(problems) {
  problemsByStep = new Map()
  for (const problem of problems) {
    const list = problemsByStep.get(problem.stepId) ?? []
    list.push(problem)
    problemsByStep.set(problem.stepId, list)
  }
  const box = byId('problems')
  box.hidden = !problems.length
  byId('problem-count').textContent = problems.length
  const items = problems.map(problem => {
    const button = el('button', 'problem')
    button.type = 'button'
    button.append(severityBadge(problem.severity), el('span', 'problem-title', problem.title), el('span', 'step-meta', `#${problem.stepId}`))
    if (problem.detail) button.title = problem.detail
    button.addEventListener('click', () => {
      const index = indexById.get(problem.stepId)
      if (index !== undefined) openLinkedStep(index)
    })
    const item = el('li')
    item.append(button)
    return item
  })
  byId('problem-list').replaceChildren(...items)
  box.open = problems.some(problem => problem.severity === 'high')
}

function announce(text) {
  byId('announcement').textContent = text
}

function message(text) {
  return el('p', 'message', text)
}

function showError(container, context, error, retry, retryLabel = 'Try again') {
  const box = el('div', 'feedback')
  const text = `${context}. ${error.message}`
  const button = el('button', 'retry', retryLabel)
  button.type = 'button'
  button.addEventListener('click', retry)
  box.append(message(text), button)
  container.replaceChildren(box)
  announce(text)
}

async function getJson(url, signal) {
  const response = await fetch(url, { signal })
  if (!response.ok) {
    const body = await response.json().catch(() => null)
    const error = new Error(body?.error || `Request failed (HTTP ${response.status}).`)
    error.status = response.status
    throw error
  }
  return response.json()
}

function showPane(pane, focus = false) {
  document.body.dataset.pane = pane
  for (const button of paneButtons) {
    button.setAttribute('aria-pressed', String(button.getAttribute('aria-controls') === pane))
  }
  if (focus) byId(`${pane}-heading`).focus()
}
for (const button of paneButtons) {
  button.addEventListener('click', () => showPane(button.getAttribute('aria-controls'), true))
}
document.querySelector('.skip').addEventListener('click', () => showPane('timeline', true))

function renderSessions() {
  const query = search.value.trim().toLowerCase()
  const matches = sessions.filter(s => [s.title, s.first_prompt, s.sessionRef].some(text => text?.toLowerCase().includes(query)))
  byId('session-count').textContent = query ? `${matches.length} / ${sessions.length}` : sessions.length
  if (!matches.length) {
    sessionList.replaceChildren(message(query ? 'No matching sessions.' : 'No persisted sessions found.'))
    return
  }
  const list = el('ul')
  for (const session of matches) {
    const button = el('button', 'session-row')
    button.type = 'button'
    button.dataset.id = session.id
    if (session.id === activeSession?.id) button.setAttribute('aria-current', 'true')
    button.append(el('span', 'session-name', session.title || session.first_prompt || session.id))
    if (session.title && session.first_prompt && session.first_prompt !== session.title) {
      button.append(el('span', 'session-preview', session.first_prompt))
    }
    const date = session.updated_at_ms || session.created_at_ms
    button.append(el('span', 'session-meta', [count(session.turn_count, 'turn'), date && dates.format(date), session.sessionRef].filter(Boolean).join(' · ')))
    button.addEventListener('click', () => openSession(session))
    const item = el('li')
    item.append(button)
    list.append(item)
  }
  sessionList.replaceChildren(list)
}

async function loadSessions() {
  search.disabled = true
  sessionList.setAttribute('aria-busy', 'true')
  sessionList.replaceChildren(message('Loading sessions…'))
  try {
    sessions = await getJson('/api/sessions')
    const updated = s => s.updated_at_ms || s.created_at_ms
    sessions.sort((a, b) => updated(b) - updated(a))
    search.disabled = false
    renderSessions()
    if (sessions.length) openSession(sessions[0], false)
    else announce('No persisted sessions found.')
  } catch (error) {
    showError(sessionList, 'Could not load sessions', error, loadSessions)
  } finally {
    sessionList.removeAttribute('aria-busy')
  }
}
search.addEventListener('input', () => {
  renderSessions()
  announce(count(sessionList.querySelectorAll('li').length, 'matching session'))
})

function setCaption(id, text) {
  const node = byId(id)
  node.textContent = text
  node.title = text
  node.hidden = !text
}

function openSession(session, navigate = true) {
  if (navigate && mobile.matches) showPane('timeline', true)
  if (session.id === activeSession?.id) return
  activeSession = session
  for (const button of sessionList.querySelectorAll('.session-row')) {
    if (button.dataset.id === session.id) button.setAttribute('aria-current', 'true')
    else button.removeAttribute('aria-current')
  }
  setCaption('session-title', session.title || session.first_prompt || 'Untitled session')
  setCaption('session-id', session.id)
  setCaption('workspace-path', session.workspace)
  byId('workspace').hidden = !session.workspace
  branch.replaceChildren(new Option('—', ''))
  branch.disabled = true
  loadTrace()
}

async function loadTrace(leaf, refresh = false) {
  clearTimeout(refreshTimer)
  request?.abort()
  request = new AbortController()
  const { signal } = request
  const previousId = leaf !== undefined ? steps[selected]?.id : undefined
  if (!refresh) {
    followLive.disabled = true
    renderSpans([])
    renderImprovements()
    steps = []
    indexById.clear()
    rows = []
    byId('branch-context').hidden = true
    byId('compaction-nav').hidden = true
    renderProblems([])
    selected = -1
    timeline.setAttribute('aria-busy', 'true')
    timeline.replaceChildren(message('Loading trace…'))
    timeline.scrollTop = 0
    byId('timeline').scrollTop = 0
    detail.replaceChildren(message('Select a step to view its details.'))
    byId('step-ref').textContent = ''
    for (const [button] of jumps) button.disabled = true
  }
  try {
    const url = `/api/sessions/${encodeURIComponent(activeSession.id)}`
    const trace = await getJson(leaf === undefined ? url : `${url}?leaf=${leaf}`, signal)
    if (signal.aborted) return
    if (refresh && !followLive.checked) return
    if (refresh && currentLeaf === trace.currentLeaf) return
    const selectionId = refresh ? steps[selected]?.id : previousId
    const timelineScroll = timeline.scrollTop
    const detailScroll = detail.scrollTop
    const focusId = document.activeElement?.dataset.stepId
    currentLeaf = trace.currentLeaf
    followLive.disabled = trace.selectedLeaf !== currentLeaf
    if (followLive.disabled) followLive.checked = false
    const options = trace.branches.map(b => new Option(`${b.current ? 'Current' : 'Reverted'} · leaf #${b.leaf}`, b.leaf))
    branch.replaceChildren(...(options.length ? options : [new Option('No branches', '')]))
    branch.value = String(trace.selectedLeaf ?? '')
    branch.disabled = options.length < 2
    rows = []
    steps = trace.steps
    indexById = new Map(steps.map((step, index) => [step.id, index]))
    renderSpans(trace.spans ?? [])
    renderImprovements(trace.improvements)
    renderContext(trace.context)
    renderProblems(trace.problems ?? [])
    renderTimeline()
    const previousIndex = indexById.get(selectionId)
    if (steps.length) {
      selectStep(previousIndex ?? 0)
      if (refresh) {
        timeline.scrollTop = timelineScroll
        detail.scrollTop = detailScroll
        if (focusId !== undefined) rows[indexById.get(Number(focusId))]?.focus({ preventScroll: true })
      } else announce(`${count(steps.length, 'step')} on ${branch.selectedOptions[0].textContent}.`)
    } else announce('No steps on this branch.')
  } catch (error) {
    if (signal.aborted) return
    followLive.checked = false
    if (leaf !== undefined && error.status === 400) {
      showError(timeline, 'Could not load branch', error, () => loadTrace(), 'Load current trace')
    } else {
      showError(timeline, 'Could not load trace', error, () => loadTrace(leaf))
    }
  } finally {
    if (!signal.aborted) {
      timeline.removeAttribute('aria-busy')
      if (followLive.checked && !followLive.disabled) refreshTimer = setTimeout(() => loadTrace(undefined, true), 1000)
    }
  }
}
branch.addEventListener('change', () => loadTrace(Number(branch.value) === currentLeaf ? undefined : Number(branch.value)))
followLive.addEventListener('change', () => {
  clearTimeout(refreshTimer)
  if (followLive.checked) loadTrace(undefined, true)
})

function statusBadge(status) {
  return el('span', `status status-${status}`, status === 'ok' ? 'OK' : status[0].toUpperCase() + status.slice(1))
}

function duration(ms) {
  return ms < 1000 ? `${ms} ms` : `${Number((ms / 1000).toFixed(2))} s`
}

function renderTimeline() {
  if (!steps.length) {
    timeline.replaceChildren(message('No steps on this branch.'))
    return
  }
  const fragment = document.createDocumentFragment()
  let list, heading
  for (const [index, step] of steps.entries()) {
    if (index === 0 || step.turn !== steps[index - 1].turn) {
      const group = el('section', 'turn-group')
      heading = el('h3', 'turn-head')
      if (step.kind !== 'turn') heading.textContent = step.turn === null ? 'Session events' : `Turn ${step.turn}`
      list = el('ol')
      group.append(heading, list)
      fragment.append(group)
    }
    const row = el('button')
    row.type = 'button'
    if (step.kind === 'turn') {
      row.className = 'turn-marker'
      row.append(el('span', 'turn-number', `Turn ${step.id}`), el('span', 'turn-title', step.title))
      const outcome = step.outcomes?.at(-1)?.outcome
      if (outcome) {
        const badge = el('span', `status status-${outcomeStatus[outcome] ?? 'incomplete'} turn-outcome`, outcome[0].toUpperCase() + outcome.slice(1))
        row.append(badge)
      }
      heading.append(row)
    } else {
      row.className = 'step-row'
      row.dataset.kind = step.kind
      const flagged = problemsByStep.get(step.id)
      if (flagged) row.dataset.problem = flagged.some(p => p.severity === 'high') ? 'high' : 'medium'
      const top = el('span', 'row-head')
      top.append(el('span', 'kind', kinds[step.kind]))
      if (step.status) top.append(statusBadge(step.status))
      const meta = [step.durationMs !== undefined ? duration(step.durationMs) : '', `#${step.id}`]
      top.append(el('span', 'step-meta', meta.filter(Boolean).join(' · ')))
      row.append(top, el('span', toolKinds.has(step.kind) ? 'row-title tool-title' : 'row-title', step.title))
      const item = el('li')
      item.append(row)
      list.append(item)
    }
    row.dataset.stepId = step.id
    row.addEventListener('click', () => {
      selectStep(index)
      if (mobile.matches) showPane('details', true)
      else announce(`Step details updated for ${kinds[step.kind]}, step ${step.id}.`)
    })
    rows.push(row)
  }
  timeline.replaceChildren(fragment)
}

function detailSection(title, id) {
  const section = el('section', 'detail-section')
  const heading = el('h3', '', title)
  if (id) {
    heading.id = id
    heading.tabIndex = -1
  }
  section.append(heading)
  return section
}

function turnInstruction(index) {
  const step = steps[index]
  // Without a turn marker, only use user messages already seen on this path.
  if (step.turn === null) {
    for (let i = index; i >= 0 && steps[i].turn === null; i--) {
      const entry = steps[i]
      if (entry.kind === 'undo' || entry.kind === 'redo') break
      if (entry.kind === 'user') return entry.fields.find(f => f.label === 'Message')?.text || entry.title
    }
    return ''
  }
  const input = steps.find(s => s.turn === step.turn && (s.kind === 'user' || s.kind === 'shell'))
  if (input?.kind === 'user') return input.fields.find(f => f.label === 'Message')?.text || input.title
  const command = input?.fields.find(f => f.label === 'Command')?.text
  return command || steps.find(s => s.kind === 'turn' && s.id === step.turn)?.title || ''
}

function stepButton(id) {
  const target = steps[indexById.get(id)]
  if (!target) return null
  const button = el('button', 'next-action')
  button.type = 'button'
  button.dataset.stepId = id
  button.append(el('span', 'kind', `${kinds[target.kind]} · #${id}`), el('span', 'next-title', target.title))
  button.addEventListener('click', () => openLinkedStep(indexById.get(id)))
  return button
}

function openLinkedStep(index) {
  selectStep(index)
  if (mobile.matches) showPane('details', true)
  else focusRow()
}

function contributorTable(groups) {
  const table = el('table', 'contributors')
  table.createCaption().textContent = 'Replayed serialized history before compaction'
  const header = table.createTHead().insertRow()
  for (const label of ['Item type', 'Items', 'Size']) {
    const cell = el('th', '', label)
    cell.scope = 'col'
    header.append(cell)
  }
  const body = table.createTBody()
  for (const group of groups) {
    const row = body.insertRow()
    const label = el('th', '', group.label)
    label.scope = 'row'
    row.append(label)
    row.insertCell().textContent = exactNumber.format(group.items)
    row.insertCell().append(group.bytes == null ? el('span', 'unrecorded', 'Unknown') : quantity(group.bytes, 'bytes'))
  }
  return table
}

function compactionDetails(step) {
  const data = step.compaction
  const overview = detailSection('Compaction', 'compaction-overview')
  if (step.time != null) overview.append(el('p', 'session-meta', `${dates.format(step.time)} · ${times.format(step.time)}`))
  const facts = el('dl', 'compaction-facts')
  function fact(label, value) {
    const row = el('div')
    const dd = el('dd')
    dd.append(value ?? el('span', 'unrecorded', 'Unrecorded'))
    row.append(el('dt', '', label), dd)
    facts.append(row)
  }
  fact('Trigger', data.trigger)
  fact('Focus', data.focus || (data.trigger ? 'None requested' : null))
  if (data.sizeSource === 'reconstructed') {
    fact('Size source', 'Replayed from retained journal entries. Byte counts measure serialized history excluding inline image data.')
  }
  fact('Items before', data.beforeItems?.toLocaleString())
  fact('Before compaction', quantity(data.beforeBytes, 'bytes'))
  fact(data.afterItems != null ? `After (${data.afterItems.toLocaleString()} items)` : 'After (summary only)', quantity(data.afterBytes, 'bytes'))
  if (data.retainedItems != null && data.retainedItems > 0) fact('Retained messages', `${data.retainedItems.toLocaleString()} items${data.retainedBytes != null ? ` · ${data.retainedBytes.toLocaleString()} bytes` : ''}`)
  if (data.nativeBytes != null && data.nativeBytes > 0) fact('Provider content', `${data.nativeBytes.toLocaleString()} bytes (excluded from summary)`)
  const change = data.beforeBytes != null && data.afterBytes != null ? data.afterBytes - data.beforeBytes : null
  const delta = quantity(change, 'bytes', true)
  if (change !== null) delta.prepend(change < 0 ? 'Reduction ' : change > 0 ? 'Growth ' : 'No change ')
  fact('Size change', delta)
  if (data.estimatedTokens != null) fact('Estimated input', quantity(data.estimatedTokens, 'tokens'))
  fact('Automatic threshold', data.thresholdTokens != null ? quantity(data.thresholdTokens, 'tokens')
    : data.trigger === 'manual' && data.thresholdBytes == null ? 'Not applicable' : quantity(data.thresholdBytes, 'bytes'))
  fact('Summary input tokens', quantity(data.inputTokens, 'tokens'))
  fact('Summary output tokens', quantity(data.outputTokens, 'tokens'))
  overview.append(facts)
  if (data.contributors?.length) overview.append(contributorTable(data.contributors))

  const related = detailSection('Related steps', 'compaction-related')
  if (data.sourceUserIds.length) {
    const sources = el('details', 'disclosure')
    sources.append(el('summary', '', `Earlier user messages (${data.sourceUserIds.length})`))
    const list = el('ul', 'source-list')
    for (const id of data.sourceUserIds) {
      const item = el('li')
      item.append(stepButton(id))
      list.append(item)
    }
    sources.open = data.sourceUserIds.length === 1
    sources.append(list)
    related.append(sources)
  } else related.append(message('No earlier user messages in this interval.'))

  related.append(el('h4', '', 'First agent action after compaction'),
    stepButton(data.followingActionId) ?? message('No following agent action recorded on this branch.'))
  const previous = stepButton(data.previousId)
  if (previous) related.append(el('h4', '', 'Previous summary used as input'), previous)

  const summary = detailSection('Summary', 'compaction-summary')
  const text = step.fields.find(field => field.label === 'Summary')?.text
  summary.append(text ? el('p', 'field-text', text) : message('No summary recorded.'))
  return [overview, summary, related]
}

function hostCallFailed(call) {
  return !call.ok || call.timedOut === true || (call.exitCode !== undefined && call.exitCode !== 0)
}

function hostCallTable(calls) {
  const table = el('table', 'host-calls')
  const header = table.createTHead().insertRow()
  for (const label of ['Call', 'Target', 'Result', 'Time']) {
    const cell = el('th', '', label)
    cell.scope = 'col'
    header.append(cell)
  }
  const body = table.createTBody()
  for (const call of calls) {
    const row = body.insertRow()
    row.insertCell().textContent = call.tool
    const target = row.insertCell()
    target.textContent = call.summary ?? ''
    if (call.inputRewritten) target.append(el('div', 'step-meta', 'Hook updated arguments'))
    if (call.requestedSummary !== undefined && call.requestedSummary !== call.summary) {
      target.append(el('div', 'step-meta', 'Requested: ' + call.requestedSummary))
    }
    const status = call.timedOut ? 'timeout' : hostCallFailed(call) ? 'failed' : 'ok'
    const result = row.insertCell()
    result.append(statusBadge(status))
    if (call.exitCode !== undefined) result.append(` exit ${call.exitCode}`)
    row.insertCell().textContent = call.durationMs !== undefined ? duration(call.durationMs) : ''
    if (call.error) {
      const errorRow = body.insertRow()
      errorRow.className = 'host-error'
      const cell = errorRow.insertCell()
      cell.colSpan = 4
      cell.textContent = call.error
    }
  }
  const wrapper = el('div')
  wrapper.append(el('h4', '', `SDK calls (${calls.length})`), table)
  return wrapper
}

function outcomeDetails(outcomes) {
  const section = detailSection('Turn outcome')
  for (const result of outcomes) {
    const facts = el('dl', 'compaction-facts')
    const fact = (label, value) => {
      if (value === undefined || value === '') return
      const row = el('div')
      row.append(el('dt', '', label), el('dd', '', String(value)))
      facts.append(row)
    }
    fact('Outcome', result.outcome)
    fact('Model calls', result.modelSteps)
    fact('Verification', result.verification)
    fact('Verification attempts', result.verificationAttempts)
    fact('Duration', result.durationMs !== undefined ? duration(result.durationMs) : undefined)
    fact('Goal signal', result.goalSignal)
    if (result.budgetExhausted !== undefined) fact('Budget exhausted', result.budgetExhausted ? 'Yes' : 'No')
    section.append(facts)
  }
  return section
}

function actionDetails(step, index) {
  const instruction = detailSection('User instruction')
  const text = turnInstruction(index)
  if (text) instruction.append(el('p', 'instruction field-text', text))
  else instruction.append(message('No user instruction recorded for this turn.'))

  const evidence = detailSection('Selected evidence')
  const metadata = el('div', 'evidence-meta')
  metadata.append(el('span', 'kind', kinds[step.kind]))
  if (step.userInitiated) metadata.append(el('span', 'step-meta', 'User-initiated execution'))
  if (step.status) metadata.append(statusBadge(step.status))
  const facts = []
  if (step.time !== null) facts.push(`${dates.format(step.time)} · ${times.format(step.time)}`)
  if (step.durationMs !== undefined) facts.push(duration(step.durationMs))
  if (step.endId !== undefined) facts.push(`Result #${step.endId}`)
  if (facts.length) metadata.append(el('span', 'step-meta', facts.join(' · ')))
  evidence.append(metadata)
  if (step.status === 'incomplete' && step.endId === undefined) {
    evidence.append(message('No completion record for this call.'))
  }
  if (step.title && !step.fields.some(field => field.text === step.title)) {
    evidence.append(el('p', 'evidence-title', step.title))
  }
  const fields = el('dl', 'fields')
  for (const field of step.fields) {
    fields.append(el('dt', '', field.label), el('dd', toolKinds.has(step.kind) || step.kind === 'skipped' ? 'field-text tool-text' : 'field-text', field.text))
  }
  evidence.append(fields)

  const sections = []
  const flagged = problemsByStep.get(step.id)
  if (flagged) {
    const notes = detailSection('Possible problems')
    const list = el('ul', 'problem-notes')
    for (const problem of flagged) {
      const item = el('li')
      item.append(severityBadge(problem.severity), el('span', '', problem.title))
      if (problem.detail) item.append(el('span', 'field-text', problem.detail))
      list.append(item)
    }
    notes.append(list)
    sections.push(notes)
  }
  sections.push(instruction)
  if (step.outcomes?.length) sections.push(outcomeDetails(step.outcomes))
  if (step.mcpCalls?.length) {
    const calls = detailSection('MCP calls', 'mcp-calls')
    for (const id of step.mcpCalls) {
      const link = stepButton(id)
      if (link) calls.append(link)
    }
    evidence.append(calls)
  }
  if (step.parentStepId !== undefined) {
    const parent = detailSection('Originating Python cell')
    parent.append(stepButton(step.parentStepId))
    evidence.append(parent)
  }
  if (step.spawnedSubagents) evidence.append(el('p', 'step-meta', count(step.spawnedSubagents, 'subagent') + ' spawned'))
  if (step.hostCalls?.length) evidence.append(hostCallTable(step.hostCalls))
  const latest = stepButton(step.contextCompactionId)
  if (latest) {
    const context = detailSection('Latest compaction')
    context.append(latest)
    sections.push(context)
  }
  const next = detailSection('Next agent action')
  next.append(stepButton(step.nextActionId) ?? message('No next agent action recorded for this step.'))
  return [...sections, evidence, next]
}

function jumpIndex(button, matches) {
  const start = button === firstCompaction ? -1 : selected
  return steps.findIndex((step, index) => index > start && matches(step))
}

function selectStep(index) {
  rows[selected]?.removeAttribute('aria-current')
  selected = index
  const step = steps[index]
  rows[index].setAttribute('aria-current', 'step')
  byId('step-ref').textContent = `#${step.id}`
  byId('compaction-nav').hidden = !isCompaction(step)
  detail.replaceChildren(...(isCompaction(step) ? compactionDetails(step) : actionDetails(step, index)))
  detail.scrollTop = 0
  for (const [button, matches] of jumps) button.disabled = jumpIndex(button, matches) < 0
}

function focusRow() {
  rows[selected].focus({ preventScroll: true })
  rows[selected].scrollIntoView({ block: 'nearest' })
}
for (const [button, matches] of jumps) {
  button.addEventListener('click', () => {
    const index = jumpIndex(button, matches)
    if (index < 0) return
    if (matches === isCompaction) openLinkedStep(index)
    else {
      selectStep(index)
      focusRow()
    }
  })
}
loadSessions()
