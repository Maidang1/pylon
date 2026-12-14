"""Coordination shared by the root session and all its descendants."""

from __future__ import annotations

from typing import Any


class BoardSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def post(
        self, topic: str, message: str, *, key: str | None = None,
        metadata: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Publish a post. Using the same (topic, key) replaces it with a new seq.

        The result contains post and updated. Omit metadata to keep the old value.
        Mention a child or sibling in the message with @name. The optional
        mentions list reports delivery per target. A woken worker resumes its
        conversation and a queued notice waits for its turn. Check the worker's
        result separately. A delivery failure leaves the post on the board.
        """
        return await self._rpc.host_call_async("rlm.board.post", {
            "topic": topic, "message": message, "key": key, "metadata": metadata,
        })

    async def read(
        self, topic: str | None = None, *, since_seq: int = 0, limit: int = 100,
    ) -> dict[str, Any]:
        """Return posts after since_seq, oldest first, plus board-wide latest_seq.

        On a full page, continue from posts[-1]["seq"] to avoid skipping posts.
        """
        return await self._rpc.host_call_async("rlm.board.read", {
            "topic": topic, "since_seq": since_seq, "limit": limit,
        })

    async def claim(self, key: str, *, ttl_s: float = 300, note: str = "") -> dict[str, Any]:
        """Acquire or renew a lease. Check acquired before starting work."""
        if isinstance(ttl_s, bool) or not isinstance(ttl_s, (int, float)) or not 0 < ttl_s <= 2_592_000:
            raise ValueError("ttl_s must be positive and at most 30 days")
        return await self._rpc.host_call_async("rlm.board.claim", {
            "key": key, "ttl_ms": max(1, round(ttl_s * 1000)), "note": note,
        })

    async def release(self, key: str) -> dict[str, bool]:
        """Return released=True only for a live lease held by this session."""
        return await self._rpc.host_call_async("rlm.board.release", {"key": key})

    async def vote(self, proposal_id: str, choice: str, *, rationale: str = "") -> dict[str, Any]:
        """Set this session's vote for a proposal and return the vote and tally."""
        return await self._rpc.host_call_async("rlm.board.vote", {
            "proposal_id": proposal_id, "choice": choice, "rationale": rationale,
        })

    async def tally(self, proposal_id: str, *, quorum: int | None = None) -> dict[str, Any]:
        """Read votes and counts. A tie or an empty poll has no leader."""
        return await self._rpc.host_call_async("rlm.board.tally", {
            "proposal_id": proposal_id, "quorum": quorum,
        })
