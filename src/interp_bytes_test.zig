//! Phase 1 tests for compact `bytes` heap objects, `bytes.*` stdlib,
//! `pack`/`pack_into`/`unpack`/`packsize`, GC byte-debt pacing, keyframes,
//! and interrupt polling (docs/design/94-bytes.md).

const std = @import("std");
const interp = @import("interp.zig");
const gc = @import("gc.zig");
const value = @import("value.zig");
const bytes_obj = @import("bytes_obj.zig");
const keyframeser = @import("keyframeser.zig");
const compiler = @import("compiler.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");
const util = @import("interp_testutil.zig");

const testing = std.testing;
const Vm = interp.Vm;
const Value = value.Value;
const expectProgram = util.expectProgram;

test "doc 94 §3: compiled bytes indexing sees aliased writes, exact float keys and values" {
    try util.expectProgramTuned(
        \\local b = bytes.new(100)
        \\local alias, sum = b, 0
        \\for i = 1, 100 do
        \\    b[i / 1] = (i + 100) / 1
        \\    sum = sum + alias[i] + #b
        \\end
        \\print(sum, b[1], b[100])
    , "25050\t101\t200\n", .{ .inspect = &struct {
        fn inspect(vm: *Vm, mode: util.TraceMode) !void {
            if (mode != .record_execute_native or vm.heap.gc_stress or !@import("nativegen.zig").is_x64_linux) return;
            for (vm.trace.registry.cache.items) |ct| {
                if (ct.native != .compiled) continue;
                var guard = false;
                var len = false;
                var load = false;
                var store = false;
                for (ct.code.instrs) |ins| switch (ins.op) {
                    .guard_bytes => guard = true,
                    .blen => len = true,
                    .bload => load = true,
                    .bstore => store = true,
                    else => {},
                };
                if (guard and len and load and store) return;
            }
            return error.MissingNativeBytesLoop;
        }
    }.inspect });
}

test "doc 94 §3: late byte guard failures preserve previous effects exactly once" {
    try expectProgram(
        \\local b = bytes.new(2)
        \\local alias = { b }
        \\local ok = pcall(function()
        \\    for i = 1, 80 do
        \\        b[1] = b[1] + 1
        \\        alias[1][2] = i + 200
        \\    end
        \\end)
        \\print(ok, b[1], b[2])
        \\local c = bytes.new(64, 255)
        \\local last = 0
        \\for i = 1, 65 do last = c[i] end
        \\print(last, c[0], c[-1])
        \\ok = pcall(function()
        \\    for i = 1, 65 do c[i] = 0 end
        \\end)
        \\print(ok, c[64], #c)
    , "false\t56\t255\nnil\tnil\tnil\nfalse\t0\t64\n");
}

test "doc 94 §3: subtype and decode policy changes after recording" {
    try expectProgram(
        \\local b, t = bytes.new(1, 3), { 7 }
        \\local buffers, modes = {}, {}
        \\for i = 1, 80 do buffers[i] = b; modes[i] = "replace" end
        \\buffers[80], modes[80] = t, "strict"
        \\local total = 0
        \\for i = 1, 80 do total = total + buffers[i][1] end
        \\local bad = bytes.new(1, 255)
        \\local n = 0
        \\local ok = pcall(function()
        \\    for i = 1, 80 do n = n + #string.decode(bad, modes[i]) end
        \\end)
        \\print(total, ok, n)
    , "244\tfalse\t79\n");
}

test "bytes: constructors, indexing, mutation, length, ipairs, metatable, and refusals" {
    try expectProgram(
        \\local b = bytes.new(4, 0x41)
        \\assert(type(b) == "bytes")
        \\assert(#b == 4)
        \\assert(b[1] == 65 and b[4] == 65 and b[0] == nil and b[5] == nil and b[-1] == nil)
        \\assert(b[2.0] == 65)
        \\assert(b:hex() == "41414141")
        \\assert(bytes.hex(b) == "41414141")
        \\assert(getmetatable(b) == "bytes")
        \\assert(tostring(b):sub(1, 9) == "bytes: 0x")
        \\assert(require("bytes") == bytes)
        \\
        \\-- Mutable fixed-length in place
        \\b[2] = 0x42
        \\b[3.0] = 67.0
        \\assert(b:hex() == "41424341")
        \\
        \\-- Out-of-range / bad key / bad byte value raise
        \\local function must_fail(f)
        \\  local ok = pcall(f)
        \\  assert(not ok)
        \\end
        \\must_fail(function() b[0] = 1 end)
        \\must_fail(function() b[5] = 1 end)
        \\must_fail(function() b[-1] = 1 end)
        \\must_fail(function() b["x"] = 1 end)
        \\must_fail(function() b[1.5] = 1 end)
        \\must_fail(function() b[1] = -1 end)
        \\must_fail(function() b[1] = 256 end)
        \\must_fail(function() b[1] = nil end)
        \\must_fail(function() b[1] = "a" end)
        \\must_fail(function() b[1] = 1.5 end)
        \\
        \\-- table.* / setmetatable / pairs / next / rawlen refuse bytes
        \\must_fail(function() setmetatable(b, {}) end)
        \\must_fail(function() table.freeze(b) end)
        \\must_fail(function() table.clone(b) end)
        \\must_fail(function() table.insert(b, 1) end)
        \\must_fail(function() table.concat(b) end)
        \\must_fail(function() pairs(b) end)
        \\must_fail(function() next(b) end)
        \\must_fail(function() rawlen(b) end)
        \\
        \\-- ipairs iterates 1..#b
        \\local sum = 0
        \\local cnt = 0
        \\for i, v in ipairs(b) do
        \\  assert(v == b[i])
        \\  sum = sum + v
        \\  cnt = cnt + 1
        \\end
        \\assert(cnt == 4 and sum == 65 + 66 + 67 + 65)
        \\
        \\-- Empty buffer
        \\local e = bytes.new(0)
        \\assert(#e == 0 and e[1] == nil and e:hex() == "" and e:decode() == "")
        \\for _ in ipairs(e) do error("unreachable") end
        \\
        \\print("ok")
    , "ok\n");
}

test "bytes: content equality vs rawequal and table-key refusal (Q4=B)" {
    try expectProgram(
        \\local a = bytes.from_hex("deadbeef")
        \\local b = bytes.from_hex("DEADBEEF")
        \\local c = bytes.from_hex("deadbeee")
        \\local d = bytes.from_hex("dead")
        \\assert(a == b)
        \\assert(not rawequal(a, b))
        \\assert(rawequal(a, a))
        \\assert(a ~= c and a ~= d)
        \\assert(a ~= "deadbeef" and a ~= {0xde, 0xad, 0xbe, 0xef} and a ~= nil)
        \\
        \\-- Mutation immediately affects ==
        \\b[4] = 0xee
        \\assert(a ~= b and b == c)
        \\
        \\-- Refused as table key on write (Q4=B); read returns nil
        \\local t = { x = 1 }
        \\assert(t[a] == nil)
        \\assert(rawget(t, a) == nil)
        \\local ok1, e1 = pcall(function() t[a] = 1 end)
        \\assert(not ok1 and tostring(e1):find("table index is bytes", 1, true))
        \\local ok2, e2 = pcall(function() t[a] = nil end)
        \\assert(not ok2 and tostring(e2):find("table index is bytes", 1, true))
        \\local ok3, e3 = pcall(rawset, t, a, 1)
        \\assert(not ok3 and tostring(e3):find("table index is bytes", 1, true))
        \\print("eq-ok")
    , "eq-ok\n");
}

test "bytes: from_table, to_table, concat, slice, clone, fill, copy (with overlap), decode" {
    try expectProgram(
        \\local b = bytes.from_table({ 104, 101, 108, 108, 111 })
        \\assert(b:decode() == "hello")
        \\assert(b:decode("strict") == "hello")
        \\assert(b:decode("replace") == "hello")
        \\local t = b:to_table()
        \\assert(type(t) == "table" and #t == 5 and t[1] == 104 and t[5] == 111)
        \\
        \\-- slice (positive, negative, empty)
        \\assert(b:slice(2, 4):decode() == "ell")
        \\assert(b:slice(-2):decode() == "lo")
        \\assert(#b:slice(4, 2) == 0)
        \\
        \\-- clone independence
        \\local c = b:clone()
        \\assert(c == b)
        \\c[1] = 72
        \\assert(c:decode() == "Hello" and b:decode() == "hello")
        \\
        \\-- concat takes bytes only (strings must be encoded explicitly)
        \\local sep = bytes.from_table({ 44, 32 })
        \\local bang = bytes.from_table({ 33 })
        \\local j = bytes.concat(c, sep, b, bang)
        \\assert(j:decode() == "Hello, hello!")
        \\assert(not pcall(bytes.concat, c, ", "))
        \\
        \\-- fill returns self
        \\local f = bytes.new(6)
        \\assert(rawequal(f:fill(0x2a, 2, 5), f))
        \\assert(f:hex() == "002a2a2a2a00")
        \\
        \\-- copy handles forward and backward overlap inside the same buffer
        \\local ov = bytes.from_hex("010203040506")
        \\assert(rawequal(ov:copy(3, ov, 1, 4), ov))
        \\assert(ov:hex() == "010201020304")
        \\ov:copy(1, ov, 3, 6)
        \\assert(ov:hex() == "010203040304")
        \\
        \\-- lossy decode (WHATWG maximal subpart)
        \\local bad = bytes.from_hex("618062e18078eda080")
        \\local ok = pcall(bytes.decode, bad)
        \\assert(not ok)
        \\local rep = bad:decode("replace")
        \\assert(rep == "a\u{FFFD}b\u{FFFD}x\u{FFFD}\u{FFFD}\u{FFFD}")
        \\print("ops-ok")
    , "ops-ok\n");
}

test "bytes: pack, pack_into, unpack, packsize, alignment, endianness, overflow, atomicity" {
    try expectProgram(
        \\-- Little-endian and big-endian fixed integers + floats + strings
        \\local p = bytes.pack("<bBhHlLjJfd", -5, 250, -1000, 60000, -100000000000, 100000000000, -1, math.maxinteger, 1.5, -2.25)
        \\assert(#p == bytes.packsize("<bBhHlLjJfd"))
        \\local a, b, c, d, e, f, g, h, x, y, pos = p:unpack("<bBhHlLjJfd")
        \\assert(a == -5 and b == 250 and c == -1000 and d == 60000)
        \\assert(e == -100000000000 and f == 100000000000 and g == -1 and h == math.maxinteger)
        \\assert(x == 1.5 and y == -2.25 and pos == #p + 1)
        \\
        \\-- Big-endian check + multi-byte i3/I3 + padding + alignment
        \\local be = bytes.pack(">!4 B I4 x XH H", 0x12, 0x3456789a, 0xbcde)
        \\assert(be:hex() == "120000003456789a0000bcde")
        \\local b1, u4, u2, np = bytes.unpack(be, ">!4 B I4 x XH H")
        \\assert(b1 == 0x12 and u4 == 0x3456789a and u2 == 0xbcde and np == 13)
        \\
        \\-- c[n], s[n], z return bytes on unpack and accept string or bytes on pack
        \\local payload = bytes.pack("<c4 s2 z", "hi", bytes.from_hex("aabbcc"), "end")
        \\local c4, s2, zs, nxt = payload:unpack("<c4 s2 z")
        \\assert(type(c4) == "bytes" and c4:hex() == "68690000")
        \\assert(type(s2) == "bytes" and s2:hex() == "aabbcc")
        \\assert(type(zs) == "bytes" and zs:decode() == "end")
        \\assert(nxt == #payload + 1)
        \\
        \\-- Unpack with pos (positive and negative)
        \\local u1, p1 = be:unpack(">I4", 5)
        \\assert(u1 == 0x3456789a and p1 == 9)
        \\local u_last, p_last = be:unpack(">H", -2)
        \\assert(u_last == 0xbcde and p_last == 13)
        \\
        \\-- pack_into normal write and atomicity on error
        \\local buf = bytes.from_hex("ffffffffffffffff")
        \\local next_pos = buf:pack_into(3, "<H B", 0x1234, 0x56)
        \\assert(next_pos == 6 and buf:hex() == "ffff341256ffffff")
        \\local snap = buf:hex()
        \\-- Overflow on second arg must not touch first arg's bytes
        \\assert(not pcall(buf.pack_into, buf, 1, "<B B", 0x00, 999))
        \\assert(buf:hex() == snap)
        \\-- Buffer too short must not write anything
        \\assert(not pcall(buf.pack_into, buf, 7, "<I4", 1))
        \\assert(buf:hex() == snap)
        \\
        \\-- Host-dependent specifiers and invalid formats rejected
        \\for _, bad in ipairs({ "=", "T", "!", "!3", "!32", "i0", "i9", "I0", "I9", "c", "s0", "s9", "Q" }) do
        \\  assert(not pcall(bytes.pack, bad), "expected reject for " .. bad)
        \\end
        \\assert(not pcall(bytes.packsize, "s2"))
        \\assert(not pcall(bytes.packsize, "z"))
        \\assert(not pcall(bytes.pack, "z", "a\0b"))
        \\assert(not pcall(bytes.pack, "c2", "abc"))
        \\print("pack-ok")
    , "pack-ok\n");
}

test "bytes: GC byte-debt pacing charges on create and refunds on sweep" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    vm.collect();
    const debt_before = vm.heap.string_debt;
    const cols_before = vm.heap.collections;

    // Allocate 1 MiB bytes object -> immediately charges 1048576 / 256 = 4096 units.
    const big_len: usize = 1024 * 1024;
    const b = try vm.heap.newBytesFilled(big_len, 0);
    const expected_units = gc.stringUnits(big_len);
    try testing.expectEqual(debt_before + expected_units, vm.heap.string_debt);
    try testing.expect(vm.heap.shouldCollect()); // 4096 debt exceeds initial 1024 target

    // Unrooted: sweep frees `b` and refunds exact debt.
    _ = b;
    vm.collect();
    try testing.expectEqual(debt_before, vm.heap.string_debt);
    try testing.expectEqual(cols_before + 1, vm.heap.collections);
}

test "bytes: keyframe capture, restore, and mid-execution resume round-trip" {
    const gpa = testing.allocator;
    const source =
        \\local b = bytes.from_hex("01020304")
        \\local s = 0
        \\for i = 1, 20 do
        \\  b[1] = (b[1] + 1) % 256
        \\  s = s + b[1]
        \\end
        \\print(b:hex(), s, b == bytes.from_hex("15020304"))
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    // Run to completion for reference output.
    var ref_vm = try Vm.init(gpa);
    defer ref_vm.deinit();
    var ref_buf: [256]u8 = undefined;
    var ref_w = @import("io.zig").Writer.fixed(&ref_buf);
    ref_vm.out = &ref_w;
    var ref_chunk = try compiler.compile(gpa, ref_vm.heap, source, tree.root, &diags);
    defer ref_chunk.deinit();
    _ = try ref_vm.run(ref_chunk.proto);

    // Run until mid-loop safepoint, capture keyframe, restore, resume to completion.
    var mid_vm = try Vm.init(gpa);
    defer mid_vm.deinit();
    var mid_buf: [256]u8 = undefined;
    var mid_w = @import("io.zig").Writer.fixed(&mid_buf);
    mid_vm.out = &mid_w;
    var mid_chunk = try compiler.compile(gpa, mid_vm.heap, source, tree.root, &diags);
    defer mid_chunk.deinit();
    mid_vm.setSuspendCtl(.{ .after_safepoints = 30 });
    const outcome = try mid_vm.start(mid_chunk.proto);
    try testing.expect(outcome == .suspended);

    const snap = try keyframeser.encodeSnapshot(gpa, &mid_vm);
    defer gpa.free(snap);

    const resumed = try keyframeser.restore(gpa, snap, keyframeser.Program.of(source), keyframeser.NativeRegistry.base());
    defer {
        resumed.deinit();
        gpa.destroy(resumed);
    }
    var res_buf: [256]u8 = undefined;
    var res_w = @import("io.zig").Writer.fixed(&res_buf);
    resumed.out = &res_w;
    const fin = try resumed.exec();
    try testing.expect(fin == .finished);
    try testing.expectEqualStrings(ref_w.buffered(), res_w.buffered());
    try testing.expectEqualStrings("15020304\t230\ttrue\n", res_w.buffered());
}

test "bytes: interrupt polling fires on multi-MiB equality, hex, and from_hex" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const len = bytes_obj.interrupt_chunk_bytes + 16;
    const a = try vm.heap.newBytesFilled(len, 0x55);
    const b = try vm.heap.newBytesFilled(len, 0x55);
    try testing.expect(try bytes_obj.eqlInterruptible(vm.heap, a.bytes(), b.bytes()));

    vm.heap.requestInterrupt();
    try testing.expectError(error.Interrupted, bytes_obj.eqlInterruptible(vm.heap, a.bytes(), b.bytes()));
    vm.heap.clearInterrupt();

    // Actually invoke bytes.hex and bytes.from_hex with interrupt armed.
    const bytes_tbl = @import("table.zig").Table.fromHeader(vm.globals.get(try vm.heap.internValue("bytes")).asHeap());
    const hex_fn = bytes_tbl.get(try vm.heap.internValue("hex"));
    const from_hex_fn = bytes_tbl.get(try vm.heap.internValue("from_hex"));
    var res: [1]Value = .{Value.nil()};

    vm.heap.requestInterrupt();
    try testing.expectError(error.Interrupted, vm.callValue(hex_fn, &.{Value.heap(&a.header)}, &res));
    vm.heap.clearInterrupt();

    const hex_buf = try gpa.alloc(u8, bytes_obj.interrupt_chunk_bytes + 64);
    defer gpa.free(hex_buf);
    @memset(hex_buf, 'a');
    const big_hex = try vm.heap.internValue(hex_buf);
    vm.heap.requestInterrupt();
    try testing.expectError(error.Interrupted, vm.callValue(from_hex_fn, &.{big_hex}, &res));
    vm.heap.clearInterrupt();
}

test "bytes: sha256 one-shot, streaming, non-destructive finalization, clone, and NIST vectors" {
    try expectProgram(
        \\-- Empty string (NIST / FIPS 180-4)
        \\local empty = bytes.sha256("")
        \\assert(type(empty) == "bytes" and #empty == 32)
        \\assert(empty:hex() == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        \\assert(bytes.sha256(bytes.new(0)) == empty)
        \\assert(bytes.new(0):sha256() == empty)
        \\
        \\-- "abc" (NIST)
        \\assert(bytes.sha256("abc"):hex() == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        \\
        \\-- 448-bit NIST vector
        \\local v448 = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
        \\assert(bytes.sha256(v448):hex() == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        \\
        \\-- 896-bit NIST vector
        \\local v896 = "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"
        \\assert(bytes.sha256(v896):hex() == "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1")
        \\
        \\-- 1,000,000 'a's (NIST) via streaming chunks
        \\local h1m = bytes.sha256_new()
        \\assert(type(h1m) == "userdata")
        \\assert(getmetatable(h1m) == "SHA256")
        \\local chunk = string.rep("a", 1000)
        \\for i = 1, 1000 do
        \\  assert(rawequal(h1m:update(chunk), h1m))
        \\end
        \\assert(h1m:hex() == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
        \\assert(h1m:digest() == bytes.from_hex("cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"))
        \\
        \\-- Chunk boundary invariance across 1-byte, 7-byte, 63-byte, 64-byte, 65-byte splits
        \\local msg = bytes.new(200)
        \\for i = 1, 200 do msg[i] = (i * 37) % 256 end
        \\local want = bytes.sha256(msg)
        \\for _, step in ipairs({ 1, 7, 63, 64, 65, 199 }) do
        \\  local h = bytes.sha256_new()
        \\  local pos = 1
        \\  while pos <= #msg do
        \\    local j = pos + step - 1
        \\    if j > #msg then j = #msg end
        \\    h:update(msg:slice(pos, j))
        \\    pos = j + 1
        \\  end
        \\  assert(h:digest() == want)
        \\end
        \\
        \\-- Non-destructive finalization + clone independence
        \\local h = bytes.sha256_new()
        \\h:update("ab")
        \\local d1 = h:hex()
        \\local d1b = h:digest():hex()
        \\assert(d1 == d1b)
        \\assert(d1 == bytes.sha256("ab"):hex())
        \\local c = h:clone()
        \\h:update("c")
        \\c:update("d")
        \\assert(h:hex() == bytes.sha256("abc"):hex())
        \\assert(c:hex() == bytes.sha256("abd"):hex())
        \\
        \\-- Bad arguments rejected
        \\assert(not pcall(bytes.sha256, 42))
        \\assert(not pcall(bytes.sha256, { 1, 2, 3 }))
        \\assert(not pcall(h.update, h, { 1, 2 }))
        \\assert(not pcall(h.update, {}, "x"))
        \\print("sha256-ok")
    , "sha256-ok\n");
}

test "bytes: sha256 keyframe capture, restore, and mid-stream resume round-trip" {
    const gpa = testing.allocator;
    const source =
        \\local h = bytes.sha256_new()
        \\for i = 1, 30 do
        \\  -- Mix odd-sized strings and bytes so buf_len is non-zero at suspend.
        \\  h:update(string.format("part-%02d:", i))
        \\  local b = bytes.new(3, i)
        \\  h:update(b)
        \\end
        \\print(h:hex(), #h:digest())
    ;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    // Reference full run.
    var ref_vm = try Vm.init(gpa);
    defer ref_vm.deinit();
    var ref_buf: [256]u8 = undefined;
    var ref_w = @import("io.zig").Writer.fixed(&ref_buf);
    ref_vm.out = &ref_w;
    var ref_chunk = try compiler.compile(gpa, ref_vm.heap, source, tree.root, &diags);
    defer ref_chunk.deinit();
    _ = try ref_vm.run(ref_chunk.proto);

    // Mid-stream suspend -> capture -> restore -> resume.
    var mid_vm = try Vm.init(gpa);
    defer mid_vm.deinit();
    var mid_buf: [256]u8 = undefined;
    var mid_w = @import("io.zig").Writer.fixed(&mid_buf);
    mid_vm.out = &mid_w;
    var mid_chunk = try compiler.compile(gpa, mid_vm.heap, source, tree.root, &diags);
    defer mid_chunk.deinit();
    mid_vm.setSuspendCtl(.{ .after_safepoints = 60 });
    const outcome = try mid_vm.start(mid_chunk.proto);
    try testing.expect(outcome == .suspended);

    const snap = try keyframeser.encodeSnapshot(gpa, &mid_vm);
    defer gpa.free(snap);

    const resumed = try keyframeser.restore(gpa, snap, keyframeser.Program.of(source), keyframeser.NativeRegistry.base());
    defer {
        resumed.deinit();
        gpa.destroy(resumed);
    }
    var res_buf: [256]u8 = undefined;
    var res_w = @import("io.zig").Writer.fixed(&res_buf);
    resumed.out = &res_w;
    const fin = try resumed.exec();
    try testing.expect(fin == .finished);
    try testing.expectEqualStrings(ref_w.buffered(), res_w.buffered());
}

test "bytes: sha256 interrupt polling stops multi-MiB hash without corrupting hasher" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const big = try vm.heap.newBytesFilled(bytes_obj.interrupt_chunk_bytes + 64, 0x41);
    const h = try vm.heap.newSha256();
    // Pre-seed hasher with "abc".
    h.state.update("abc");
    var before: [32]u8 = undefined;
    var tmp_before = h.state;
    tmp_before.final(&before);

    // Call h:update(big) while interrupt is armed -> must return error.Interrupted
    // and leave h's state untouched ("abc").
    const update_fn = vm.sha256_methods.?.get(try vm.heap.internValue("update"));
    vm.heap.requestInterrupt();
    var res: [1]value.Value = .{value.Value.nil()};
    try testing.expectError(error.Interrupted, vm.callValue(update_fn, &.{ value.Value.heap(&h.header), value.Value.heap(&big.header) }, &res));
    vm.heap.clearInterrupt();

    var after: [32]u8 = undefined;
    var tmp_after = h.state;
    tmp_after.final(&after);
    try testing.expectEqualSlices(u8, &before, &after);
}

test "json.encode: indent, sort_keys, sparse DAG depth safety, and validation" {
    const src =
        \\-- Compact default and explicit false/nil unchanged.
        \\assert(json.encode({ b = 1, a = 2 }) == '{"b":1,"a":2}')
        \\assert(json.encode({ b = 1, a = 2 }, nil) == '{"b":1,"a":2}')
        \\assert(json.encode({ b = 1, a = 2 }, {}) == '{"b":1,"a":2}')
        \\assert(json.encode({ b = 1, a = 2 }, { indent = false }) == '{"b":1,"a":2}')
        \\assert(json.encode({ b = 1, a = 2 }, { sort_keys = true }) == '{"a":2,"b":1}')
        \\
        \\-- Empty containers stay single-line even when indent is active.
        \\assert(json.encode({}, { indent = 2 }) == "{}")
        \\assert(json.encode(json.empty_array, { indent = 2 }) == "[]")
        \\local empty_arr = setmetatable({}, json.empty_array)
        \\assert(json.encode(empty_arr, { indent = 2 }) == "[]")
        \\
        \\-- Integer indent = 2, no trailing newline (Q5=A).
        \\local nested = { z = { 1, {}, json.empty_array, { b = true, a = json.null } }, a = "hi" }
        \\local expected_2 = table.concat({
        \\    "{",
        \\    '  "a": "hi",',
        \\    '  "z": [',
        \\    "    1,",
        \\    "    {},",
        \\    "    [],",
        \\    "    {",
        \\    '      "a": null,',
        \\    '      "b": true',
        \\    "    }",
        \\    "  ]",
        \\    "}",
        \\}, "\n")
        \\assert(json.encode(nested, { indent = 2, sort_keys = true }) == expected_2)
        \\
        \\-- indent = 0 emits newlines with 0 leading spaces.
        \\assert(json.encode({ 1, 2 }, { indent = 0 }) == "[\n1,\n2\n]")
        \\
        \\-- String indent (tab) used verbatim.
        \\assert(json.encode({ a = { 1 } }, { indent = "\t" }) == "{\n\t\"a\": [\n\t\t1\n\t]\n}")
        \\
        \\-- Sparse mostly-deleted table revisited at two different depths must NOT
        \\-- reuse depth-1 indentation at depth-2.
        \\local sparse = {}
        \\for i = 1, 128 do sparse["k" .. i] = i end
        \\for i = 1, 128 do sparse["k" .. i] = nil end
        \\sparse.x = 1
        \\local dag = { top = sparse, deep = { inner = sparse } }
        \\local want_dag = table.concat({
        \\    "{",
        \\    '  "deep": {',
        \\    '    "inner": {',
        \\    '      "x": 1',
        \\    "    }",
        \\    "  },",
        \\    '  "top": {',
        \\    '    "x": 1',
        \\    "  }",
        \\    "}",
        \\}, "\n")
        \\assert(json.encode(dag, { indent = 2, sort_keys = true }) == want_dag)
        \\
        \\-- bytes and sha256 rejected with unsupported value type.
        \\local ok, err = pcall(json.encode, bytes.new(2))
        \\assert(not ok and tostring(err):find("unsupported value type", 1, true))
        \\local ok2, err2 = pcall(json.encode, bytes.sha256_new())
        \\assert(not ok2 and tostring(err2):find("unsupported value type", 1, true))
        \\
        \\-- Validation of opts argument and option values.
        \\local bad_cases = {
        \\    function() json.encode({}, 2) end,
        \\    function() json.encode({}, { bogus = true }) end,
        \\    function() json.encode({}, { [1] = 2 }) end,
        \\    function() json.encode({}, { indent = true }) end,
        \\    function() json.encode({}, { indent = -1 }) end,
        \\    function() json.encode({}, { indent = 65 }) end,
        \\    function() json.encode({}, { indent = 1.5 }) end,
        \\    function() json.encode({}, { indent = string.rep(" ", 65) }) end,
        \\    function() json.encode({}, { sort_keys = 1 }) end,
        \\    function() json.encode({}, { sort_keys = "yes" }) end,
        \\}
        \\for _, fn in ipairs(bad_cases) do
        \\    local ok_bad = pcall(fn)
        \\    assert(not ok_bad)
        \\end
        \\print("json_opts_ok")
    ;
    try expectProgram(src, "json_opts_ok\n");
}

test "bytes: pack/unpack review fixes (H2, M1, M2, M3, M5, L1, L3)" {
    try expectProgram(
        \\-- H2: repeated 'X' must not recurse / stack-overflow
        \\local many_x = string.rep("X", 100000)
        \\for _, fn_call in ipairs({
        \\    function() return bytes.packsize(many_x) end,
        \\    function() return bytes.pack(many_x) end,
        \\    function() return bytes.new(8):pack_into(1, many_x) end,
        \\    function() return bytes.new(8):unpack(many_x) end,
        \\    function() return bytes.packsize("XX") end,
        \\    function() return bytes.packsize("X ") end,
        \\    function() return bytes.packsize("X<") end,
        \\    function() return bytes.packsize("Xc4") end,
        \\    function() return bytes.packsize("Xz") end,
        \\    function() return bytes.packsize("Xx") end,
        \\    function() return bytes.packsize("X") end,
        \\}) do
        \\    local ok, err = pcall(fn_call)
        \\    assert(not ok and tostring(err):find("invalid next option for option 'X'", 1, true))
        \\end
        \\
        \\-- M1: unpack and pack_into align relative to buffer start (Lua 5.4)
        \\local buf = bytes.new(12, 0xff)
        \\local nextp = buf:pack_into(2, "<!4 I4", 0x11223344)
        \\assert(nextp == 9)
        \\-- byte 1 untouched (ff), bytes 2..4 zero pad to offset 4, bytes 5..8 payload, byte 9 untouched (ff)
        \\assert(buf:slice(1, 9):hex() == "ff00000044332211ff")
        \\local v, upos = buf:unpack("<!4 I4", 2)
        \\assert(v == 0x11223344 and upos == 9)
        \\-- Starting at already-aligned positions (1 and 5) adds zero pad.
        \\assert(buf:unpack("<!4 I4", 5) == 0x11223344)
        \\local v5, p5 = buf:unpack("<!4 I4", 5)
        \\assert(v5 == 0x11223344 and p5 == 9)
        \\-- X alignment at non-1 pos also aligns to buffer start.
        \\local xbuf = bytes.new(8, 0xff)
        \\assert(xbuf:pack_into(2, "<!4 XI4 B", 0xaa) == 6)
        \\assert(xbuf:slice(1, 6):hex() == "ff000000aaff")
        \\local xv, xp = xbuf:unpack("<!4 XI4 B", 2)
        \\assert(xv == 0xaa and xp == 6)
        \\
        \\-- M2: non-power-of-2 effective alignment raises as in Lua 5.4
        \\for _, bad_fmt in ipairs({ "<!4 i3", "<!4 I3", "<!8 i5", "<!8 I6", "<!8 I7", "<!8 s3", "<!8 Xi3" }) do
        \\    local ok1, e1 = pcall(bytes.packsize, bad_fmt)
        \\    assert(not ok1 and tostring(e1):find("alignment not power of 2", 1, true), bad_fmt)
        \\    local ok2, e2 = pcall(bytes.pack, bad_fmt, 1)
        \\    assert(not ok2 and tostring(e2):find("alignment not power of 2", 1, true), bad_fmt)
        \\    local ok3, e3 = pcall(bytes.pack_into, bytes.new(16), 1, bad_fmt, 1)
        \\    assert(not ok3 and tostring(e3):find("alignment not power of 2", 1, true), bad_fmt)
        \\    local ok4, e4 = pcall(bytes.unpack, bytes.new(16), bad_fmt)
        \\    assert(not ok4 and tostring(e4):find("alignment not power of 2", 1, true), bad_fmt)
        \\end
        \\-- Valid alignments (capped to 1 or 2, power-of-2 widths, or cN whose align is 1) succeed.
        \\assert(bytes.packsize("<i3") == 3)
        \\assert(bytes.packsize("<!1 i3") == 3)
        \\assert(bytes.packsize("<!2 i3") == 3)
        \\assert(bytes.packsize("<!4 c3") == 3)
        \\assert(bytes.packsize("<!4 i4") == 4)
        \\assert(bytes.packsize("<!8 i8") == 8)
        \\
        \\-- M3: packsize rejects totals > math.maxinteger instead of overflowing i64
        \\local ok_ov1, e_ov1 = pcall(bytes.packsize, "c9223372036854775807c5")
        \\assert(not ok_ov1 and tostring(e_ov1):find("format result too large", 1, true))
        \\local ok_ov2, e_ov2 = pcall(bytes.packsize, "c9223372036854775808")
        \\assert(not ok_ov2 and tostring(e_ov2):find("format result too large", 1, true))
        \\assert(bytes.packsize("c9223372036854775807") == 9223372036854775807)
        \\
        \\-- M5: NaN is packed with canonical positive quiet NaN bits
        \\local nan1 = 0.0 / 0.0
        \\local nan2 = -(0.0 / 0.0)
        \\local nan3 = math.huge - math.huge
        \\for _, nv in ipairs({ nan1, nan2, nan3 }) do
        \\    assert(bytes.pack("<f", nv):hex() == "0000c07f")
        \\    assert(bytes.pack(">f", nv):hex() == "7fc00000")
        \\    assert(bytes.pack("<d", nv):hex() == "000000000000f87f")
        \\    assert(bytes.pack(">d", nv):hex() == "7ff8000000000000")
        \\end
        \\-- -0.0 still keeps its sign bit.
        \\assert(bytes.pack("<f", -0.0):hex() == "00000080")
        \\assert(bytes.pack("<d", -0.0):hex() == "0000000000000080")
        \\
        \\-- L1: self-aliasing pack_into must not trip overlapping @memcpy
        \\local self_b = bytes.from_hex("01020304")
        \\assert(self_b:pack_into(1, "c4", self_b) == 5)
        \\assert(self_b:hex() == "01020304")
        \\local empty_b = bytes.new(0)
        \\assert(empty_b:pack_into(1, "c0", empty_b) == 1)
        \\
        \\-- L3: bytes.from_table accepts exact integral floats (matching b[i]=v and bytes.new)
        \\local ft = bytes.from_table({ 65.0, 66.0, 0.0, -0.0, 255.0 })
        \\assert(ft == bytes.from_hex("41420000ff"))
        \\for _, bad_t in ipairs({ { 65.5 }, { -1.0 }, { 256.0 }, { 0/0 }, { math.huge }, { "65" } }) do
        \\    assert(not pcall(bytes.from_table, bad_t))
        \\end
        \\print("review_pack_ok")
    , "review_pack_ok\n");
}

test "bytes: sha256 total_len bounded on restore and checked on update (L2)" {
    const gpa = testing.allocator;
    const schema = keyframeser.schema;
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const cap_src =
        \\h = bytes.sha256_new()
        \\for i = 1, 20 do end
        \\local ok_big, err_big = pcall(h.update, h, "abcd")
        \\local ok_fit = pcall(h.update, h, "abc")
        \\local ok_over, err_over = pcall(h.update, h, "x")
        \\print(ok_big, tostring(err_big):find("2^61 - 1", 1, true) ~= nil, ok_fit, ok_over, tostring(err_over):find("2^61 - 1", 1, true) ~= nil, #h:digest())
    ;
    var cap_tree = try parser.parse(gpa, cap_src, &diags);
    defer cap_tree.deinit();
    var cap_chunk = try compiler.compile(gpa, vm.heap, cap_src, cap_tree.root, &diags);
    defer cap_chunk.deinit();
    vm.setSuspendCtl(.{ .after_safepoints = 10 });
    try testing.expect((try vm.start(cap_chunk.proto)) == .suspended);

    const base_snap = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(base_snap);

    // 1. Out-of-range total_len (2^61 and maxInt(u64) - 63) must be rejected on restore.
    for ([_]u64{ bytes_obj.max_sha256_bytes + 1, std.math.maxInt(u64) - 63 }) |bad_len| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var file = try schema.SnapshotFile.decode(a, base_snap);
        const objs = try a.dupe(@TypeOf(file.keyframe.objects[0]), file.keyframe.objects);
        var found = false;
        for (objs) |*o| {
            if (o.body == .HeapSha256) {
                o.body.HeapSha256.total_len = bad_len;
                o.body.HeapSha256.buf = &.{};
                found = true;
            }
        }
        try testing.expect(found);
        file.keyframe.objects = objs;
        const bad_bytes = try file.encode(gpa);
        defer gpa.free(bad_bytes);
        try testing.expectError(
            error.InvalidVmState,
            keyframeser.restore(gpa, bad_bytes, keyframeser.Program.of(cap_src), keyframeser.NativeRegistry.base()),
        );
    }

    // 2. Valid boundary total_len = 2^61 - 4 (mod 64 == 60): restore succeeds,
    //    update(+4) raises cleanly, update(+3) reaches 2^61 - 1, update(+1) raises.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var file = try schema.SnapshotFile.decode(a, base_snap);
        const objs = try a.dupe(@TypeOf(file.keyframe.objects[0]), file.keyframe.objects);
        const zero60: [60]u8 = @splat(0);
        for (objs) |*o| {
            if (o.body == .HeapSha256) {
                o.body.HeapSha256.total_len = bytes_obj.max_sha256_bytes - 3;
                o.body.HeapSha256.buf = &zero60;
            }
        }
        file.keyframe.objects = objs;
        const boundary_bytes = try file.encode(gpa);
        defer gpa.free(boundary_bytes);

        const resumed = try keyframeser.restore(gpa, boundary_bytes, keyframeser.Program.of(cap_src), keyframeser.NativeRegistry.base());
        defer {
            resumed.deinit();
            gpa.destroy(resumed);
        }
        var out_buf: [512]u8 = undefined;
        var out_w = @import("io.zig").Writer.fixed(&out_buf);
        resumed.out = &out_w;
        try testing.expect((try resumed.exec()) == .finished);
        try testing.expectEqualStrings("false\ttrue\ttrue\tfalse\ttrue\t32\n", out_w.buffered());
    }
}

test "json.encode: sparse DAG in indent mode and interrupt polling (M4)" {
    // 1. Sparse non-empty table reused at multiple depths in indent mode.
    try expectProgram(
        \\local leaf = {}
        \\for i = 1, 20000 do leaf[i] = 1 end
        \\for i = 2, 20000 do leaf[i] = nil end
        \\local node = leaf
        \\for _ = 1, 10 do
        \\    node = { node, node }
        \\end
        \\local root = { leaf, node }
        \\local pretty = json.encode(root, { indent = 2 })
        \\local compact = json.encode(root)
        \\-- Depth-1 leaf starts with 2-space indent; depth-11 leaf has 22-space indent.
        \\assert(pretty:sub(1, 16) == "[\n  [\n    1\n  ],")
        \\assert(pretty:find("\n                      [\n                        1\n                      ]", 1, true) ~= nil)
        \\local d1 = json.decode(pretty)
        \\local d2 = json.decode(compact)
        \\assert(#d1 == 2 and #d1[1] == 1 and d1[1][1] == 1)
        \\assert(#d2 == 2 and #d2[1] == 1 and d2[1][1] == 1)
        \\print("json_sparse_ok")
    , "json_sparse_ok\n");

    // 2. Interrupt polling fires in json.encode (compact, indented, sort_keys, long string).
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const json_tbl = @import("table.zig").Table.fromHeader(vm.globals.get(try vm.heap.internValue("json")).asHeap());
    const encode_fn = json_tbl.get(try vm.heap.internValue("encode"));
    var res: [1]Value = .{Value.nil()};

    // Array table.
    const arr = try vm.heap.newTable();
    for (1..5000) |i| try arr.set(vm.gpa, Value.int(@intCast(i)), Value.int(@intCast(i)));

    // Options table { indent = 2, sort_keys = true }.
    const opts = try vm.heap.newTable();
    try opts.set(vm.gpa, try vm.heap.internValue("indent"), Value.int(2));
    try opts.set(vm.gpa, try vm.heap.internValue("sort_keys"), Value.boolean(true));

    vm.heap.requestInterrupt();
    try testing.expectError(error.Interrupted, vm.callValue(encode_fn, &.{Value.heap(&arr.header)}, &res));
    vm.heap.clearInterrupt();

    vm.heap.requestInterrupt();
    try testing.expectError(error.Interrupted, vm.callValue(encode_fn, &.{ Value.heap(&arr.header), Value.heap(&opts.header) }, &res));
    vm.heap.clearInterrupt();

    // Long string (> 4096 bytes).
    const long_buf = try gpa.alloc(u8, 10000);
    defer gpa.free(long_buf);
    @memset(long_buf, 'x');
    const long_str = try vm.heap.internValue(long_buf);
    vm.heap.requestInterrupt();
    try testing.expectError(error.Interrupted, vm.callValue(encode_fn, &.{long_str}, &res));
    vm.heap.clearInterrupt();
}
