"""Root creation and child lifecycle helpers for a daemon kernel."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class SessionHandle:
    active_session_id: str
    session_id: str
    name: str
    session_file: Path | None
    model: str


@dataclass(frozen=True)
class Model:
    provider: str
    id: str
    name: str
    selector: str


@dataclass(frozen=True)
class ProgressReceipt:
    accepted: bool
    retry_after_ms: int | None = None


class SessionControls:
    async def create_session(self, prompt, name=None, model=None, thinking=None, cwd=None):
        """Prompt a new independent root with this root's permission mode."""
        if not isinstance(prompt, str) or not prompt.strip():
            raise ValueError("prompt must be a nonempty string")
        args = {"prompt": prompt}
        for key, value in (("name", name), ("model", model), ("thinking", thinking), ("cwd", cwd)):
            if value is not None:
                if not isinstance(value, str) or not value.strip():
                    raise ValueError(f"{key} must be a nonempty string")
                args[key] = value
        handle = await self._rpc.host_call_async("rlm.create_session", args)
        path = handle.get("session_file")
        handle["session_file"] = Path(path) if path else None
        return SessionHandle(**handle)

    async def find_models(self, query="", limit=8):
        if not isinstance(query, str) or type(limit) is not int:
            raise TypeError("query must be a string and limit an integer")
        rows = await self._rpc.host_call_async("rlm.find_models", {"query": query, "limit": limit})
        return [Model(**row) for row in rows["models"]]

    async def progress_note(self, message):
        """Update the parent roster without sending a new prompt."""
        if not isinstance(message, str):
            raise TypeError("message must be a string")
        message = message.strip()
        if not message or len(message.encode("utf-16-le")) > 1024:
            raise ValueError("progress note must be between 1 and 512 UTF-16 units")
        payload = await self._rpc.host_call_async("rlm.progress.note", {"message": message})
        return ProgressReceipt(**payload)

    async def end_turn(self):
        """Finish after the current tool batch, without another model request."""
        return await self._rpc.host_call_async("rlm.end_turn", {})

    async def rename(self, new_name, *, session_id=None):
        """Rename this session or one directly owned child by handle or ID."""
        if not isinstance(new_name, str):
            raise TypeError("new_name must be a string")
        if session_id is not None and not isinstance(session_id, str):
            if isinstance(session_id, dict):
                session_id = session_id.get("session_id") or session_id.get("id")
            else:
                session_id = getattr(session_id, "session_id", None)
            if not session_id:
                raise ValueError("expected a child handle or session ID")
        result = await self._rpc.host_call_async("rlm.rename", {"name": new_name, "session_id": session_id})
        return result["name"]

    async def inbox_read(self, sender=None, inbox_class=None, since_ms=None, before_ms=None):
        return await self.inbox.read(sender, since_ms, before_ms, inbox_class=inbox_class)

    async def inbox_count(self):
        return await self.inbox.count()
