"""Factory graph scheduler. Only JSON data crosses a progress checkpoint."""

from __future__ import annotations

import asyncio
import json
import math
import re
from copy import deepcopy
from dataclasses import asdict

from .factory_files import verify_copies
from .factory_legacy import MarkdownState, passes
from .factory_machine import PLACEHOLDER, MachineError, State, check_value
from .factory_python import PythonFailure, call_python


def render(state: State, params, inputs, records=None):
    values = {**params, **inputs}
    displayed = {k: v if isinstance(v, str) else json.dumps(v, ensure_ascii=False) for k, v in values.items()}
    used = set()

    def substitute(match):
        name = match.group(1)
        used.add(name)
        return displayed[name]

    if isinstance(state, MarkdownState):
        if displayed:
            keys = "|".join(re.escape(k) for k in sorted(displayed, key=len, reverse=True))
            prompt = re.sub(rf"(?<!\{{)\{{({keys})\}}(?!\}})", substitute, state.prompt)
        else:
            prompt = state.prompt
    else:
        prompt = PLACEHOLDER.sub(substitute, state.prompt)
    extra = [f"- {key}: {displayed[key]}" for key in inputs if key not in used]
    if extra:
        prompt += "\n\n## Inputs\n" + "\n".join(extra)
    if state.outputs and not (isinstance(state, MarkdownState) and state.capture_answer):
        ports = ", ".join(f"{key}: {kind}" for key, kind in state.outputs.items())
        prompt += ("\n\n## Outputs\nBefore finishing, call await rlm.factory.emit(port=value, ...) "
                   f"with the following required ports: {ports}. "
                   "await rlm.factory.inputs() returns your inputs and parameters.")
        if records:
            prompt += "\nRecord types: " + json.dumps(records, ensure_ascii=False)
    return prompt


def checked_outputs(values, schema, *, complete, records=None, typed=True):
    if not isinstance(values, dict):
        raise MachineError("outputs: expected a JSON object")
    problems = []
    for name, value in values.items():
        if name not in schema:
            problems.append(f"outputs.{name}: undeclared port")
        elif typed and value is None:
            # Contract.check rejects null even for a json slot. Legacy answer
            # capture and Python calls without an emit contract use key presence.
            problems.append(f"outputs.{name}: null is not a value")
        else:
            try:
                check_value(value, schema[name], f"outputs.{name}", records)
            except MachineError as exc:
                problems.append(str(exc))
    if complete:
        missing = schema.keys() - values.keys()
        if missing:
            problems.append(f"outputs: missing {', '.join(sorted(missing))}")
    if problems:
        raise MachineError("\n".join(problems))


def finish_foreach(state, row):
    instances = row["instances"]
    outputs = {}
    for name, kind in state.outputs.items():
        values = [instance["outputs"][name] for instance in instances]
        if kind == "text":
            # Like Prime, an empty expansion has no captured text.
            if values:
                outputs[name] = "\n\n".join(values)
        else:
            outputs[name] = values
    result = "\n\n".join(instance["result"] for instance in instances if instance["result"])
    row.update(status="done", result=result, outputs=outputs)


class Halt(Exception):
    def __init__(self, status, reason):
        self.status = status
        self.reason = reason


def instances(row):
    return row["instances"] if "instances" in row else [row]


def requeue(item):
    """Retire a handle without losing the evidence of a previous attempt."""
    attempt = {k: item.pop(k) for k in ("id", "session_id", "status", "result", "error", "may_still_be_running") if k in item}
    item.setdefault("attempts", []).append(attempt)
    item.pop("prompted", None)
    item["status"] = "pending"


class FactoryGraph:
    def __init__(self, rlm, rpc, machine, params, checkpoint, progress, clock):
        self.rlm, self.rpc = rlm, rpc
        self.machine = machine
        self.progress, self.clock = progress, clock
        self.agents = {}  # child id -> (state, instance row, deadline)
        self.residents = 0
        self.calls = {}  # asyncio task -> (state, instance row, deadline)
        self.started = clock()
        if checkpoint:
            if checkpoint["name"] != machine.name or checkpoint["version"] != machine.version:
                raise MachineError("checkpoint belongs to a different machine")
            if params is not None and machine.bind(params) != checkpoint["params"]:
                raise MachineError("checkpoint parameters changed")
            self.data = deepcopy(checkpoint)
        else:
            self.data = {
                "name": machine.name, "version": machine.version, "params": machine.bind(params),
                "states": {sid: {"status": "pending"} for sid in machine.states},
                "queue": [sid for sid, state in machine.states.items() if state.entry],
                "bindings": {}, "joins": {}, "children": 0, "transitions": 0,
                "errors": [], "elapsed": 0, "resumed_limits": [],
            }
        self.params = self.data["params"]
        self.rows = self.data["states"]
        self.queue = self.data["queue"]
        # One source per control arrival. A target can be queued more than
        # once, including by two different guards on the same predecessor.
        self.edges = self.data.setdefault("pending_edges", [None] * len(self.queue))
        self.events = []
        self.bindings = self.data["bindings"]
        self.previous_time = self.data["elapsed"]
        if checkpoint:
            self.restore()
        self.deadline = None
        if machine.budget_seconds and "run.budget" not in self.data["resumed_limits"]:
            self.deadline = self.started + machine.budget_seconds - self.previous_time

    def restore(self):
        # The managed driver retires its old task tree before restoring us.
        # Never poll a previous session's child id or repeat an accepted item.
        if self.data.get("status") == "budget_exceeded":
            self.data["resumed_limits"].append(self.data["reason"])
        if failed := self.data.pop("rebind", None):
            # Binding failed before admission. Retry the same arrival against
            # its old feedback value, without spending another transition.
            self.rows[failed["sid"]] = failed["previous"]
            self.queue.insert(0, failed["sid"])
            self.edges.insert(0, failed.get("edge"))
        for sid in self.bindings:
            row = self.rows[sid]
            for item in instances(row):
                if item["status"] not in ("done", "pending"):
                    requeue(item)
                    item["retries_used"] = 0
            row.pop("error", None)
            if "instances" in row:
                row["status"] = "active"

    def report(self, status, reason=None):
        result = {key: self.data[key] for key in ("name", "children", "transitions", "states")}
        result.update(status=status, reason=reason)
        if self.data["errors"]:
            result["errors"] = self.data["errors"]
        return result

    async def save(self, status="running", reason=None):
        if self.progress:
            self.data.update(status=status, reason=reason, elapsed=self.previous_time + self.clock() - self.started)
            checkpoint = deepcopy(self.data)
            checkpoint["new_events"] = self.events
            await self.progress(deepcopy(self.report(status, reason)), checkpoint)
            self.events = []

    def event(self, kind, sid=None, item=None, **fields):
        if not self.progress:
            return
        if sid is not None:
            fields.update(node=sid, entry=self.rows[sid]["entries_used"] - 1)
        if item is not None:
            fields.update(instance=item.get("index", 0), attempt=item.get("attempt", 0))
        self.events.append({"kind": kind, **fields})

    def enqueue(self, source, target, guard=None):
        self.queue.append(target)
        edge = {"from": source, "to": target}
        if guard is not None:
            edge["when"] = guard
        self.edges.append(edge)

    def dequeue(self, sid):
        index = self.queue.index(sid)
        self.queue.pop(index)
        return self.edges.pop(index)

    def check_time(self):
        if self.deadline is not None and self.clock() >= self.deadline:
            raise Halt("budget_exceeded", "run.budget")

    def check_limit(self, counter, limit):
        name = f"run.max_{counter}"
        if self.data[counter] >= limit and name not in self.data["resumed_limits"]:
            raise Halt("budget_exceeded", name)

    def inputs(self, sid, state):
        bound = {}
        for name, source in state.inputs.items():
            producer, port = source.removesuffix("?").split(".")
            row = self.rows[producer]
            optional = source.endswith("?")
            if producer != sid and (producer in self.bindings or producer in self.queue):
                if row["status"] != "done":
                    return None
            outputs = row.get("outputs", {})
            if port in outputs:
                bound[name] = outputs[port]
            elif optional:
                bound[name] = [] if state.foreach and name == state.foreach.over else None
            elif row["status"] == "pending":
                return None
            else:
                raise MachineError(f"input {name!r}: {source} has no captured output")
        if state.foreach and not isinstance(bound[state.foreach.over], list):
            raise MachineError(f"foreach.over input {state.foreach.over!r}: expected a JSON array")
        return bound

    def ready_joins(self):
        # Each join edge owns a generation, including duplicate edges. Keep
        # the first key compatible with single-join checkpoints. The queued
        # edge and its signature persist together across a budget stop.
        for sid, state in self.machine.states.items():
            for index, group in enumerate(state.join_groups):
                if any(s in self.bindings or s in self.queue or self.rows[s]["status"] not in ("done", "failed")
                       for s in group):
                    continue
                key = f"{sid}#{index}" if index else sid
                signature = [self.rows[s]["entries_used"] for s in group]
                if self.data["joins"].get(key) != signature:
                    self.data["joins"][key] = signature
                    self.enqueue(group, sid)

    def settle(self, sid):
        row, state = self.rows[sid], self.machine.states[sid]
        self.bindings.pop(sid, None)
        if isinstance(state, MarkdownState):
            for guard, dst in state.guards:
                if passes(guard, row.get("outputs", {})):
                    self.enqueue(sid, dst, guard)
        elif state.route and row["status"] == "done":
            port, dot, field = state.route["on"].partition(".")
            value = row["outputs"][port]
            if dot:
                value = value[field]
            key = str(value).lower() if isinstance(value, bool) else value
            row["next"] = state.route[key]
            guard = {"output": port, "op": "eq", "value": value}
            if dot:
                guard["path"] = field
            self.enqueue(sid, row["next"], guard)
        else:
            for target in state.next:
                if not self.machine.states[target].join:
                    self.enqueue(sid, target)

    def fail(self, sid, item, reason, *, retry=False):
        state, row = self.machine.states[sid], self.rows[sid]
        item.update(status="failed", error=str(reason))
        if item.get("attempt"):
            self.event("settled", sid, item, status="error", error=str(reason))
        if retry and item.get("retries_used", 0) < state.retries:
            item["retries_used"] = item.get("retries_used", 0) + 1
            self.event("retry", sid, item, detail=str(reason))
            requeue(item)
            return
        if "index" in item:
            reason = f"instance {item['index']}: {reason}"
            row.update(status="failed", error=reason)
        error = f"{sid}: {reason}"
        self.event("node_error", sid, detail=str(reason))
        policy = state.failure_policy or self.machine.failure_policy
        if policy == "continue":
            for other in instances(row):
                if other["status"] == "pending":
                    other["status"] = "cancelled"
            self.data["errors"].append(error)
            self.settle(sid)
            return
        # Foreground calls retain the original failure report. The durable
        # driver can resume an escalation at the same entry.
        raise Halt("paused" if policy == "escalate" and self.progress else "failed", error)

    def enter(self):
        self.ready_joins()
        for sid in self.queue.copy():
            state, old = self.machine.states[sid], self.rows[sid]
            count = old.get("entries_used", 0)
            if count >= state.max_entries:
                old["blocked"] = old.get("blocked", 0) + 1
                self.dequeue(sid)
                self.event("max_entries_reached", sid)
                return True
            if sid in self.bindings:
                continue
            try:
                bound = self.inputs(sid, state)
            except MachineError as exc:
                edge = self.dequeue(sid)
                self.rows[sid] = {"entries_used": count + 1}
                if (state.failure_policy or self.machine.failure_policy) == "escalate":
                    self.data["rebind"] = {"sid": sid, "previous": old, "edge": edge}
                self.fail(sid, self.rows[sid], exc)
                return True
            if bound is None:
                continue
            transition = count > 0 or not state.entry
            if transition:
                self.check_limit("transitions", self.machine.max_transitions)
            edge = self.dequeue(sid)
            if edge:
                self.event("transition_fired", **edge)
            self.data["transitions"] += int(transition)
            row = {"status": "pending", "entries_used": count + 1}
            if count:
                history = old.pop("history", [])
                history.append(old)
                row["history"] = history
            self.rows[sid] = row
            self.event("state_entry", sid)
            self.bindings[sid] = bound
            if state.foreach:
                spec = state.foreach
                items = bound[spec.over]
                size = min(len(items), spec.max)
                bound[spec.over] = items[:size]
                row.update(instances=[{"index": i, "status": "pending"} for i in range(size)],
                           foreach={**asdict(spec), "total": len(items), "truncated": len(items) - size})
                self.event("foreach_expanded", sid, detail=f"{size}/{len(items)}")
                if not size:
                    finish_foreach(state, row)
                    self.settle(sid)
            return True
        return False

    def pending(self):
        for sid in self.bindings:
            for item in instances(self.rows[sid]):
                if item["status"] == "pending":
                    return sid, item
        return None

    async def admit(self, sid, item):
        state, row = self.machine.states[sid], self.rows[sid]
        inputs = self.bindings[sid]
        if state.foreach:
            over = state.foreach.over
            inputs = {**inputs, over: inputs[over][item["index"]]}
        values = {**self.params, **inputs}
        if state.kind == "agent":
            self.check_limit("children", self.machine.max_children)
        item["attempt"] = item.get("attempt", 0) + 1
        if state.kind == "python":
            timeout = state.budget_seconds or self.machine.budget_seconds or 60
            task = asyncio.create_task(call_python(self.rpc, self.machine.root, state.run, values, timeout))
            self.calls[task] = sid, item, self.clock() + timeout
        else:
            capture = isinstance(state, MarkdownState) and state.capture_answer
            context = {"inputs": values, "outputs": {} if capture else state.outputs}
            if self.machine.types:
                context["types"] = self.machine.types
            index = (row["entries_used"] - 1) * (state.foreach.max if state.foreach else 1) + item.get("index", 0)
            try:
                options = {"model": state.model} if state.model else {}
                if state.thinking:
                    options["thinking"] = state.thinking
                handle = await self.rlm.spawn(render(state, self.params, inputs, self.machine.types),
                                              name=state.child_label(index, item["attempt"]), _factory_context=context,
                                              **options)
            except RuntimeError as exc:
                self.fail(sid, item, exc)
                return
            self.data["children"] += 1
            item.update(id=handle["id"], session_id=handle["session_id"])
            if state.resident:
                # A resident never settles or releases its slot. Keep its binding
                # so resume can replace the child retired by the previous driver.
                item["status"] = "resident"
                self.residents += 1
                self.event("spawned", sid, item, child_id=item["id"])
                return
            end = self.clock() + state.budget_seconds if state.budget_seconds else None
            self.agents[handle["id"]] = sid, item, end
        row["status"] = item["status"] = "active"
        self.event("python_started" if state.kind == "python" else "spawned", sid, item, child_id=item.get("id"))

    def accept(self, sid, item, outputs):
        state, row = self.machine.states[sid], self.rows[sid]
        item.update(status="done", outputs=outputs)
        self.event("settled", sid, item, status="done")
        if item.get("result"):
            self.event("answer_captured", sid, item, answer=item["result"][:200])
        if state.foreach:
            if any(i["status"] != "done" for i in row["instances"]):
                return
            finish_foreach(state, row)
        self.settle(sid)

    async def agent_result(self, child):
        task_id = child["id"]
        sid, item, end = self.agents[task_id]
        state = self.machine.states[sid]
        active = child["status"] in ("running", "queued")
        if active:
            item["may_still_be_running"] = True
        else:
            item["result"] = child["result"]
        if sid not in self.bindings or not any(item is i for i in instances(self.rows[sid])):
            # A sibling failed under continue. A later arrival may have
            # opened a new entry while this old attempt was finishing.
            del self.agents[task_id]
            item["status"] = "active" if active else child["status"]
            return
        if end is not None and self.clock() >= end:
            del self.agents[task_id]
            self.fail(sid, item, f"states.{sid}.budget exceeded")
            return
        if not child["ok"]:
            del self.agents[task_id]
            self.fail(sid, item, f"child {child['status']}", retry=True)
            return
        if isinstance(state, MarkdownState) and state.capture_answer:
            del self.agents[task_id]
            try:
                outputs = state.capture(child["result"])
                checked_outputs(outputs, state.outputs, complete=True, typed=False)
            except MachineError as exc:
                self.fail(sid, item, exc, retry=True)
            else:
                self.accept(sid, item, outputs)
            return
        outputs = (await self.rpc.host_call_async("rlm.factory.outputs", {"id": task_id})
                   if state.outputs else {})
        try:
            checked_outputs(outputs, state.outputs, complete=True, records=self.machine.types)
            verify_copies(outputs, state.outputs, child.get("session_dir"))
        except MachineError as exc:
            if not item.get("prompted"):
                self.check_time()
                missing = [name for name in state.outputs if name not in outputs]
                args = ", ".join(f"{name}=..." for name in missing) or "..."
                await self.rlm.send(task_id, f"{exc}. Use await rlm.factory.emit({args}) to complete the declared outputs.")
                item["prompted"] = True
                self.event("repair_requested", sid, item, detail=str(exc))
                return
            del self.agents[task_id]
            # The original child already had a repair turn. Retrying could
            # introduce a second writer in the same workspace.
            self.fail(sid, item, f"{exc} (missing_output after one repair request)")
            return
        del self.agents[task_id]
        if item.get("prompted"):
            self.event("repaired", sid, item)
        self.accept(sid, item, outputs)

    async def poll(self):
        deadlines = [end for _, _, end in (*self.agents.values(), *self.calls.values()) if end is not None]
        if self.deadline is not None:
            deadlines.append(self.deadline)
        wait = min(0.25, max(0, min(deadlines) - self.clock())) if deadlines else 0.25
        if self.agents:
            snapshot = await self.rlm.collect(list(self.agents), timeout_ms=math.ceil(wait * 1000), wait_any=True)
            self.check_time()
            for child in snapshot:
                end = self.agents[child["id"]][2]
                if child["status"] in ("running", "queued") and (end is None or self.clock() < end):
                    continue
                try:
                    await self.agent_result(child)
                except RuntimeError as exc:
                    sid, item, _ = self.agents.pop(child["id"])
                    self.fail(sid, item, exc)
                await self.save()
        elif self.calls:
            await asyncio.wait(self.calls, timeout=wait, return_when=asyncio.FIRST_COMPLETED)
        self.check_time()
        for task, (sid, item, end) in list(self.calls.items()):
            if not task.done() and self.clock() < end:
                continue
            del self.calls[task]
            try:
                if not task.done():
                    task.cancel()
                    await asyncio.gather(task, return_exceptions=True)
                    raise TimeoutError
                outputs = task.result()
                state = self.machine.states[sid]
                checked_outputs(outputs, state.outputs, complete=True, records=self.machine.types,
                                typed=not (isinstance(state, MarkdownState) and state.capture_answer))
            except TimeoutError:
                self.fail(sid, item, f"states.{sid}.budget: Python time limit exceeded")
            except (PythonFailure, MachineError) as exc:
                self.fail(sid, item, exc, retry=True)
            except (RuntimeError, OSError) as exc:
                self.fail(sid, item, exc)
            else:
                item["result"] = json.dumps(outputs, ensure_ascii=False)
                self.accept(sid, item, outputs)
            await self.save()

    async def run(self):
        try:
            await self.save()
            while True:
                while self.residents + len(self.agents) + len(self.calls) < self.machine.max_parallel:
                    self.check_time()
                    pair = self.pending()
                    if pair:
                        await self.admit(*pair)
                        await self.save()
                    elif self.enter():
                        await self.save()
                    else:
                        break
                if self.agents or self.calls:
                    await self.poll()
                elif self.residents == self.machine.max_parallel and (self.queue or self.pending()):
                    raise Halt("failed", f"residents hold every max_parallel {self.machine.max_parallel} slot with work queued")
                elif self.queue:
                    raise Halt("failed", f"waiting for unavailable inputs: {', '.join(self.queue)}")
                else:
                    for row in self.rows.values():
                        if row["status"] == "pending":
                            row["status"] = "skipped"
                    errors = self.data["errors"]
                    if self.residents and self.progress and not errors:
                        # A managed driver's host retires its whole tree on exit.
                        # Keep it interruptible by factory stop and the run budget.
                        await self.save()
                        if self.deadline is None:
                            await asyncio.Event().wait()
                        else:
                            await asyncio.sleep(max(0, self.deadline - self.clock()))
                            raise Halt("budget_exceeded", "run.budget")
                    status, reason = ("failed", errors[0]) if errors else ("done", None)
                    break
        except Halt as stop:
            status, reason = stop.status, stop.reason
        finally:
            for task, (_, item, _) in self.calls.items():
                task.cancel()
                item["status"] = "interrupted"
            if self.calls:
                await asyncio.gather(*self.calls, return_exceptions=True)
        await self.save(status, reason)
        return self.report(status, reason)
