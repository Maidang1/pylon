import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.rpc import HostCallError
from ptc_worker.sdk.mcp import McpSDK


class TestDiscovery(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc = AsyncMock()
        self.mcp = McpSDK(self.rpc)

    async def test_invalid_scopes_never_reach_the_host(self):
        for value in (True, 0, 201, 1.5, "2"):
            with self.assertRaises(ValueError):
                await self.mcp.list_plugins(limit=value)
        for cursor in ("", "-1", "+2", "1_0", "1" * 513):
            with self.assertRaises(ValueError):
                await self.mcp.list_plugins(cursor=cursor)
        for query in ("", "   ", None, 1):
            with self.assertRaises(TypeError):
                await self.mcp.search_plugins(query)
        with self.assertRaises(ValueError):
            await self.mcp.list_plugins("ready")
        with self.assertRaises(ValueError):
            await self.mcp.search_tools("docs", limit=51)
        with self.assertRaises(TypeError):
            await self.mcp.call_tool("server", "read", [])
        self.rpc.host_call_async.assert_not_awaited()

    async def test_inventory_only_exposes_safe_fields_and_never_filters_schema_names(self):
        self.rpc.host_call_async.return_value = {"plugins": [{
            "serviceId": "docs", "aliases": ["safe", {"secret": "unsafe"}], "headers": {"auth": "unsafe"},
            "token": "unsafe", "credential": "unsafe", "label": "Docs",
        }], "nextCursor": "1"}
        result = await self.mcp.list_plugins("connected", limit=1)
        self.assertEqual(result, {"plugins": [{"serviceId": "docs", "label": "Docs", "aliases": ["safe"]}], "nextCursor": "1"})
        self.rpc.host_call_async.assert_awaited_with("mcp.list_plugins", {"connectionStatus": "connected", "limit": 1})
        schema = {"name": "read", "inputSchema": {"properties": {"tokenCount": {"type": "integer"}}}}
        self.rpc.host_call_async.return_value = schema
        self.assertEqual(await self.mcp.describe_tool("docs", "read"), schema)
        self.rpc.host_call_async.return_value = {"connections": [{"connectionId": "docs", "url": "private"}]}
        self.assertEqual(await self.mcp.list_connections(), [{"connectionId": "docs"}])

    async def test_aggregate_search_limits_scope_and_sanitizes_failures_but_single_scope_raises(self):
        async def host(method, args):
            if method == "mcp.list_connections":
                return {"connections": [{"connectionId": "off", "status": "not_connected"}] +
                        [{"connectionId": str(i), "status": "connected"} for i in range(10)]}
            self.assertEqual(method, "mcp.search_tools")
            connection = args["connectionId"]
            if connection == "1":
                raise HostCallError("private stderr and url")
            return [{"connectionId": connection, "name": "list", "description": "items"}]

        self.rpc.host_call_async.side_effect = host
        scope = await self.mcp.search_tools("items")
        self.assertTrue(scope["truncated"])
        self.assertEqual(scope["searched"], ["0", "2", "3", "4", "5", "6", "7"])
        self.assertEqual(len(scope["tools"]), 7)
        self.assertNotIn("private", str(scope))
        self.assertEqual(scope["unavailable"][0]["connectionId"], "1")
        self.assertEqual(self.rpc.host_call_async.await_count, 9)
        with self.assertRaises(HostCallError):
            await self.mcp.search_tools("items", "1")

    async def test_per_connection_status_timeout_and_alias_dispatch(self):
        async def host(method, args):
            if args["connectionId"] == "slow":
                await asyncio.sleep(10)
            return [{"name": "hello", "description": "greet", "inputSchema": {}}]

        self.rpc.host_call_async.side_effect = host
        results = await self.mcp.status(["fast", "slow"], 20)
        self.assertEqual(results[0]["tools"], [{"name": "hello", "description": "greet"}])
        self.assertEqual(results[1]["error"], "Connection timed out")
        self.rpc.host_call_async.side_effect = None
        await self.mcp.call_tool("fast", "hello")
        self.rpc.host_call_async.assert_awaited_with("mcp.call", {"server": "fast", "tool": "hello", "arguments": {}})
