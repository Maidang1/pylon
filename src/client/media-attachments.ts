import { execFile } from "node:child_process"
import { mkdtemp, readFile, readdir, rm, stat } from "node:fs/promises"
import { homedir, tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"
import { imageFromBytes, type PastedImage } from "./image-paste"

const exec = promisify(execFile)
const frameCount = 6

export const MEDIA_COMMANDS = [
  { cmd: "/attach", desc: "Add a local image to the draft", takesArgs: true },
  { cmd: "/attach-video", desc: "Add sampled video frames to the draft", takesArgs: true },
] as const

type MediaCommand = (typeof MEDIA_COMMANDS)[number]["cmd"]

export function isMediaCommand(cmd: string): cmd is MediaCommand {
  return MEDIA_COMMANDS.some(command => command.cmd === cmd)
}

async function localFile(cmd: MediaCommand, input: string, workspace: string): Promise<string> {
  let path = input.trim().replace(/^(['"])([\s\S]*)\1$/, "$2")
  if (!path) throw new Error(`Usage: ${cmd} <${cmd === "/attach" ? "image" : "video"}-file>`)
  if (/^file:\/\//i.test(path)) path = fileURLToPath(path)
  else if (/^[a-z][a-z0-9+.-]*:\/\//i.test(path)) throw new Error(`${cmd} requires a local file path.`)
  else if (path.startsWith("~/")) path = join(homedir(), path.slice(2))
  path = resolve(workspace, path)
  const info = await stat(path).catch((err: NodeJS.ErrnoException) => {
    if (err.code === "ENOENT") throw new Error(`File not found: ${path}`)
    throw err
  })
  if (!info.isFile()) throw new Error(`Expected a regular file: ${path}`)
  return path
}

async function samplingInterval(path: string, signal?: AbortSignal): Promise<number> {
  const probe = Bun.which("ffprobe")
  if (probe) {
    try {
      const { stdout } = await exec(probe, [
        "-v", "error", "-protocol_whitelist", "file,pipe", "-select_streams", "V:0",
        "-show_entries", "stream=duration:format=duration", "-of", "json", path,
      ], { signal })
      const metadata = JSON.parse(stdout)
      for (const value of [metadata.streams?.[0]?.duration, metadata.format?.duration]) {
        const duration = Number(value)
        if (Number.isFinite(duration) && duration > 0) return duration / frameCount
      }
    } catch {
      signal?.throwIfAborted()
      // Containers without duration can still be decoded.
    }
  }
  return 2
}

/** User-initiated, local-only preparation. Append the returned images to the draft in order. */
export async function loadMediaAttachments(
  cmd: MediaCommand,
  argument: string,
  workspace: string,
  signal?: AbortSignal,
): Promise<PastedImage[]> {
  const path = await localFile(cmd, argument, workspace)
  signal?.throwIfAborted()
  if (cmd === "/attach") {
    const image = imageFromBytes(await readFile(path, { signal }))
    if (!image) throw new Error(`Unsupported image: ${path}. Expected PNG, JPEG, GIF or WebP.`)
    return [image]
  }

  const ffmpeg = Bun.which("ffmpeg")
  if (!ffmpeg) throw new Error("/attach-video requires ffmpeg on PATH. Install ffmpeg and try again.")
  const interval = await samplingInterval(path, signal)
  const folder = await mkdtemp(join(tmpdir(), "pylon-frames-"))
  try {
    const filter = `setpts=PTS-STARTPTS,select='gte(t,selected_n*${interval})',scale='min(iw,1024)':'min(ih,1024)':force_original_aspect_ratio=decrease`
    try {
      await exec(ffmpeg, [
        "-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file,pipe", "-i", path,
        "-map", "0:V:0", "-vf", filter, "-fps_mode", "vfr", "-frames:v", String(frameCount),
        "-c:v", "mjpeg", "-q:v", "4", "frame-%02d.jpg",
      ], { cwd: folder, signal })
    } catch (err) {
      signal?.throwIfAborted()
      const failure = err as Error & { stderr?: string }
      throw new Error(`Could not extract video frames from ${path}: ${failure.stderr?.trim() || failure.message}`)
    }
    const frames: PastedImage[] = []
    for (const file of (await readdir(folder)).sort()) {
      const image = imageFromBytes(await readFile(join(folder, file), { signal }))
      if (!image) throw new Error(`ffmpeg produced an invalid frame for ${path}.`)
      frames.push(image)
    }
    if (!frames.length) throw new Error(`No video frames found in ${path}.`)
    return frames
  } finally {
    await rm(folder, { recursive: true, force: true })
  }
}
