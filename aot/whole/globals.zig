//! Reserved builtin global names for the unified AOT compiler.
//! Checked against the CLI's `_G` by `aot/whole/test.mah`. Importing the VM's
//! native registry here would drag host functions and the JIT into the compiler.
pub const reserved = [_][]const u8{
    "print",   "warn",         "math",         "table",  "next",     "pairs",    "ipairs",
    "type",    "tostring",     "tonumber",     "select", "rawequal", "rawget",   "rawset",
    "rawlen",  "setmetatable", "getmetatable", "os",     "string",   "pcall",    "xpcall",
    "error",   "assert",       "debug",        "load",   "loadfile", "dofile",   "require",
    "package", "io",           "coroutine",    "json",   "arg",      "_VERSION", "_G",
    "proc",    "aio",
};
