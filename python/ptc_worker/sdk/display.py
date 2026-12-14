"""Visual tool results, kept separate from the cell's bounded stdout."""
from __future__ import annotations

import asyncio
import base64
import io
import json
import math
import os
import tempfile
from pathlib import Path

_MAX_BYTES = 5 * 1024 * 1024
_MAX_INPUT = 20_000_000
_INLINE_TARGET = 262_500


def _mime(data: bytes) -> str:
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if data.startswith((b"GIF87a", b"GIF89a")):
        return "image/gif"
    if data.startswith(b"RIFF") and data[8:12] == b"WEBP":
        return "image/webp"
    raise ValueError("Expected a PNG, JPEG, GIF or WebP image")


def _path(value: str | os.PathLike[str]) -> Path:
    path = Path(value).expanduser()
    if not path.is_file():
        raise FileNotFoundError(f"Expected a local regular file: {path}")
    return path.absolute()


def _video_mime(data: bytes) -> str:
    # Check the container and a video track marker, including clips with audio.
    # AVIF/HEIC and M4A also have an ftyp box. Matroska shares WebM's magic.
    if data[4:8] == b"ftyp" and data[8:12] in (
        b"isom", b"iso2", b"iso4", b"iso5", b"iso6", b"mp41", b"mp42", b"avc1", b"M4V ", b"dash", b"mmp4",
    ) and b"vide" in data and b"moov" in data:
        return "video/mp4"
    if data.startswith(b"\x1aE\xdf\xa3") and b"webm" in data[:128] and b"\x83\x81\x01" in data:
        return "video/webm"
    raise ValueError("Expected an MP4 or WebM video. Use frames=6 to sample other formats.")


def _image(path: Path) -> tuple[bytes, str]:
    with path.open("rb") as stream:
        data = stream.read(_MAX_INPUT + 1)
    if len(data) > _MAX_INPUT:
        raise ValueError(f"{path} exceeds 20 MB. Resize the source image first.")
    _mime(data)
    try:
        from PIL import Image, ImageOps
    except ImportError:
        # A stock kernel can still send screenshots that fit display.image's
        # existing cell budget. Only Pillow can inspect pixels and downsize.
        if len(data) > _MAX_BYTES:
            raise RuntimeError(f"Install Pillow to resize {path}, or crop it below 5 MiB.") from None
        return data, f"{path.name} (original file, Pillow unavailable)"
    with Image.open(io.BytesIO(data)) as source:
        if source.width * source.height > 36_000_000:
            raise ValueError(f"{path} exceeds 36 megapixels. Crop it first.")
        source.load()
        if max(source.size) <= 1200 and len(data) <= _INLINE_TARGET:
            return data, ""
        image = ImageOps.exif_transpose(source).convert("RGBA")
        image.thumbnail((1200, 1200))
        rgb = Image.new("RGB", image.size, (136, 136, 136))
        rgb.paste(image, mask=image.getchannel("A"))
        for quality in (85, 70, 55, 40):
            out = io.BytesIO()
            rgb.save(out, "JPEG", quality=quality)
            if out.tell() <= _INLINE_TARGET:
                return out.getvalue(), f"{path.name} rendered as {rgb.width}x{rgb.height} JPEG"
            rgb.thumbnail((max(1, rgb.width * 3 // 4), max(1, rgb.height * 3 // 4)))
    raise ValueError(f"Cannot shrink {path} for the model. Crop it first.")


async def _run(*args: str) -> bytes:
    try:
        proc = await asyncio.create_subprocess_exec(
            *args, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE
        )
    except FileNotFoundError:
        raise RuntimeError(f"Video sampling needs {args[0]} on PATH. Install FFmpeg.") from None
    try:
        out, err = await asyncio.wait_for(proc.communicate(), timeout=60)
    except BaseException as error:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
        if isinstance(error, TimeoutError):
            raise RuntimeError(f"{args[0]} took over 60 seconds. Try a shorter clip.") from None
        raise
    if proc.returncode:
        raise ValueError(f"{args[0]} could not decode video: {err.decode(errors='replace')[:500]}")
    return out


async def _sample(path: Path, count: int, directory: Path) -> list[Path]:
    common = ("-v", "error", "-protocol_whitelist", "file,pipe")
    timings = await _run(
        "ffprobe", *common, "-select_streams", "V:0", "-show_entries", "stream=duration:format=duration",
        "-of", "default=noprint_wrappers=1:nokey=1", str(path),
    )
    interval = 2.0
    for value in timings.split():
        if value != b"N/A":
            duration = float(value)
            if math.isfinite(duration) and duration > 0:
                interval = duration / count
                break
    filters = (
        f"setpts=PTS-STARTPTS,select='gte(t,selected_n*{interval})',"
        "scale='min(iw,1024)':'min(ih,1024)':force_original_aspect_ratio=decrease"
    )
    await _run(
        "ffmpeg", "-nostdin", *common, "-i", str(path), "-map", "0:V:0", "-vf", filters,
        "-fps_mode", "vfr", "-frames:v", str(count), "-q:v", "4", str(directory / "%04d.jpg"),
    )
    frames = sorted(directory.glob("*.jpg"))
    if not frames:
        raise ValueError(f"No video frames decoded from {path}")
    return frames


class DisplaySDK:
    def __init__(self) -> None:
        self.native_video = False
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
        mime = _mime(data)
        self._images.append(f"data:{mime};base64," + base64.b64encode(data).decode("ascii"))
        self._size += len(data)

    def emit(self, data: dict) -> None:
        """Represent a MIME bundle once, preferring an inline image to its text fallback."""
        if not isinstance(data, dict) or not data or not all(isinstance(key, str) for key in data):
            raise TypeError("emit expects a nonempty dict keyed by MIME type")
        for mime, payload in data.items():
            if mime in ("image/png", "image/gif", "image/jpeg", "image/webp"):
                raw = base64.b64decode(payload, validate=True)
                if _mime(raw) != mime:
                    raise ValueError("Image bytes do not match the supplied MIME type")
                self.image(raw)
                return
        for mime in ("text/markdown", "text/plain"):
            if mime in data:
                if not isinstance(data[mime], str):
                    raise TypeError(f"{mime} must contain text")
                print(data[mime])
                return
        # No terminal renderer is available for vendor MIME types. Preserve
        # their labels and JSON payloads in the normal bounded cell output.
        print(json.dumps(data.get("application/json", data), ensure_ascii=False, allow_nan=False))

    def _commit(self, batch: DisplaySDK) -> None:
        if self._size + batch._size > _MAX_BYTES:
            raise ValueError("Images exceed 5 MiB for this cell. Use fewer files or frames.")
        self._images.extend(batch._images)
        self._size += batch._size

    async def attach_image(self, *paths: str | os.PathLike[str]) -> str:
        """Add a group of images to this tool result in argument order."""
        if not paths:
            raise ValueError("attach_image requires at least one local image path")
        batch = DisplaySDK()
        notes = []
        for name in paths:
            data, note = _image(_path(name))
            batch.image(data)
            notes.append(note or str(name))
        self._commit(batch)
        noun = "image" if len(paths) == 1 else "images"
        return f"Attached {len(paths)} {noun}: " + ", ".join(notes)

    async def attach_video(self, *paths: str | os.PathLike[str], frames: int | None = None) -> str:
        """Request a native video, or explicitly sample stills with frames=N."""
        if not paths:
            raise ValueError("attach_video requires at least one local video path")
        if frames is None and not self.native_video:
            raise RuntimeError(
                "This provider does not support native video input. "
                "Use await attach_video(path, frames=6) for sampled still images without audio."
            )
        if frames is None:
            batch = DisplaySDK()
            for name in paths:
                path = _path(name)
                remaining = _MAX_BYTES - self._size - batch._size
                with path.open("rb") as stream:
                    data = stream.read(remaining + 1)
                if len(data) > remaining:
                    raise ValueError("Media exceed 5 MiB for this cell. Trim the clip or use frames=6.")
                mime = _video_mime(data)
                batch._images.append(f"data:{mime};base64," + base64.b64encode(data).decode("ascii"))
                batch._size += len(data)
            self._commit(batch)
            return f"Attached {len(paths)} native video(s): " + ", ".join(map(str, paths))
        if type(frames) is not int or not 1 <= frames <= 12:
            raise ValueError("frames must be an integer from 1 to 12")
        batch = DisplaySDK()
        notes = []
        for name in paths:
            path = _path(name)
            with tempfile.TemporaryDirectory(prefix="pylon-frames-") as temp:
                samples = await _sample(path, frames, Path(temp))
                for sample in samples:
                    batch.image(sample)
                notes.append(f"{path.name} ({len(samples)} frames)")
        self._commit(batch)
        return "Attached sampled stills in time order, without audio or native video: " + ", ".join(notes)

    def drain(self) -> dict[str, list[str]]:
        images, self._images = self._images, []
        self._size = 0
        return {"display_images": images} if images else {}
