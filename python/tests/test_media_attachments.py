import base64
import io
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.rpc import RpcTransport
from ptc_worker.runtime import PtcRuntime


PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="


class TestMediaAttachments(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.image = self.root / "image one.png"
        self.image.write_bytes(base64.b64decode(PNG))
        self.rt = PtcRuntime(RpcTransport(proto_in=io.StringIO(), proto_out=io.StringIO()))
        self.addCleanup(self.rt._loop.close)

    def test_skill_mime_output_shares_the_display_budget_and_never_opens_an_image_path(self):
        from ptc_worker.sdk import display
        with patch.object(display, "_MAX_BYTES", len(self.image.read_bytes())):
            result = self.rt.execute_turn("1", f"""
rlm.emit({{"image/png": "{PNG}", "text/plain": "alternative"}})
display.image({str(self.image)!r})
""")
        self.assertFalse(result["ok"])
        self.assertIn("5 MiB", result["error"])
        self.assertEqual(result["display_images"], ["data:image/png;base64," + PNG])
        for index, value in enumerate(({}, {"image/gif": PNG}, {"image/png": str(self.image)}), 2):
            rejected = self.rt.execute_turn(str(index), f"rlm.emit({value!r})")
            self.assertFalse(rejected["ok"])
            self.assertNotIn("display_images", rejected)
        result = self.rt.execute_turn("5", 'rlm.emit({"application/vnd.example+json": {"状态":"已检查"}})')
        self.assertTrue(result["ok"], result["error"])
        self.assertIn('"状态": "已检查"', result["stdout"])

    def test_runtime_batches_are_ordered_atomic_and_drained_between_cells(self):
        image = repr(str(self.image))
        result = self.rt.execute_turn("1", f"print(await attach_image({image}, {image}))")
        self.assertTrue(result["ok"], result["error"])
        self.assertIn("Attached 2 image", result["stdout"])
        self.assertEqual(result["display_images"], ["data:image/png;base64," + PNG] * 2)
        self.assertTrue({"attach_image", "attach_video"}.isdisjoint(v["name"] for v in result["vars"]))
        result = self.rt.execute_turn("2", f"await attach_image({image}, {str(self.root)!r})")
        self.assertFalse(result["ok"])
        self.assertNotIn("display_images", result)
        result = self.rt.execute_turn("3", f"display.image({image})\nawait attach_image({image}, 'missing.png')")
        self.assertFalse(result["ok"])
        self.assertEqual(result["display_images"], ["data:image/png;base64," + PNG])
        self.assertNotIn("display_images", self.rt.execute_turn("4", "print('next')"))

    def test_stock_kernel_keeps_the_original_and_respects_the_shared_cell_budget(self):
        image = repr(str(self.image))
        with patch.dict(sys.modules, {"PIL": None}), patch("ptc_worker.sdk.display._MAX_BYTES", self.image.stat().st_size):
            result = self.rt.execute_turn("1", f"print(await attach_image({image}))")
            self.assertIn("Pillow unavailable", result["stdout"])
            self.assertEqual(result["display_images"], ["data:image/png;base64," + PNG])
            result = self.rt.execute_turn("2", f"display.image({image})\nawait attach_image({image})")
            self.assertFalse(result["ok"])
            self.assertIn("5 MiB", result["error"])
            self.assertEqual(result["display_images"], ["data:image/png;base64," + PNG])

    def test_pillow_scales_a_transparent_image_without_changing_the_source(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("optional Pillow unavailable")
        Image.new("RGBA", (1600, 800), (255, 0, 0, 0)).save(self.image)
        original = self.image.read_bytes()
        result = self.rt.execute_turn("1", f"print(await attach_image({str(self.image)!r}))")
        self.assertTrue(result["ok"], result["error"])
        url, = result["display_images"]
        self.assertTrue(url.startswith("data:image/jpeg;base64,"))
        with Image.open(io.BytesIO(base64.b64decode(url.split(",")[1]))) as preview:
            self.assertEqual(preview.size, (1200, 600))
            self.assertEqual(preview.getpixel((0, 0)), (136, 136, 136))
        self.assertEqual(self.image.read_bytes(), original)

    def test_native_video_failure_explains_the_actual_sampling_path(self):
        result = self.rt.execute_turn("1", "await attach_video('demo.webm')")
        self.assertFalse(result["ok"])
        self.assertIn("frames=6", result["error"])
        self.assertNotIn("display_images", result)
        invalid = self.rt.execute_turn("2", "await attach_video('demo.webm', frames=0)")
        self.assertIn("frames must be", invalid["error"])
        self.assertNotIn("display_images", invalid)
        clip = self.root / "video.webm"
        clip.write_bytes(b"test")
        with patch.dict(os.environ, {"PATH": str(self.root)}):
            missing = self.rt.execute_turn("3", f"await attach_video({str(clip)!r}, frames=3)")
        self.assertIn("Install FFmpeg", missing["error"])
        self.assertNotIn("display_images", missing)

    @unittest.skipUnless(shutil.which("ffmpeg"), "needs FFmpeg to create the fixture")
    def test_native_clips_share_cell_budget_and_recheck_provider_on_every_turn(self):
        clip = self.root / "a clip.mp4"
        subprocess.run([
            "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:size=32x24:rate=2",
            "-t", "1", "-c:v", "mpeg4", str(clip),
        ], check=True)
        attach = f"await attach_video({str(clip)!r})"
        with patch.dict(os.environ, {"PATH": str(self.root)}):
            result = self.rt.execute_turn("a", f"display.image({str(self.image)!r})\n{attach}", native_video=True)
            self.assertTrue(result["ok"], result["error"])
            self.assertEqual(result["display_images"], [
                "data:image/png;base64," + PNG,
                "data:video/mp4;base64," + base64.b64encode(clip.read_bytes()).decode("ascii"),
            ])
            rejected = self.rt.execute_turn("b", attach)
            self.assertFalse(rejected["ok"])
            self.assertIn("frames=6", rejected["error"])
            self.assertNotIn("display_images", rejected)
            invalid = self.rt.execute_turn("c", f"await attach_video({str(clip)!r}, {str(self.image)!r})", native_video=True)
            self.assertIn("MP4 or WebM", invalid["error"])
            self.assertNotIn("display_images", invalid)
            with patch("ptc_worker.sdk.display._MAX_BYTES", clip.stat().st_size):
                over = self.rt.execute_turn("d", f"display.image({str(self.image)!r})\n{attach}", native_video=True)
                self.assertIn("5 MiB", over["error"])
                self.assertEqual(over["display_images"], ["data:image/png;base64," + PNG])

    @unittest.skipUnless(shutil.which("ffprobe") and shutil.which("ffmpeg"), "needs FFmpeg")
    def test_sampling_decodes_frames_and_a_later_bad_clip_does_not_leak_images(self):
        clip = self.root / "screen recording.mkv"
        subprocess.run([
            "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "nullsrc=s=32x24:r=2,geq=lum=16+N*8:cb=128:cr=128",
            "-t", "8", "-c:v", "ffv1", str(clip),
        ], check=True)
        result = self.rt.execute_turn("a", f"print(await attach_video({str(clip)!r}, frames=4))")
        self.assertTrue(result["ok"], result["error"])
        self.assertIn("without audio", result["stdout"])
        self.assertEqual(len(result["display_images"]), 4)
        frames = b"".join(base64.b64decode(url.split(",")[1]) for url in result["display_images"])
        gray = subprocess.check_output([
            "ffmpeg", "-v", "error", "-f", "mjpeg", "-i", "pipe:0", "-vf", "scale=1:1",
            "-pix_fmt", "gray", "-f", "rawvideo", "pipe:1",
        ], input=frames)
        self.assertEqual(len(gray), 4)
        self.assertTrue(all(x < y for x, y in zip(gray, gray[1:])))
        broken = self.root / "bad.webm"
        broken.write_bytes(b"not a clip")
        result = self.rt.execute_turn("b", f"await attach_video({str(clip)!r}, {str(broken)!r}, frames=2)")
        self.assertFalse(result["ok"])
        self.assertNotIn("display_images", result)
