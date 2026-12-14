"""Private static artifacts. Paths and requests are checked by the host."""
from typing import Any


class ArtifactSDK:
    def __init__(self, rpc: Any):
        self._rpc = rpc

    async def whoami(self) -> dict[str, Any]:
        """Return the authenticated account, organizations and default namespace."""
        return await self._rpc.host_call_async("artifact.whoami", {})

    async def list(self, *, namespace: str | None = None, limit: int = 20) -> dict[str, Any]:
        """List private static Spaces visible to the configured account."""
        return await self._rpc.host_call_async("artifact.list", {"namespace": namespace, "limit": limit})

    async def publish(
        self,
        path: str,
        *,
        title: str | None = None,
        slug: str | None = None,
        namespace: str | None = None,
        private: bool = True,
        update: bool = False,
    ) -> dict[str, Any]:
        """Publish one workspace file or directory. Updating replaces the named bundle."""
        if private is not True:
            raise ValueError("Only private artifacts are supported")
        return await self._rpc.host_call_async("artifact.publish", {
            "path": path, "title": title, "slug": slug, "namespace": namespace,
            "private": private, "update": update,
        })

    async def delete(self, repo_id: str) -> dict[str, Any]:
        """Permanently delete a private static Space by namespace/slug."""
        return await self._rpc.host_call_async("artifact.delete", {"repo_id": repo_id})
