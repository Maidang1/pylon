pub const PTC_TOOL_SCHEMA_JSON =
    \\[{
    \\  "type": "function",
    \\  "name": "python_repl",
    \\  "description": "Execute Python 3.12 code in a persistent async REPL with preloaded SDK modules: fs, edit, search, sh, rlm, skills, mcp, harness. Variables persist across calls. The value of a trailing expression is echoed like an interactive REPL.",
    \\  "parameters": {
    \\    "type": "object",
    \\    "properties": {
    \\      "code": { "type": "string", "description": "Python code (top-level await allowed) to execute." }
    \\    },
    \\    "required": ["code"]
    \\  }
    \\}]
;
