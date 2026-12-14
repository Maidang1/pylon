from __future__ import annotations

from typing import Any, Callable, Coroutine, Optional

from ptc_worker.rpc import McpToolError
from ptc_worker.sdk.mcp_discovery import McpDiscovery, _name


class _McpServerProxy:
    def __init__(self, sdk: McpSDK, server: str) -> None:
        self._sdk = sdk
        self._server = server

    def __repr__(self) -> str:
        return f"<McpServerProxy {self._server!r}>"

    def __getattr__(self, attr: str) -> Callable[..., Coroutine[Any, Any, Any]]:
        if attr.startswith("_"):
            raise AttributeError(attr)
        tools = self._sdk.tools(self._server)
        matches = [
            t
            for t in tools
            if isinstance(t, dict)
            and isinstance(t.get("name"), str)
            and t["name"].replace("-", "_").replace(".", "_") == attr
        ]
        if not matches:
            raise AttributeError(f"MCP server {self._server!r} has no tool {attr!r}")
        if len(matches) > 1 or any(bool(t.get("attr_conflict")) for t in matches):
            names = [t["name"] for t in matches]
            raise AttributeError(
                f"MCP tool attribute {attr!r} on server {self._server!r} conflicts ({names}); use mcp.call({self._server!r}, <name>, ...) instead"
            )
        raw_name = matches[0]["name"]

        async def _invoke(**kwargs: Any) -> Any:
            return await self._sdk.call(self._server, raw_name, kwargs)

        _invoke.__name__ = attr
        return _invoke


class McpSDK(McpDiscovery):
    McpToolError = McpToolError

    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def servers(self) -> list[dict[str, Any]]:
        return self._rpc.host_call_sync("mcp.servers", {})

    def tools(self, server: str) -> list[dict[str, Any]]:
        return self._rpc.host_call_sync("mcp.tools", {"server": server})

    def describe(self, server: str, tool: str) -> dict[str, Any]:
        return self._rpc.host_call_sync("mcp.describe", {"server": server, "tool": tool})

    def search(self, query: str) -> list[dict[str, Any]]:
        return self._rpc.host_call_sync("mcp.search", {"query": query})

    async def call_tool(self, server: str, tool: str, arguments: Optional[dict[str, Any]] = None) -> Any:
        """Use the same approval, cancellation and result path as mcp.call."""
        if arguments is not None and not isinstance(arguments, dict):
            raise TypeError("arguments must be a dict or None")
        return await self.call(_name(server, "connection"), _name(tool, "tool"), arguments)

    async def call(self, server: str, tool: str, arguments: Optional[dict[str, Any]] = None) -> Any:
        return await self._rpc.host_call_async(
            "mcp.call",
            {
                "server": server,
                "tool": tool,
                "arguments": arguments if arguments is not None else {},
            },
        )

    def __getattr__(self, server: str) -> _McpServerProxy:
        if server.startswith("_"):
            raise AttributeError(server)
        return _McpServerProxy(self, server)
