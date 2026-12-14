// Only the example below runs in the browser. No shell, model or filesystem access.
const examples = [[0, 0], [20, 2], [21, 3]] as const

export function checkPages(fixed: boolean) {
  return examples.map(([total, expected]) => {
    const actual = fixed ? Math.ceil(total / 10) : Math.floor(total / 10)
    return { total, expected, actual, pass: actual === expected }
  })
}
