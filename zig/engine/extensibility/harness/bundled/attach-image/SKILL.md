---
name: attach-image
description: Inspect screenshots, scans or diagrams in a Pylon Python cell by returning local images to a vision-capable model.
---

Use the preloaded `attach_image` when answering a question requires seeing pixels. For a layout comparison, pass the two screenshots together and keep the order clear.

```python
print(await attach_image("shots/before.png", "shots/after.png"))
```

The call accepts local PNG, JPEG, GIF and WebP files. Relative paths use the kernel's current directory. Absolute and home-relative paths also work. A bad path fails the group. The original files stay untouched. Only include material the user wants to send to the model.

For a screenshot already held in memory use `display.image(browser.screenshot())`. For exact measurements, inspect the original with an image library. An attachment may be resized and represents only what the model receives. Crop or split large comparisons if they exceed the cell budget. Never print base64 into the conversation.
