from __future__ import annotations

from typing import Any


class UserSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def ask(self, question: str, options: list[str] | None = None) -> str | None:
        """Ask for an option or free text. Cancellation or no interactive client returns None."""
        if not isinstance(question, str) or not question.strip():
            raise ValueError("question must be a non-empty string")
        if options is not None and (
            not isinstance(options, list)
            or any(not isinstance(item, str) or not item.strip() for item in options)
        ):
            raise ValueError("options must be a list of non-empty strings")
        return await self._rpc.host_call_async("user.ask", {"question": question, "options": options or []})
