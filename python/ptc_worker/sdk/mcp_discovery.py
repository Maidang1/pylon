"""Async MCP discovery over the host's trusted, live registry."""
from __future__ import annotations

import asyncio
from typing import Any

from ptc_worker.rpc import HostCallError


def _name(value: str, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise TypeError(f"{label} must be a non-empty string")
    return value


def _limit(value: int, maximum: int) -> int:
    if type(value) is not int or not 1 <= value <= maximum:
        raise ValueError(f"limit must be an integer between 1 and {maximum}")
    return value


def _inventory(rows: Any, fields: set[str], identity: str) -> list[dict[str, Any]]:
    """Filter inventory metadata only. Tool schemas and outputs belong to the server."""
    if not isinstance(rows, list):
        raise RuntimeError("Malformed MCP inventory")
    cleaned = []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get(identity), str) or not row[identity]:
            raise RuntimeError("Malformed MCP inventory entry")
        clean = {}
        for key, value in row.items():
            if key not in fields:
                continue
            if key in ("aliases", "connectionIds"):
                if isinstance(value, list):
                    clean[key] = [s for s in value if isinstance(s, str)]
            elif isinstance(value, (str, int, bool)) or value is None:
                clean[key] = value
        cleaned.append(clean)
    return cleaned


_COMMON = {"serviceId", "label", "state", "source", "usesOauth", "loginPending", "setupHint", "toolCount"}
_PLUGIN = _COMMON | {"connectionStatus", "connectionIds", "connectable", "aliases", "description", "category", "publisher"}
_CONNECTION = _COMMON | {"connectionId", "status", "transport"}


def _page(data: dict[str, Any]) -> dict[str, Any]:
    cursor = data.get("nextCursor")
    if cursor is not None and (not isinstance(cursor, str) or not cursor):
        raise RuntimeError("Malformed MCP continuation")
    return {"plugins": _inventory(data.get("plugins"), _PLUGIN, "serviceId"), "nextCursor": cursor}


def _failure(exc: Exception) -> str:
    if isinstance(exc, PermissionError):
        return "Connection or tool is excluded by policy"
    if isinstance(exc, KeyError):
        return "Unknown connection or tool"
    if isinstance(exc, TimeoutError):
        return "Connection timed out"
    return "Connection unavailable. Check /mcp."


class McpDiscovery:
    _rpc: Any

    async def list_plugins(
        self, connection_status: str | None = None, limit: int = 50, cursor: str | None = None
    ) -> dict[str, Any]:
        """Return a bounded page of catalog metadata without connecting to any service."""
        if connection_status not in (None, "connected", "not_connected"):
            raise ValueError("connection_status must be connected, not_connected or None")
        args: dict[str, Any] = {"limit": _limit(limit, 200)}
        if connection_status is not None:
            args["connectionStatus"] = connection_status
        if cursor is not None:
            if not isinstance(cursor, str) or len(cursor) > 512 or not cursor.isascii() or not cursor.isdecimal():
                raise ValueError("Expected a decimal cursor from list_plugins")
            args["cursor"] = cursor
        return _page(await self._rpc.host_call_async("mcp.list_plugins", args))

    async def search_plugins(self, query: str, limit: int = 10) -> dict[str, Any]:
        args = {"query": _name(query, "query").strip(), "limit": _limit(limit, 50)}
        return _page(await self._rpc.host_call_async("mcp.search_plugins", args))

    async def list_connections(self) -> list[dict[str, Any]]:
        """Return current enabled and trusted connection ids and live states."""
        data = await self._rpc.host_call_async("mcp.list_connections", {})
        return _inventory(data.get("connections"), _CONNECTION, "connectionId")

    async def _discover(self, action: str, connection: str, **args: Any) -> Any:
        args["connectionId"] = _name(connection, "connection")
        try:
            return await self._rpc.host_call_async("mcp." + action, args)
        except HostCallError as exc:
            code = str(exc).rsplit(": ", 1)[-1]
            if code in ("ServerDisabled", "ServerUntrusted", "ToolDisabled"):
                raise PermissionError(f"{code}. Check /mcp and tool policy.") from None
            if code in ("UnknownServer", "UnknownTool"):
                raise KeyError(code) from None
            raise

    async def list_tools(self, server: str) -> list[dict[str, Any]]:
        return await self._discover("list_tools", server)

    async def describe_tool(self, connection_id: str, tool: str) -> dict[str, Any]:
        return await self._discover("describe_tool", connection_id, tool=_name(tool, "tool"))

    async def search_tools(self, query: str, connection_id: str | None = None, limit: int = 20) -> dict[str, Any]:
        """Search one connection or the first eight connected servers in host order."""
        query = _name(query, "query").strip()
        limit = _limit(limit, 50)
        candidates = ([_name(connection_id, "connection")] if connection_id is not None else
                      [c["connectionId"] for c in await self.list_connections() if c["status"] == "connected"])
        tools, searched, unavailable = [], [], []
        for name in candidates[:8]:
            try:
                found = await self._discover("search_tools", name, query=query, limit=limit)
            except (HostCallError, PermissionError, KeyError, TimeoutError) as exc:
                if connection_id is not None:
                    raise
                unavailable.append({"connectionId": name, "error": _failure(exc)})
                continue
            searched.append(name)
            tools.extend(found[:limit - len(tools)])
        return {"tools": tools, "searched": searched, "unavailable": unavailable,
                "truncated": len(tools) == limit or len(candidates) > 8}

    async def status(self, servers: list[str], timeout_ms: float = 5000) -> list[dict[str, Any]]:
        """Return tool summaries with a separate deadline and failure result for each server."""
        async def inspect(name: str):
            try:
                async with asyncio.timeout(max(1, timeout_ms) / 1000):
                    rows = await self.list_tools(name)
                tools = [{"name": t["name"], "description": t["description"]} for t in rows]
                return {"server": name, "tools": tools, "error": None}
            except (HostCallError, PermissionError, KeyError, TimeoutError) as exc:
                return {"server": name, "tools": None, "error": _failure(exc)}

        return list(await asyncio.gather(*(inspect(_name(name, "connection")) for name in servers)))
