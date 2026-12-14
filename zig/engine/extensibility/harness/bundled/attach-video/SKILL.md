---
name: attach-video
description: Inspect local recordings as original Gemini videos or sampled still images.
---

On a Google Gemini session, request the original MP4 or WebM if motion or sound matters. Keep the combined media in one cell under 5 MiB.

```python
print(await attach_video("recordings/repro.mp4"))
```

For other providers, larger files or a quick visual check, use local FFmpeg to sample frames in presentation order.

```python
print(await attach_video("recordings/repro.mp4", frames=6))
```

Pylon's Responses, Chat Completions and Anthropic adapters accept still images. Requesting the original video without `frames` gives an unsupported-input error on these adapters. Do not pass video bytes as an image. Explain that the model saw selected frames and received no audio. A brief event between samples may be missing.

To check a particular moment, extract a frame into a new file and attach that file. Choose a destination that does not already exist.

```python
import subprocess
subprocess.run(["ffmpeg", "-nostdin", "-n", "-v", "error", "-ss", "3.2",
                "-i", "recordings/repro.mp4", "-frames:v", "1", "detail.png"], check=True)
print(await attach_image("detail.png"))
```

Use local paths. Keep the clip short, especially when comparing several recordings. If the decoder is missing or cannot read the file, report the error and ask for screenshots when sampling is unavailable.
