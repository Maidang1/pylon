---
name: rlm-review-evidence
description: Distinguish the data a Python review loaded, tested and actually showed when auditing large logs or files.
---
Retain the full input in Python and record its source, branch and range. Print a count, the predicate used for each scan and a bounded sample with stable line numbers or record IDs.

```python
rows = fs.read(path).splitlines()
hits = [(i, line[:240]) for i, line in enumerate(rows, 1) if needle in line]
print(len(rows), "lines,", len(hits), "matches", hits[:5])
```

State how many items the predicate covered, what it could miss and which excerpts were inspected directly. Verify findings against callers or reproduction steps. Explicitly identify sampling, skipped files and truncated search output.
