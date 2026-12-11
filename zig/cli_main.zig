//! Compose offline management services with the native CLI.
const cli = @import("clients/cli/main.zig");
pub fn main(init: @import("std").process.Init) void {
    cli.run(init, @import("engine/extensibility/management/management_service.zig").service, @import("engine/extensibility/hooks/inspection.zig").service);
}
test {
    _ = cli;
    _ = @import("engine/extensibility/management/management_service.zig");
}
