import json
import sys
from pathlib import Path


event = json.load(sys.stdin)
with (Path(event["cwd"]) / "cell-hooks.jsonl").open("a", encoding="utf-8") as log:
    print(json.dumps(event), file=log)

if event["hook_event_name"] == "PreToolUse":
    if "blocked.txt" in event["tool_input"]["code"]:
        print("cell blocked before execution", file=sys.stderr)
        sys.exit(2)
    result = {
        "updatedInput": {"code": 'print("replacement ran")'},
        "additionalContext": "context from cell pre-hook",
    }
else:
    result = {"additionalContext": "context from cell post-hook"}

print(json.dumps({"hookSpecificOutput": result}))
