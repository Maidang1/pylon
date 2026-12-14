---
name: artifact
description: Publish a selected workspace file or directory to a configured private static Space, list the user's private artifacts, identify the account or delete a named artifact.
---

Use the preloaded Python `artifact` object when the user asks to publish or manage private artifacts. A request to create a local file alone does not authorize publication.

```python
account = await artifact.whoami()
items = await artifact.list(namespace="team", limit=20)
published = await artifact.publish("dist/report.html", title="Weekly report")
print(published["url"])
```

Inspect the selected files first. Use a dedicated output folder for a multi-file report. A single HTML file becomes `index.html` with no adjacent files. A directory includes its regular files, including hidden files outside the exclusion list. Remove sensitive data and external tracking links before publication. Never include credentials or a copy of a project by default.

Fresh publishes add a random suffix. To replace the complete contents of a specific private artifact, use `await artifact.publish("dist", namespace="team", slug="weekly", update=True)` only when the user asks for replacement. A successful result includes a commit ID. If the service reports an uncertain outcome, check the Space before retrying.

`await artifact.delete("team/weekly")` permanently deletes the named private static Space. Only delete the exact target the user requested. Public publishing is unavailable.

The host reads `artifact.endpoint` and `artifact.token` from the user's Pylon home config. If missing, point to `docs/artifacts-search.md`. Never ask for tokens in chat or pass them in Python.
