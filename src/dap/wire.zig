//! The Debug Adapter Protocol's envelope (doc 86 §8.1): requests in,
//! responses and events out. Framing is the LSP's (`jsonrpc.FrameReader`,
//! `writeFrame`); only the message shape differs, so it lives here. Pure
//! functions over bodies, no I/O.
//!
//! Each encoder returns a body allocated from `a`, an arena per message.
//! Optional fields inside a body are omitted when null.

const std = @import("std");
const json = std.json;
const jsonrpc = @import("../lsp/jsonrpc.zig");

pub const Value = jsonrpc.Value;

/// A client request: `{"seq", "type": "request", "command", "arguments"}`.
pub const Request = struct {
    seq: i64,
    command: []const u8,
    arguments: ?Value,
};

pub const ParseError = error{
    /// Not JSON, not an object, or missing `seq`/`command`.
    Malformed,
    /// `type` is not `request`: the client has no business sending it.
    NotARequest,
    OutOfMemory,
};

/// Parse one frame body. Strings and the `arguments` tree live in `arena`.
pub fn parse(arena: std.mem.Allocator, body: []const u8) ParseError!Request {
    const root = json.parseFromSliceLeaky(Value, arena, body, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    if (root != .object) return error.Malformed;
    const kind = jsonrpc.member(root, "type") orelse return error.Malformed;
    if (kind != .string or !std.mem.eql(u8, kind.string, "request")) return error.NotARequest;
    const seq = jsonrpc.member(root, "seq") orelse return error.Malformed;
    const command = jsonrpc.member(root, "command") orelse return error.Malformed;
    if (seq != .integer or command != .string) return error.Malformed;
    return .{ .seq = seq.integer, .command = command.string, .arguments = jsonrpc.member(root, "arguments") };
}

/// Decode a request's `arguments` into `T`, ignoring members `T` does not
/// name. Absent arguments decode as `{}`.
pub fn decodeArgs(comptime T: type, arena: std.mem.Allocator, req: Request) error{ InvalidArguments, OutOfMemory }!T {
    return jsonrpc.decodeParams(T, arena, req.arguments) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidParams => return error.InvalidArguments,
    };
}

fn begin(jw: *json.Stringify, seq: i64, kind: []const u8) json.Stringify.Error!void {
    try jw.beginObject();
    try jw.objectField("seq");
    try jw.write(seq);
    try jw.objectField("type");
    try jw.write(kind);
}

/// A successful response. A `void` body is left out.
pub fn encodeResponse(a: std.mem.Allocator, seq: i64, request_seq: i64, command: []const u8, body: anytype) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    var jw: json.Stringify = .{ .writer = &aw.writer, .options = .{ .emit_null_optional_fields = false } };
    putResponse(&jw, seq, request_seq, command, body) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn putResponse(jw: *json.Stringify, seq: i64, request_seq: i64, command: []const u8, body: anytype) json.Stringify.Error!void {
    try begin(jw, seq, "response");
    try jw.objectField("request_seq");
    try jw.write(request_seq);
    try jw.objectField("success");
    try jw.write(true);
    try jw.objectField("command");
    try jw.write(command);
    if (@TypeOf(body) != void) {
        try jw.objectField("body");
        try jw.write(body);
    }
    try jw.endObject();
}

/// A failed response: `message` is the short reason a client shows.
pub fn encodeFailure(a: std.mem.Allocator, seq: i64, request_seq: i64, command: []const u8, message: []const u8) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    var jw: json.Stringify = .{ .writer = &aw.writer, .options = .{ .emit_null_optional_fields = false } };
    putFailure(&jw, seq, request_seq, command, message) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn putFailure(jw: *json.Stringify, seq: i64, request_seq: i64, command: []const u8, message: []const u8) json.Stringify.Error!void {
    try begin(jw, seq, "response");
    try jw.objectField("request_seq");
    try jw.write(request_seq);
    try jw.objectField("success");
    try jw.write(false);
    try jw.objectField("command");
    try jw.write(command);
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
}

/// An event. A `void` body is left out.
pub fn encodeEvent(a: std.mem.Allocator, seq: i64, event: []const u8, body: anytype) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    var jw: json.Stringify = .{ .writer = &aw.writer, .options = .{ .emit_null_optional_fields = false } };
    putEvent(&jw, seq, event, body) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn putEvent(jw: *json.Stringify, seq: i64, event: []const u8, body: anytype) json.Stringify.Error!void {
    try begin(jw, seq, "event");
    try jw.objectField("event");
    try jw.write(event);
    if (@TypeOf(body) != void) {
        try jw.objectField("body");
        try jw.write(body);
    }
    try jw.endObject();
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "doc 86 P3: a request parses into its command and arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try parse(a, "{\"seq\":3,\"type\":\"request\",\"command\":\"threads\"}");
    try testing.expectEqual(@as(i64, 3), req.seq);
    try testing.expectEqualStrings("threads", req.command);
    try testing.expect(req.arguments == null);

    const Args = struct { path: []const u8 = "", lines: []const u32 = &.{} };
    const req2 = try parse(a, "{\"seq\":4,\"type\":\"request\",\"command\":\"x\",\"arguments\":{\"path\":\"/a\",\"lines\":[1,2],\"extra\":true}}");
    const args = try decodeArgs(Args, a, req2);
    try testing.expectEqualStrings("/a", args.path);
    try testing.expectEqual(@as(usize, 2), args.lines.len);
    // Absent arguments decode as defaults.
    const none = try decodeArgs(Args, a, req);
    try testing.expectEqualStrings("", none.path);
}

test "doc 86 P3: malformed requests are refused by kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Malformed, parse(a, "not json"));
    try testing.expectError(error.Malformed, parse(a, "[1]"));
    try testing.expectError(error.Malformed, parse(a, "{\"type\":\"request\",\"command\":\"x\"}"));
    try testing.expectError(error.Malformed, parse(a, "{\"seq\":1,\"type\":\"request\"}"));
    try testing.expectError(error.NotARequest, parse(a, "{\"seq\":1,\"type\":\"event\",\"command\":\"x\"}"));
    const Args = struct { n: u32 = 0 };
    const bad = try parse(a, "{\"seq\":1,\"type\":\"request\",\"command\":\"x\",\"arguments\":{\"n\":\"s\"}}");
    try testing.expectError(error.InvalidArguments, decodeArgs(Args, a, bad));
}

test "doc 86 P3: responses and events encode in DAP's envelope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Body = struct { a: u32, b: ?u32 = null };
    try testing.expectEqualStrings(
        "{\"seq\":2,\"type\":\"response\",\"request_seq\":1,\"success\":true,\"command\":\"c\",\"body\":{\"a\":7}}",
        try encodeResponse(a, 2, 1, "c", Body{ .a = 7 }),
    );
    try testing.expectEqualStrings(
        "{\"seq\":2,\"type\":\"response\",\"request_seq\":1,\"success\":true,\"command\":\"c\"}",
        try encodeResponse(a, 2, 1, "c", {}),
    );
    try testing.expectEqualStrings(
        "{\"seq\":3,\"type\":\"response\",\"request_seq\":1,\"success\":false,\"command\":\"c\",\"message\":\"no\"}",
        try encodeFailure(a, 3, 1, "c", "no"),
    );
    try testing.expectEqualStrings(
        "{\"seq\":4,\"type\":\"event\",\"event\":\"initialized\"}",
        try encodeEvent(a, 4, "initialized", {}),
    );
    try testing.expectEqualStrings(
        "{\"seq\":5,\"type\":\"event\",\"event\":\"stopped\",\"body\":{\"a\":1}}",
        try encodeEvent(a, 5, "stopped", Body{ .a = 1 }),
    );
}
