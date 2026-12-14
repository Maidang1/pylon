# Images after reopening a native Pylon session

A Prime RPC client can reopen a saved Pylon session by ID or its original session file. The worker restores user images and Python tool images in order, including repeated images. It does not rerun the cell or open the original image file.

## Reading history

Use `pylon-agent rpc --prime --daemon --session SESSION_ID` and issue JSONL requests such as the following.

```jsonl
{"id":"preview","type":"attach","capabilities":["elide_snapshot_images"]}
{"id":"full","type":"get_messages","page":{"from":"end","limit":20}}
{"id":"tools","type":"get_session_messages","roles":["toolResult"]}
```

A full image block contains `type: "image"`, `mimeType` and base64 `data`. Only these fields are copied from an input image. User text and Python output remain separate text blocks. The RPC adapter removes one native `[Images: N] ` display prefix when the event records that the caption was wrapped and the count matches. A literal prefix typed by the user survives.

As in Prime's `crates/pa-daemon/src/snapshot_stream.rs`, `elide_snapshot_images` affects tool results only. It sets `data` to an empty string and reports the base64 character count in `elidedBytes`. User images remain intact. For PNG, GIF, JPEG and WebP images, the controller also returns `widthPx` and `heightPx` when it can read the dimensions from the first 1 KiB of the image. The parser rounds the prefix up to complete base64 groups. A truncated header, a large JPEG metadata segment or an unsupported format leaves both fields absent. For WebP it uses the actual VP8 frame size and all 14 bits of each VP8L dimension. These values can differ from Prime 35ca7fa, which adds one to VP8 frame sizes and reads only three bytes of the VP8L size field. This capability controls the outgoing snapshot or `get_messages` response. A later request without it still returns the full image. For older pages, pass the returned `firstEntryId` as `page.before` and retain the same `historyLeafId`.

## Storage and native clients

- Saved sessions write the ordered image data URLs to an owner-only file under `session-artifacts/<session-id>/attachments/<event-seq>.json`. The original numeric journal ID identifies the exact event on the active branch. No source path or artifact path is stored in the image block. Ordinary prompt text, Python code and output remain verbatim and can themselves mention files.
- Native `user.message` and `ptc.exec_end` events carry an image count. Model input items still contain their normal inline media. The session trace omits model bodies and does not load attachments.
- A native client opts in with `workspace.select` and `tool_images: true` before attaching. The default connection skips attachment reads. The Prime RPC adapter opts in automatically. Live Python output still uses the direct `ptc.images` notification. On replay the opted-in socket receives `payload.images` on the original event. User prompts use `user.message` for both paths.
- The daemon resolves attachments one event at a time after reading each 256 KiB journal batch. This keeps the native sequence, branch selection and tool identity intact. Prime's window and page limits apply after native replay. The RPC controller holds the full restored history while attached.

## Missing history

A count without a readable, valid attachment produces a text block such as `[1 saved image unavailable]`. The original caption or tool output remains available. Older user events without a count remain text-only. The adapter does not guess which provider item corresponds to a display event. Direct Python cells may have no corresponding model item at all.

Keep the original session's artifact directory with its journal. A native fork copies attachments for its selected path into its own private storage using the destination event IDs. It preserves committed custom messages and does not require access to the source after creation. Importing an external journal or portable archive cannot resolve another session's private files. Temporary sessions do not save them. Native video clips are outside this replay path. Sampled stills use the normal image path.

The offline scenarios in [rpc_image_replay.test.ts](../tests/rpc_image_replay.test.ts) exercise a real Python cell against a local mock, a daemon restart, default and opted-in sockets, paged reads, snapshot elision, missing attachments and a fork reopened without its source images.
