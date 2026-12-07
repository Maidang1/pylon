import { afterEach, beforeEach, expect, spyOn, test } from "bun:test"
import { mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { pathToFileURL } from "node:url"
import { isMediaCommand, loadMediaAttachments } from "../src/client/media-attachments"

let workspace: string
const ffmpeg = Bun.which("ffmpeg")
const ffprobe = Bun.which("ffprobe")
const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a+HsAAAAASUVORK5CYII=", "base64")

beforeEach(async () => { workspace = await mkdtemp(join(tmpdir(), "pylon-media-test-")) })
afterEach(async () => { await rm(workspace, { recursive: true, force: true }) })

test("an explicit local image path becomes a draft image by file signature", async () => {
  const name = "a b; $(literal).bin"
  await writeFile(join(workspace, name), png)
  for (const path of [name, `"${name}"`, pathToFileURL(join(workspace, name)).href]) {
    expect(await loadMediaAttachments("/attach", path, workspace)).toEqual([
      { imageUrl: `data:image/png;base64,${png.toString("base64")}`, bytes: png.length },
    ])
  }
  expect(isMediaCommand("/attach-video")).toBe(true)
  expect(isMediaCommand("/attachment")).toBe(false)
})

test("input errors identify the file or missing decoder without adding a draft image", async () => {
  await writeFile(join(workspace, "text"), "not image bytes")
  await expect(loadMediaAttachments("/attach", "", workspace)).rejects.toThrow("Usage: /attach")
  await expect(loadMediaAttachments("/attach", "missing", workspace)).rejects.toThrow("File not found")
  await expect(loadMediaAttachments("/attach", ".", workspace)).rejects.toThrow("regular file")
  await expect(loadMediaAttachments("/attach", "text", workspace)).rejects.toThrow("Expected PNG")
  await expect(loadMediaAttachments("/attach-video", "https://example.org/clip.mp4", workspace)).rejects.toThrow("local file")
  const which = spyOn(Bun, "which").mockReturnValue(null)
  try {
    await expect(loadMediaAttachments("/attach-video", "text", workspace)).rejects.toThrow("requires ffmpeg on PATH")
  } finally {
    which.mockRestore()
  }
})

function makeClip(path: string, seconds: number) {
  const result = Bun.spawnSync([ffmpeg!, "-v", "error", "-f", "lavfi", "-i",
    "nullsrc=s=32x24:r=2,geq=lum=16+N*4:cb=128:cr=128",
    "-t", String(seconds), "-c:v", "ffv1", path])
  if (result.exitCode !== 0) throw Error(result.stderr.toString())
}

test.skipIf(!ffmpeg || !ffprobe)("samples across the clip in time order, including clips shorter than one second", async () => {
  const file = join(workspace, "my clip.mkv")
  makeClip(file, 18)
  const images = await loadMediaAttachments("/attach-video", file, workspace)
  expect(images).toHaveLength(6)
  const data = images.map(image => {
    expect(image.imageUrl).toStartWith("data:image/jpeg;base64,")
    const bytes = Buffer.from(image.imageUrl.split(",")[1]!, "base64")
    expect(bytes.length).toBe(image.bytes)
    return bytes
  })
  const decoded = Bun.spawnSync([ffmpeg!, "-v", "error", "-f", "image2pipe", "-c:v", "mjpeg", "-i", "pipe:0",
    "-vf", "scale=1:1", "-f", "rawvideo", "-pix_fmt", "gray", "pipe:1"], { stdin: Buffer.concat(data) })
  expect(decoded.exitCode).toBe(0)
  expect(decoded.stdout).toHaveLength(6)
  // Increasing test-source luma makes duplicates, reordering and clipping the tail visible.
  for (let i = 1; i < 6; i++) expect(decoded.stdout[i]! - decoded.stdout[i - 1]!).toBeGreaterThan(15)
  const short = join(workspace, "short.mkv")
  makeClip(short, 0.5)
  expect(await loadMediaAttachments("/attach-video", short, workspace)).toHaveLength(1)
})

test.skipIf(!ffmpeg)("ffmpeg alone samples every two seconds and reports decoding errors", async () => {
  const path = join(workspace, "fallback.mkv")
  makeClip(path, 5)
  const which = spyOn(Bun, "which").mockImplementation(name => name === "ffmpeg" ? ffmpeg : null)
  try {
    expect(await loadMediaAttachments("/attach-video", path, workspace)).toHaveLength(3)
    await writeFile(path, "invalid video")
    await expect(loadMediaAttachments("/attach-video", path, workspace)).rejects.toThrow("Could not extract video frames")
  } finally {
    which.mockRestore()
  }
})
