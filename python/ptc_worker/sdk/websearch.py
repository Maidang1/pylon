"""Independent web search using a user-selected host service."""
from typing import Any


class WebSearchSDK:
    def __init__(self, rpc: Any):
        self._rpc = rpc

    async def __call__(
        self,
        query: str,
        *,
        max_output: int = 8192,
        timeout: int | None = None,
        num_results: int | None = None,
    ) -> str:
        """Return titles, links and snippets from the configured Serper or Eco endpoint."""
        return await self._rpc.host_call_async("websearch", {
            "query": query, "max_output": max_output, "timeout": timeout, "num_results": num_results,
        })
