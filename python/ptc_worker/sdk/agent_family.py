"""Read-only family observations and daemon-addressed direct messages."""
from __future__ import annotations

from fnmatch import fnmatchcase
from pathlib import Path
from typing import Any


class Row(dict[str, Any]):
    """Keep the JSON representation and support Python attribute access."""

    def __getattr__(self, name: str) -> Any:
        try:
            value = self[name]
        except KeyError as exc:
            raise AttributeError(name) from exc
        if name == "session_dir" and value is not None:
            return Path(value)
        return value


class RLMSubagent(Row):
    """A direct child. Also usable as a Pylon collect or rename handle."""

    @property
    def activity(self) -> Row | None:
        kind = self.get("activity")
        return Row(kind=kind, tool_name=None) if kind else None


class RLMSpawnHandle(Row):
    @property
    def rlm_child_id(self) -> str:
        return self["id"]

    @property
    def session_name(self) -> str:
        return self["name"]


class RLMSendReceipt(Row):
    """Keep the original delivery dictionary, with the resolved child ID as metadata."""

    def __init__(self, payload: dict[str, Any]) -> None:
        super().__init__(payload)
        self.rlm_child_id: str | None = self.pop("rlm_child_id", None)


class RLMChildResult(RLMSpawnHandle):
    @property
    def status(self) -> str:
        return {"killed": "cancelled", "failed": "error"}.get(self["status"], self["status"])

    @property
    def answer_text(self) -> str | None:
        return self.get("result") if self.status == "done" else None

    @property
    def answer_preview(self) -> str | None:
        return self.get("summary") or None

    @property
    def error(self) -> str | None:
        if self.status in ("error", "cancelled"):
            return self.get("result") or self.status
        return None

    def __getattr__(self, name: str) -> Any:
        if name in ("cost_usd", "board_posts", "tool_uses", "replied_since_task", "factory_task_busy"):
            return self.get(name)
        return super().__getattr__(name)


class SessionTranscript:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def _read(self, start: int, limit: int, role: str | tuple[str, ...], agent: Any) -> dict[str, Any]:
        if type(start) is not int or type(limit) is not int or limit < 0:
            raise ValueError("start and limit must be integers and limit must be non-negative")
        patterns = (role,) if isinstance(role, str) else role
        if not isinstance(patterns, tuple) or not all(isinstance(p, str) for p in patterns):
            raise TypeError("role must be a glob or a tuple of globs")
        roles = [r for r in ("user", "assistant", "toolResult", "developer", "compactionSummary")
                 if any(fnmatchcase(r, p) or (r == "toolResult" and p == "tool") for p in patterns)]
        args = {"roles": roles, "start": start, "limit": limit}
        if agent is None:
            return await self._rpc.host_call_async("rlm.session.messages", args)
        return await self._rpc.host_call_async("agent_observe.session_messages", {**args, "target": _selector(agent)})

    async def messages(self, start: int = -10, limit: int = 10, *, role="*", agent=None) -> list[Row]:
        """Read the current branch of self or one family member without waking it."""
        result = await self._read(start, limit, role, agent)
        return [Row(row) for row in result["messages"]]

    async def count(self, role="*", *, agent=None) -> int:
        return (await self._read(0, 0, role, agent))["total"]


def _selector(target: Any) -> str:
    if isinstance(target, RLMSendReceipt) and target.rlm_child_id is not None:
        return target.rlm_child_id
    if isinstance(target, dict):
        target = target.get("rlm_child_id") or target.get("id") or target.get("session_id")
    if not isinstance(target, str):
        raise TypeError("InvalidTaskId: target must be a session name, ID, or subagent handle")
    if not target.strip():
        raise ValueError("target must not be empty")
    return target.strip()


class SubagentControls:
    async def list_subagents(self) -> list[RLMSubagent]:
        """Return running and retained direct children, including inactive ones."""
        data = await self._rpc.host_call_async("rlm.list_subagents", {})
        return [RLMSubagent(row) for row in data["subagents"]]

    async def delete_subagent(self, target: str | dict[str, Any]) -> RLMSubagent:
        """Retire one direct child, cancelling any remaining work in its subtree."""
        data = await self._rpc.host_call_async("rlm.delete_subagent", {"target": _selector(target)})
        return RLMSubagent(data["subagent"])


class AgentObserveSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def list_agents(self) -> dict[str, Any]:
        """Inspect self, parent, siblings and direct children without waking them."""
        return await self._rpc.host_call_async("agent_observe.list", {})

    async def get_agent(self, target: str) -> dict[str, Any]:
        return await self._rpc.host_call_async("agent_observe.get", {"target": _selector(target)})

    async def recent_messages(self, target: str, limit: int = 8, max_chars: int = 800) -> dict[str, Any]:
        """Return the last 1–50 messages, each limited to 80–2000 characters."""
        if type(limit) is not int or type(max_chars) is not int:
            raise TypeError("limit and max_chars must be integers")
        if not 1 <= limit <= 50 or not 80 <= max_chars <= 2000:
            raise ValueError("limit must be 1–50 and max_chars must be 80–2000")
        return await self._rpc.host_call_async("agent_observe.recent", {
            "target": _selector(target), "limit": limit, "max_chars": max_chars,
        })


class AgentMessageSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def send(
        self, message: str, broadcast_message: str | None = None, *,
        receiver_role: str | None = None, receiver_name: str | None = None,
    ) -> dict[str, Any]:
        """Message a parent, sibling or child. send("all", text) stays in this family."""
        if broadcast_message is not None:
            if message != "all" or receiver_role is not None or receiver_name is not None:
                raise TypeError('use send("all", message) for a family broadcast')
            args = {"target": "all", "message": broadcast_message}
        else:
            if receiver_role not in ("parent", "sibling", "child"):
                raise ValueError("receiver_role must be parent, sibling or child")
            if receiver_role == "parent":
                if receiver_name is not None:
                    raise ValueError("receiver_name must be omitted for parent messages")
            elif not isinstance(receiver_name, str) or not receiver_name.strip():
                raise ValueError("receiver_name is required for sibling and child messages")
            args = {"message": message, "receiver_role": receiver_role, "receiver_name": receiver_name}
        if not isinstance(args["message"], str):
            raise TypeError("message must be a string")
        result = Row(await self._rpc.host_call_async("agent_message.send", args))
        if "receipts" in result:
            result["receipts"] = [Row(item) for item in result["receipts"]]
        return result
