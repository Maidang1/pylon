"""Durable unread mail from direct children, peer roots and daemon clients."""

from __future__ import annotations

from typing import Any


class InboxSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def __call__(self) -> list[dict[str, str]]:
        """Drain all messages, returning only sender_session_id and message."""
        return await self._rpc.host_call_async("rlm.inbox", {})

    async def count(self) -> dict[str, Any]:
        """Return count, oldest_arrived_at_ms and classes without consuming messages."""
        return await self._rpc.host_call_async("rlm.inbox.count", {})

    async def read(
        self, sender: str | None = None, since_ms: int | None = None, before_ms: int | None = None,
        *, inbox_class: str | None = None,
    ) -> list[dict[str, Any]]:
        """Drain matching messages in arrival order. Match sender name or ID exactly
        and arrival time in [since_ms, before_ms), in epoch milliseconds.
        """
        args: dict[str, Any] = {}
        if inbox_class is not None:
            if not isinstance(inbox_class, str) or not inbox_class:
                raise TypeError("inbox_class must be a non-empty str or None")
            args["inbox_class"] = inbox_class
        if sender is not None:
            if not isinstance(sender, str) or not sender:
                raise TypeError("sender must be a non-empty str or None")
            args["sender"] = sender
        for key, value in (("since_ms", since_ms), ("before_ms", before_ms)):
            if value is not None:
                if isinstance(value, bool) or not isinstance(value, int) or value < 0:
                    raise TypeError(f"{key} must be a non-negative int or None")
                args[key] = value
        return await self._rpc.host_call_async("rlm.inbox.read", args)
