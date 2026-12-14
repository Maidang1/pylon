# Factory machine library

Use `pylon-agent factory list --json` or `rlm.factory.list()` to inspect the library. Each row has a name, description, version, author, source, path, kind and required_params. The CLI prints discovery warnings to stderr and includes them in the JSON result.

Pylon scans the immediate subdirectories of each location in order.

1. The project uses `<workspace>/.pylon/machines`.
2. The bundled library (`repo`) includes `builder`, `review-sweep` and `pr-manager` from Prime Agent 35ca7fa. Their original files and license ship in `factory_seeds.py`. A path such as `builtin:builder` selects that copy directly. Set `PYLON_MACHINES_DIR` to replace this level with a directory.
3. The user library uses `$PYLON_HOME/machines`, normally `~/.pylon/machines`.

Within a level, a directory with `machine.toml` takes its directory name. A folder with only `MACHINE.md` takes its declared name. Directories claim names first. A broken folder reserves its folder name and produces a warning. Explicit paths bypass name resolution. An import whose name is already claimed at a higher level remains accessible by its returned path.

## Share and convert

```sh
pylon-agent factory export builder --out ./share/builder.md
pylon-agent factory import ./share/builder.md --json
pylon-agent factory convert review-sweep --out ./sweep
pylon-agent factory validate ./sweep
pylon-agent factory compile ./sweep
```

These operations work offline with the installed Python runtime. Import validates a UTF-8 file before copying the original bytes into the user library. Export copies a named file to a new path. Copy a directory as a directory to include prompts and code. Import and export refuse to overwrite existing files. Conversion requires a new directory and checks the generated manifest before and after copying.

A v1 file begins with a frontmatter block delimited by `---`. Use one line each for name and description, with optional version and author. Quote values containing colons. Names contain up to 64 lowercase letters, digits and internal hyphens. Include exactly one fenced `machine-spec` JSON object.

````md
---
name: status
description: Summarize the current working tree.
---
```machine-spec
{"nodes":[{"id":"report","subagent":{"prompt":"Summarize the current working tree."},"outputs":[{"name":"summary","type":"text"}]}]}
```
````

A spec can use DAG nodes or states and transitions. DAG dependencies combine `depends_on` with input sources. Multiple dependencies form one join. Conversion writes `machine.toml` and one prompt per inline state. It doubles declared input placeholders once, keeps optional inputs, joins, model settings and resident leaves, and converts whole-second budgets. A null guard is an ordinary edge. Review the original output instructions after conversion. Directory agents hand back outputs through `await rlm.factory.emit(...)`.

The converter reconstructs typed outputs and ordered `[types]` fields from a compiled `emit` contract. The port names and their `text` or `json` representation must agree with the state. Two contracts can share a record name when their ordered fields agree. The converter strips an exact compiler-generated instructions suffix so recompilation adds it once. Handwritten prompt content remains in place. Conflicting record definitions, unsupported field types and inconsistent ports fail before any destination files are created.

Guards such as those in `pr-manager`, harness references, imported Python calls and prebound parameters need manual adaptation. For a valid v1 spec, the converter reports independent conversion problems together on stderr before creating the destination. Each guarded transition includes its original JSON condition. A target with multiple joins or both a join and a plain edge cannot be converted.

## Compile and run

```sh
pylon-agent factory compile ./review --param topic=@notes.md --param limit=3
pylon-agent factory run builder --json
pylon-agent factory run ./share/builder.md --json
```

Compile prints JSON directly. Pass one `--param name=value` per binding. A leading `@` reads the full UTF-8 value relative to the workspace, including line endings. Text and file paths keep their spelling. Other types parse JSON or take a bare word for an enum. Binding reports unknown parameters, missing required values and type errors together. The directory compiler emits only declared limits, bound params, states, typed emit contracts and transitions. A compiled Python call identifies its module, callable and absolute directory. Compilation never imports that module.

Use `rlm.factory.describe("review")` to inspect a library entry before choosing parameters. For a directory, `params` lists the declarations with any defaults and descriptions. The preview `spec` omits all parameter values and retains executor placeholders such as `{task}`. The `files` array lists each source once, and `state_files` maps states to their sources. For a v1 file, the preview preserves its original spec and describes Python calls and harness references without resolving them. Use `rlm.factory.compile("review", params={"topic": "docs"})` for the bound spec. Both calls are synchronous and start no children.

### Directory roles and rubrics

A directory role shares model settings across states. Add the following to a format-1 manifest with a `topic` text parameter. Put the review instructions in `prompts/check.md`.

```toml
[roles.judge]
model = "fixture/reviewer"
thinking = "high"

[states.check]
entry = true
agent = { prompt = "prompts/check.md", role = "judge", thinking = "low", rubric = "quality.toml" }
outputs = { approved = "bool" }
```

The example model is a placeholder. Choose a configured model before running. Use either `agent.model` or `agent.role`. The state's `thinking` overrides the role default. Compilation resolves these settings onto the subagent. Foreground and managed runs pass them to the child launcher.

In `quality.toml`, write one or more rules in display order.

```toml
[[rule]]
id = "tests.coverage"
check = "Does a test exercise {{topic}}?"
default = "major"
```

Rule IDs are unique dotted lowercase words. The severity is `blocker`, `major`, `minor` or `nit`. Each check may refer to the state's inputs and machine parameters. The compiler places shared context first, then the prompt, the rubric and generated output or input instructions.

A state with `resident = true` must be a terminal agent. Omit outputs, next, route, retries and foreach. Foreground runs return a handle on admission. A [managed resident](local-factory.md#resident-agents) keeps its driver running until stop or a run limit.

Record fields can use a trailing `?` to allow omission. Leave an absent field out of the object. An explicit `null` in a record field fails validation, including for a `json?` field. Every output and every list item must have a required type.

A `file` parameter is a nonempty path string. For example, `--param source=notes.md` passes the path and `--param source=@path.txt` reads a path from the file. A top-level agent `file` output compiles to a JSON port with a typed `file` emit contract. [Publishing a file](local-factory.md#file-outputs) copies its bytes from the workspace into a fresh location in child session storage. Downstream states receive the absolute path of that copy. Python outputs and outputs nested inside lists or records cannot use this type.

### V1 execution

Compiling a v1 file returns its original spec. It takes no extra parameters. Use `rlm.factory.validate(name)` or `await rlm.factory.run(name)` in a session. Without an `emit` contract, v1 text ports capture the child's answer and JSON ports capture a named value from a fenced or trailing object. A state with an `emit` contract uses the typed SDK and the [output repair rules](local-factory.md#output-checks-and-repair). The graph uses retries, conditional transitions, [independent joins](local-factory.md#independent-joins-in-v1-machines) and bounded re-entry. A foreground resident retains its child handle for follow-ups through `await rlm.send(task_id, message)` in that parent session. A local Python call must point into the workspace and still goes through execution approval.

In an active Python session, a v1 state can specify `"subagent": "reader"`. Resolution checks the [continual harness](refine.md) by ID and then by title. Use `global:reader` to select the shared role. Its content provides the prompt template. Optional metadata keys `model` and `thinking` pass through the standard child launch checks. Missing roles fail before admission. The managed driver receives a snapshot of the resolved prompts, so later edits to the roles do not change that run. Offline compile, import and export preserve literal references. A standalone CLI validation or run lacks the owning session and needs inline prompts.

## Offline protocol

The native client invokes `factory_validate.py` with Python isolation flags `-I -S` and sends one JSON object on stdin. `workspace` and `home` choose the roots, `command` selects the operation and `path` carries a name or path. The default command is validate. Compile accepts a `bindings` array of raw strings. Convert and export require `out`. Import returns `ok`, `name`, `path` and `created`. Export includes `source`, and conversion includes relative `files`. Failures produce diagnostics and a nonzero exit code. These operations never open a daemon session.
