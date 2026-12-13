"""Visual tool results, kept separate from the cell's bounded stdout."""
from __future__ import annotations

import base64
import os
from pathlib import Path

_MAX_BYTES = 5 * 1024 * 1024


class DisplaySDK:
    def __init__(self) -> None:
        self._images: list[str] = []
        self._size = 0

    def image(self, source: str | os.PathLike[str] | bytes | bytearray | memoryview) -> None:
        """Attach a local PNG, JPEG, GIF or WebP file or screenshot to this tool result."""
        remaining = _MAX_BYTES - self._size
        if isinstance(source, (str, os.PathLike)):
            with Path(source).open("rb") as stream:
                data = stream.read(remaining + 1)
        elif isinstance(source, (bytes, bytearray, memoryview)):
            data = bytes(source)
        else:
            raise TypeError("display.image expects a local file path or image bytes")
        if len(data) > remaining:
            raise ValueError("Images exceed 5 MiB for this cell; crop or resize before displaying")
        if data.startswith(b"\x89PNG\r\n\x1a\n"):
            mime = "image/png"
        elif data.startswith(b"\xff\xd8\xff"):
            mime = "image/jpeg"
        elif data.startswith((b"GIF87a", b"GIF89a")):
            mime = "image/gif"
        elif data.startswith(b"RIFF") and data[8:12] == b"WEBP":
            mime = "image/webp"
        else:
            raise ValueError("Expected a PNG, JPEG, GIF or WebP image")
        self._images.append(f"data:{mime};base64," + base64.b64encode(data).decode("ascii"))
        self._size += len(data)

    def drain(self) -> dict[str, list[str]]:
        images, self._images = self._images, []
        self._size = 0
        return {"display_images": images} if images else {}
