//! Pair a glue guard with the next continuation on its restored activation
//! (or the parent reached by the replayed return). Safe builds only.
const Proto = @import("bytecode.zig").Proto;
const code = @import("trace_code.zig");
const ir = @import("trace_ir.zig");

pub const Site = struct {
    owner: u32,
    exit: u32,
    snap: u32,
    pops: u8,
    pushes: u8,
    proto: *const Proto,
    pc: u32,
    visits: u64 = 0,
    attempts: u64 = 0,
    aborts: u64 = 0,
    settled: u64 = 0,
    entries: u64 = 0,
    native_entries: u64 = 0,
    terminals: u64 = 0,
    backedges: u64 = 0,
    finishes: u64 = 0,
};

pub const Probe = struct {
    rows: [64]Site = undefined,
    routes: struct { ir: bool = false, single: bool = false, multi: bool = false, moved: bool = false, silent: bool = false, cap: bool = false, yielded: bool = false } = .{},
    len: usize = 0,
    pending: ?struct { owner: u32, exit: u32, seq: u64 } = null,
    active: ?usize = null,
    recording: ?usize = null,
    seq: u64 = 0,
    base: usize = 0,
    pending_finish: ?struct { site: usize, seq: u64 } = null,

    pub fn receipt(self: *Probe, r: @import("trace_exec.zig").ExecResult, native: bool) void {
        if (!native) {
            self.routes.ir = true;
            return;
        }
        if (r.ledger_len == 1) self.routes.single = true;
        if (r.ledger_len > 1) self.routes.multi = true;
        if (r.pushed_frames != 0 or r.popped_frames != 0) self.routes.moved = true;
        if (r.silent_transitions != 0) self.routes.silent = true;
        if (r.ledger_len == @import("trace_exec.zig").LEDGER_CAP) self.routes.cap = true;
    }

    pub fn sites(self: *const Probe) []const Site {
        return self.rows[0..self.len];
    }

    pub fn replay(self: *Probe, owner: u32, exit: u32, seq: u64) void {
        self.active = null;
        self.pending = .{ .owner = owner, .exit = exit, .seq = seq };
    }

    pub fn returned(self: *Probe, seq: u64, parent: anytype) void {
        const p = self.pending orelse return;
        if (seq == p.seq) self.restore(p.owner, p.exit, 0, 0, 0, parent, @intCast(parent.pc));
    }

    pub fn restore(self: *Probe, owner: u32, exit: u32, snap: u32, pops: u8, pushes: u8, leaf: anytype, pc: u32) void {
        self.pending = null;
        self.seq = leaf.call_seq;
        self.base = leaf.base;
        const proto = leaf.closure.proto;
        self.active = for (self.sites(), 0..) |s, i| {
            if (s.owner == owner and s.exit == exit and s.pc == pc and s.proto == proto) break i;
        } else blk: {
            if (self.len == self.rows.len) {
                self.active = null;
                return;
            }
            const i = self.len;
            self.len += 1;
            self.rows[i] = .{ .owner = owner, .exit = exit, .snap = snap, .pops = pops, .pushes = pushes, .proto = proto, .pc = pc };
            break :blk i;
        };
        self.rows[self.active.?].visits += 1;
    }

    pub fn match(self: *Probe, proto: *const Proto, pc: u32, base: usize, seq: u64) ?*Site {
        const s = &self.rows[self.active orelse return null];
        return if (s.proto == proto and s.pc == pc and self.seq == seq and self.base == base) s else null;
    }

    pub fn attempt(self: *Probe, proto: *const Proto, pc: u32, base: usize, seq: u64) void {
        self.recording = null;
        const s = self.match(proto, pc, base, seq) orelse return;
        s.attempts += 1;
        self.recording = self.active;
        self.active = null;
    }

    pub fn aborted(self: *Probe, proto: *const Proto, pc: u32) void {
        const s = &self.rows[self.recording orelse return];
        self.recording = null;
        if (s.proto == proto and code.contAnchorPc(s.pc) == pc) s.aborts += 1;
    }

    pub fn executed(self: *Probe, ct: anytype, frame: anytype, exit: u32, native: bool) void {
        const a = ct.code.anchor;
        if (code.anchorKind(a.pc) != .cont) return;
        const s = self.match(a.proto, code.entryPc(a.pc), frame.base, frame.call_seq) orelse return;
        const active = self.active.?;
        self.active = null;
        s.entries += 1;
        if (native) s.native_entries += 1;
        if (exit >= ct.code.instrs.len) return;
        const term = ct.code.instrs[exit];
        if (term.op != .terminal) return;
        s.terminals += 1;
        if (frame.ctl.cont == .finish_op) self.pending_finish = .{ .site = active, .seq = frame.call_seq };
        if (term.a == @backingInt(ir.TerminalKind.backedge_interp)) s.backedges += 1;
    }

    pub fn finished(self: *Probe, seq: u64) void {
        const pending = self.pending_finish orelse return;
        if (pending.seq != seq) return;
        // Keep the witness until the next paired terminal: an accidental
        // second finish on the same activation must count as a duplicate.
        self.rows[pending.site].finishes += 1;
    }
};
