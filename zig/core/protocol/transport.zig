/// Streaming preference, independent of a profile's Codex OAuth routing.
pub const Transport = enum(u8) { auto, sse, websocket, @"websocket-cached" };
