---
name: edit
description: Make a focused file change after checking its surrounding code and project instructions.
---
Read `harness.instructions_for(directory)` and inspect the file with `fs.read(path)`. Choose a unique block that includes enough neighboring code to distinguish the intended occurrence.

```python
current = fs.read(path)
assert current.count(before) == 1
await edit(path=path, old_str=before, new_str=after)
assert fs.read(path) == current.replace(before, after, 1)
```

The async call checks the last read in this kernel and rejects files modified since then. Use `edit.create(path, content)` for a new file. Use `edit.replace(path, before, after, replace_all=True)` only after inspecting every match. If an edit conflicts with current contents, reread the file and preserve concurrent changes. Check the resulting diff and run the nearest relevant verification.
