//! The time-travel debugger's core (doc 86). This file is the module hub: it
//! re-exports the submodules and pulls their tests into the build. The core
//! does no I/O; `mahina dap` and the C API are its transports (P3, P6).

pub const session = @import("debug/session.zig");
pub const breakpoints = @import("debug/breakpoints.zig");
pub const eval = @import("debug/eval.zig");
pub const inspect = @import("debug/inspect.zig");
pub const history = @import("debug/history.zig");
pub const travel = @import("debug/travel.zig");
pub const Session = session.Session;

test {
    _ = session;
    _ = breakpoints;
    _ = eval;
    _ = inspect;
    _ = history;
    _ = travel;
    _ = @import("debug/eval_test.zig");
    _ = @import("debug/step_test.zig");
    _ = @import("debug/error_test.zig");
    _ = @import("debug/inspect_test.zig");
    _ = @import("debug/session_test.zig");
    _ = @import("debug/history_test.zig");
    _ = @import("debug/travel_test.zig");
    _ = @import("debug/breakpoints_test.zig");
}
