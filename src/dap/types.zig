//! The bodies of the DAP messages the adapter sends (doc 86 §8). Field names
//! are the protocol's own (camelCase), because `std.json` writes a struct's
//! fields as named; optional fields are left out when null.

pub const ExceptionFilter = struct {
    filter: []const u8,
    label: []const u8,
    default: bool = false,
};

pub const exception_filters = [_]ExceptionFilter{
    .{ .filter = "uncaught", .label = "Uncaught errors", .default = true },
    .{ .filter = "caught", .label = "Errors caught by pcall, xpcall or a coroutine resume" },
};

pub const Capabilities = struct {
    supportsConfigurationDoneRequest: bool = true,
    supportsConditionalBreakpoints: bool = true,
    supportsHitConditionalBreakpoints: bool = true,
    supportsEvaluateForHovers: bool = true,
    supportsSteppingGranularity: bool = true,
    supportsTerminateRequest: bool = true,
    supportsExceptionInfoRequest: bool = true,
    supportsStepBack: bool = true,
    supportsLoadedSourcesRequest: bool = true,
    /// Only when the host can rebuild the VM (`Host.renew`).
    supportsRestartRequest: bool = false,
    exceptionBreakpointFilters: []const ExceptionFilter = &exception_filters,
};

pub const Source = struct {
    name: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// A chunk with no file of its own (`load`ed text, `=stdin`): the
    /// client fetches its text with `source`.
    sourceReference: ?u32 = null,
};

pub const SourceBody = struct { content: []const u8 };

pub const Breakpoint = struct {
    id: u32,
    verified: bool,
    line: u32,
    message: ?[]const u8 = null,
};

pub const BreakpointsBody = struct { breakpoints: []const Breakpoint };

pub const BreakpointEvent = struct {
    reason: []const u8,
    breakpoint: Breakpoint,
};

pub const Thread = struct { id: u32, name: []const u8 };

pub const LoadedSourcesBody = struct { sources: []const Source };

pub const ThreadsBody = struct { threads: []const Thread };

pub const StackFrame = struct {
    id: u32,
    name: []const u8,
    source: ?Source = null,
    line: u32,
    column: u32,
    presentationHint: ?[]const u8 = null,
};

pub const StackTraceBody = struct {
    stackFrames: []const StackFrame,
    totalFrames: u32,
};

pub const Scope = struct {
    name: []const u8,
    variablesReference: u32,
    expensive: bool,
};

pub const ScopesBody = struct { scopes: []const Scope };

pub const Variable = struct {
    name: []const u8,
    value: []const u8,
    type: ?[]const u8 = null,
    variablesReference: u32 = 0,
    namedVariables: ?u32 = null,
    indexedVariables: ?u32 = null,
};

pub const VariablesBody = struct { variables: []const Variable };

pub const EvaluateBody = struct {
    result: []const u8,
    type: ?[]const u8 = null,
    variablesReference: u32 = 0,
    namedVariables: ?u32 = null,
    indexedVariables: ?u32 = null,
};

pub const ContinueBody = struct { allThreadsContinued: bool = true };

pub const ExceptionDetails = struct {
    message: []const u8,
};

pub const ExceptionInfoBody = struct {
    exceptionId: []const u8,
    description: []const u8,
    breakMode: []const u8,
    details: ?ExceptionDetails = null,
};

pub const StoppedEvent = struct {
    reason: []const u8,
    description: ?[]const u8 = null,
    threadId: u32,
    allThreadsStopped: bool = true,
    text: ?[]const u8 = null,
    hitBreakpointIds: ?[]const u32 = null,
};

pub const OutputEvent = struct {
    category: []const u8,
    output: []const u8,
};

pub const ExitedEvent = struct { exitCode: i32 };
