import { readFileSync, statSync } from "node:fs"
import { isAbsolute } from "node:path"
import { fileURLToPath } from "node:url"

export interface PastedImage {
  imageUrl: string
  bytes: number
}

export function imageFromBytes(data: Buffer): PastedImage | undefined {
  let mime: string
  if (data.subarray(0, 8).equals(Buffer.from("89504e470d0a1a0a", "hex"))) mime = "png"
  else if (data[0] === 255 && data[1] === 216 && data[2] === 255) mime = "jpeg"
  else if (/^GIF8[79]a$/.test(data.toString("ascii", 0, 6))) mime = "gif"
  else if (data.toString("ascii", 0, 4) === "RIFF" && data.toString("ascii", 8, 12) === "WEBP") mime = "webp"
  else return
  return { imageUrl: `data:image/${mime};base64,${data.toString("base64")}`, bytes: data.length }
}

export function imageFromPaste(bytes: Uint8Array): PastedImage | undefined {
  const data = Buffer.from(bytes)
  const binary = imageFromBytes(data)
  if (binary) return binary
  const text = data.toString("utf8").trim()
  if (/^data:image\/(png|jpeg|gif|webp);base64,/i.test(text)) {
    return imageFromBytes(Buffer.from(text.slice(text.indexOf(",") + 1), "base64"))
  }
  try {
    let path = text.replace(/^(['"])(.*)\1$/, "$2").replace(/\\ /g, " ")
    if (path.startsWith("file://")) path = fileURLToPath(path)
    if (isAbsolute(path) && /\.(png|jpe?g|gif|webp)$/i.test(path) && statSync(path).isFile()) {
      return imageFromBytes(readFileSync(path))
    }
  } catch { /* Let ordinary path text reach the prompt. */ }
}

export function clipboardImage(): PastedImage {
  if (process.platform === "darwin") {
    const script = `
      ObjC.import('AppKit')
      const image = $.NSImage.alloc.initWithPasteboard($.NSPasteboard.generalPasteboard)
      if (!image.isNil()) {
        const bitmap = $.NSBitmapImageRep.imageRepWithData(image.TIFFRepresentation)
        const png = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}))
        ObjC.unwrap(png.base64EncodedStringWithOptions(0))
      }
    `
    const result = Bun.spawnSync(["osascript", "-l", "JavaScript", "-e", script])
    const image = imageFromBytes(Buffer.from(result.stdout.toString().trim(), "base64"))
    if (result.exitCode === 0 && image) return image
  } else if (process.platform === "linux") {
    const cmd = process.env.WAYLAND_DISPLAY ? "wl-paste" : "xclip"
    if (!Bun.which(cmd)) throw new Error(`Reading clipboard images requires ${cmd}.`)
    for (const mime of ["image/png", "image/jpeg", "image/webp", "image/gif"]) {
      const args = cmd === "wl-paste" ? ["--type", mime] : ["-selection", "clipboard", "-t", mime, "-o"]
      const result = Bun.spawnSync([cmd, ...args])
      const image = imageFromBytes(result.stdout)
      if (result.exitCode === 0 && image) return image
    }
  }
  throw new Error("No clipboard image available. Paste an image file path to attach it.")
}
