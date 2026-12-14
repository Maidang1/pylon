# Images and video

Pylon accepts local media with a prompt or a Python tool result. Use a vision-capable model. [Google Gemini](gemini.md) accepts short MP4 and WebM clips through GenerateContent. Responses, Chat Completions and Anthropic can receive sampled still images.

To use a separate model for screenshots, see [model routing](model-routing.md).

## Compose a prompt in the terminal

Run one command per file. Each successful command adds images to the current draft. Add a caption and submit when ready.

```text
/attach 'shots/before change.png'
/attach-image shots/after.png
/attach --clipboard
/attach-video --frames 4 recordings/repro.mp4
```

- `/attach` and `/attach-image` accept PNG, JPEG, GIF and WebP. Relative paths start at the workspace. Quoted paths, backslash-escaped spaces, `~/` and local `file://` URLs work. Pylon reads the local file and checks its signature. It never fetches an HTTP URL for these commands.
- Paste an absolute image path, a local file URL or an image data URL directly. A list of image paths or URLs on separate lines adds them in order. Mixed paths and prose stay together as text. The shell editor treats pastes as text.
- Ctrl+V reads the clipboard on the machine running the TUI. The [shortcut](terminal-bindings.md) is `app.clipboard.pasteImage`. Use `/attach --clipboard` if the terminal consumes that key. macOS uses AppKit through `osascript`. Linux uses `wl-paste` on Wayland and `xclip` on X11. For remote terminals, make the file available on the remote host first.
- `/attach-video FILE` attaches the original MP4 or WebM on Google and samples up to six frames on other protocols. `--native` requires Google. `--frames N` explicitly samples 1 to 12 stills on any protocol. A failed command keeps the draft and any earlier attachments.
- Native clips can include audio. The TUI accepts up to 5 MiB per clip and checks the container and video track markers. It does not transcode. For another format, an oversized recording or an endpoint that refuses video, run `/attach-video --frames 6 FILE`. Each successful native attachment appears as a video chip.

## Return media from a Python cell

The kernel preloads both async helpers. Images returned from a model's Python tool call reach the next model step. A direct `!python` cell runs without a model step. To send your own screenshot as prompt input, use the editor commands above.

Relative paths start in the kernel's current directory. Files in one call are processed in argument order. If one file fails, that call adds nothing. Earlier successful calls in the same cell remain attached.

```python
print(await attach_image("before.png", "after.png"))
print(await attach_video("screen.webm", frames=6))
```

For an in-memory screenshot use `display.image(png_bytes)`. All three methods share a 5 MiB limit per cell, measured before base64 encoding. The next cell starts with an empty attachment list. Avoid printing encoded data.

`attach_image` reads up to 20 MB per source. When Pillow is available it checks decoding and rejects images over 36 megapixels. Images over 1200 pixels on the long side or 262,500 bytes are converted to a smaller JPEG. Conversion uses the first frame of an animation and places transparent pixels on gray. Without Pillow the helper checks the file signature and uses the original bytes within the cell budget. The returned summary makes this visible. The input files stay unchanged.

`await attach_video("screen.mp4")` attaches original bytes to a Google session. It checks the active protocol on every cell and raises an error with a sampling example for unsupported providers. MP4 and WebM clips share the 5 MiB cell budget with images. Native attachments require no FFmpeg installation.

Specify `frames=N` to sample up to N frames per file. Install FFmpeg with `ffmpeg` and `ffprobe` on the kernel's PATH. The TUI can also sample locally without `ffprobe` when duration information is unavailable.

The sampler targets the start of each equal segment of the clip. If duration is unknown, it targets two-second intervals from the beginning. Short or sparse videos can produce fewer frames. Frames are JPEG images in time order with the aspect ratio preserved inside 1024 × 1024. Temporary frame files are removed after reading. Audio and motion between samples are unavailable. For a precise moment, extract a separate still at that timestamp and attach the still.

## ACP and daemon behavior

ACP `session/prompt` accepts `image` blocks with `mimeType` and base64 `data`. An embedded `resource` can supply an image via `resource.blob` and `resource.mimeType`. Its URI is included in the prompt text. A `resource_link` contributes only its URI. Invalid image encodings and unsupported video return invalid params (`-32602`) before the model is called. Send sampled frames as individual images.

The daemon accepts ordered image and video data URLs in `prompt.submit.images`. It checks the active provider before admitting native video. Portable history uses `input_image` and `input_video`. Google receives `inlineData`. Responses receives `input_image` and Anthropic receives base64 image sources. When resuming a video session on another protocol, the outgoing request replaces the video with an omission notice. Returning to Google restores access to the clip while it remains in context. Session journals and exports can contain the original bytes. Treat both as sensitive.

The ACP bridge opts into `workspace.select.tool_images`. An attached client with this flag receives a live `ptc.images` event with `id` and `images` for its own session. ACP converts it to image content in a `tool_call_update` with the same `toolCallId`. The usual completion update still carries status, stdout and errors. Video bytes stay out of this image-only event. Ordinary observers see attachment counts in `ptc.exec_end` as `image_count` and `video_count`. The extra event has sequence zero and is absent from the event journal and replay.

## Prime Agent reference

At `35ca7fa`, the file helpers live in `skills/attach-image/src/attach_image/attach_image.py` and `skills/attach-video/src/attach_video/attach_video.py`. Terminal input is handled by `crates/pa-tui/src/image_load.rs`, `clipboard_image.rs` and `session_ui/prompt.rs`. ACP blocks and tool updates are defined in `crates/pa-daemon/src/acp/types.rs` and `wire_events.rs`.

Prime uses `video_url` on compatible Chat Completions models in `crates/pa-ai/src/providers/openai_completions/convert.rs`. Its `google_shared.rs` uses a video placeholder at this revision. Pylon extends the Google path with native inline video and keeps explicit frame sampling for all protocols.
