//! The debug adapter (doc 86 §8): `mahina dap`, the debugger core's stdio
//! transport. This file is the module hub: it re-exports the submodules and
//! pulls their tests into the build.

pub const wire = @import("dap/wire.zig");
pub const types = @import("dap/types.zig");
pub const adapter = @import("dap/adapter.zig");
/// The stdio host; native only.
pub const stdio = @import("dap/stdio.zig");
/// The byte pump of an embedded session (doc 86 §9.4); native only.
pub const pump = @import("dap/pump.zig");
pub const Adapter = adapter.Adapter;

test {
    _ = wire;
    _ = types;
    _ = adapter;
    _ = stdio;
    _ = pump;
    _ = @import("dap/adapter_test.zig");
}
