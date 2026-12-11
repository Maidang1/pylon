//! Operation identity travels with the work. Journal entry ids independently
//! describe conversation branches and can change when a session is forked.
const std = @import("std");
const Session = @import("session.zig").Session;

const wire = @import("../../core/protocol/spans.zig");
pub const Id = wire.Id;
pub const Kind = wire.Kind;
pub const Status = wire.Status;
pub const Start = wire.Start;
pub const End = wire.End;

pub const Span = struct {
    session: *Session,
    id: Id,
    started: std.Io.Timestamp,

    pub fn begin(session: *Session, kind: Kind, parent: ?Id, name: []const u8, call_id: ?[]const u8) Span {
        const started = std.Io.Clock.awake.now(session.rt.io);
        const id = session.event_log.beginSpan(session, .{
            .parent_span_id = parent,
            .kind = kind,
            .name = name,
            .ts_ms = session.rt.nowMs(),
            .call_id = call_id,
        });
        return .{ .session = session, .id = id, .started = started };
    }

    pub fn finish(self: Span, status: Status) void {
        self.session.emitEvent(.{ .@"trace.span_end" = .{
            .span_id = self.id,
            .status = status,
            .ts_ms = self.session.rt.nowMs(),
            .duration_ms = @max(0, self.started.durationTo(std.Io.Clock.awake.now(self.session.rt.io)).toMilliseconds()),
        } }, true);
    }
};

pub fn errorStatus(err: anyerror) Status {
    return if (err == error.Cancelled or err == error.Interrupted) .interrupted else .failed;
}
