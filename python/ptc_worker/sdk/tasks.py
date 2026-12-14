"""Persistent goals, agent-owned recurring checks and context management."""
from __future__ import annotations

import re
from datetime import datetime, timezone


class GoalSDK:
    def __init__(self, rpc):
        self._rpc = rpc

    async def get(self):
        return await self._rpc.host_call_async("goal.get", {})

    async def create(self, objective: str, token_budget: int | None = None):
        if not isinstance(objective, str):
            raise TypeError("objective must be a string")
        data = {"objective": objective}
        if token_budget is not None:
            if type(token_budget) is not int or token_budget <= 0:
                raise ValueError("token_budget must be a positive integer")
            data["token_budget"] = token_budget
        return await self._rpc.host_call_async("goal.create", data)

    async def complete(self):
        return await self._rpc.host_call_async("goal.complete", {})


class CompactSDK:
    def __init__(self, rpc):
        self._rpc = rpc

    async def status(self):
        return await self._rpc.host_call_async("compact.status", {})

    async def run(self, instructions=None):
        if instructions is not None and not isinstance(instructions, str):
            raise TypeError("instructions must be a string")
        return await self._rpc.host_call_async("compact.run", {"instructions": instructions or ""})


def _interval(raw: str) -> int:
    match = re.fullmatch(r"(?:every\s+)?([0-9]+)\s*(s(?:ec(?:onds?)?)?|m(?:in(?:utes?)?)?|h(?:ours?)?|d(?:ays?)?)?", raw.strip().lower())
    if not match or int(match[1]) <= 0:
        raise ValueError("expected a positive interval such as 30s, 5m, 1h, every 2 days")
    return int(match[1]) * {"s": 1, "m": 60, "h": 3600, "d": 86400}[(match[2] or "s")[0]]


class HeartbeatSDK:
    """Internal recurring instructions. User-configured schedules stay separate."""

    def __init__(self, rpc):
        self._rpc = rpc

    async def _request(self, action, **values):
        data = {}
        for name, value in values.items():
            if value is None:
                continue
            if not isinstance(value, str):
                raise TypeError(f"{name} must be a string")
            if name == "interval":
                data["every_seconds"] = _interval(value)
            elif name == "status" and value not in ("pause", "resume"):
                raise ValueError("status must be pause or resume")
            elif name == "delivery_mode":
                mode = value.replace("-", "_")
                if mode not in ("steer", "follow_up"):
                    raise ValueError("delivery_mode must be steer or follow_up")
                data[name] = mode
            else:
                data[name] = value
        return await self._send(action, data)

    async def _send(self, action, data):
        result = await self._rpc.host_call_async("rlm_heartbeat." + action, data)
        for job in result.get("heartbeats", [result.get("heartbeat")]):
            if job is None:
                continue
            for key in ("created_at", "updated_at", "last_run_at", "next_run_at"):
                ms = job.pop(key + "_ms")
                job[key] = None if ms is None else datetime.fromtimestamp(ms / 1000, timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        return result

    async def list(self, include_inactive=False):
        if type(include_inactive) is not bool:
            raise TypeError("include_inactive must be a bool")
        return await self._send("list", {"include_inactive": include_inactive})

    async def create(self, instruction, interval=None, label=None, delivery_mode=None):
        return await self._request("create", instruction=instruction, interval=interval, label=label, delivery_mode=delivery_mode)

    async def update(self, id, instruction=None, interval=None, label=None, status=None, delivery_mode=None):
        return await self._request("update", id=id, instruction=instruction, interval=interval, label=label, status=status, delivery_mode=delivery_mode)

    async def delete(self, id):
        return await self._request("delete", id=id)
