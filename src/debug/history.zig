//! The session's history (doc 86 §6): the effect log its VMs share, and the
//! keyframes taken along the live run, under one memory budget.
//!
//! A keyframe is an encoded snapshot (`keyframeser.encodeSnapshot`) taken
//! in a prologue at step `s`. Restoring it into a scratch VM and replaying
//! the log from its cursor reaches every later position in the state the
//! live run had there (§6.1). The history holds only bytes and scalars, so
//! it outlives every VM that records into it or replays from it.
//!
//! The policy uses counts only (§6.3), so where keyframes fall does not
//! depend on the machine: the next one is due `max(min_steps, ratio ×
//! heap_units)` steps after the last, with `heap_units` read off the last
//! keyframe's encoded size.

const std = @import("std");
const interp = @import("../interp.zig");
const keyframeser = @import("../keyframeser.zig");
const effectlog = @import("../effectlog.zig");
const hostreplay = @import("../hostreplay.zig");

const Allocator = std.mem.Allocator;
const Vm = interp.Vm;
const Value = @import("../value.zig").Value;

/// What the host chooses for a session's history.
pub const Options = struct {
    /// The program the keyframes were captured from; a restore recompiles
    /// it (`keyframeser.restore`).
    program: keyframeser.Program,
    /// Rebinds the natives a keyframe names.
    natives: keyframeser.NativeRegistry = keyframeser.NativeRegistry.base(),
    /// Resident bytes the keyframes and the log may use together (D10).
    budget: usize = default_budget,
    /// The fewest steps between two periodic keyframes.
    min_steps: u64 = 20_000,
    /// Steps per heap unit between two periodic keyframes. Provisional:
    /// Q-B sets it from measurement. 32 keeps capture, at about 165 ns per
    /// unit, under 15% of tier-0 time at ~30 ns a step.
    ratio: u64 = 32,
    /// A replay longer than this takes keyframes on the way (§6.4).
    zoom_steps: u64 = 20_000,
    /// The log may grow by `budget / log_share` bytes of memory
    /// (`EffectLog.held`) past the newest keyframe before the next keyframe
    /// is taken early, so the log before it can go and the budget holds
    /// between periodic keyframes (§6.3).
    log_share: usize = 4,
    /// At the frontier, compare the scratch VM's state with the live VM's
    /// (§6.4): a difference means the replay is not exact, and is reported
    /// on the console. Costs two snapshots per hand-off; for tests and bug
    /// reports.
    verify_frontier: bool = false,
    /// Makes and frees the VMs a replay runs in when the live VM is not a
    /// plain one. Null: `keyframeser.restore`, into a VM of the history's
    /// own.
    scratch: ?Scratch = null,
};

/// The host's maker of scratch VMs (doc 86 §9.6): a C API VM lives in a
/// box whose host functions a replay calls with that box, so its scratch
/// VMs live in scratch boxes. `restore` binds the keyframe's host natives
/// itself (`NativeRegistry.host`); `drop` frees what `restore` made.
pub const Scratch = struct {
    ctx: *anyopaque,
    restore: *const fn (ctx: *anyopaque, gpa: Allocator, bytes: []const u8, program: keyframeser.Program, natives: keyframeser.NativeRegistry) keyframeser.RestoreError!*Vm,
    drop: *const fn (ctx: *anyopaque, vm: *Vm) void,
    /// The host side of scratch VM `vm`, through which a replay performs
    /// the host's records (`hostreplay.zig`). Null for a host that logs
    /// none.
    host: ?*const fn (ctx: *anyopaque, vm: *Vm) hostreplay.Host = null,
};

/// Where the run is, as history orders it (doc 86 §9.6): the step, then the
/// effect log's length there. The step stands still while the host works
/// between entries, and while a native raises; the log does not. Both only
/// grow, so the pair orders points in the run as they happened, and a
/// replay reaches the same pair at the same point (its log cursor is where
/// the live run's log had grown to).
pub const Mark = struct {
    step: u64,
    cursor: usize,

    /// After every point a run reaches.
    pub const end: Mark = .{ .step = std.math.maxInt(u64), .cursor = std.math.maxInt(usize) };

    /// Where `vm` is now, live (recording) or replaying, as
    /// `keyframeser.encodeSnapshot` records its cursor.
    pub fn of(vm: *const Vm) Mark {
        return .{ .step = vm.safepoint_seq, .cursor = if (vm.effect_mode == .record) vm.effect_log.len() else vm.effect_cursor };
    }

    pub fn order(a: Mark, b: Mark) std.math.Order {
        if (a.step != b.step) return std.math.order(a.step, b.step);
        return std.math.order(a.cursor, b.cursor);
    }

    pub fn lt(a: Mark, b: Mark) bool {
        return a.order(b) == .lt;
    }

    pub fn min(a: Mark, b: Mark) Mark {
        return if (a.lt(b)) a else b;
    }
};

/// A host resource the live run released at `at` that a replay may still
/// use (`interp.DebugHooks.retain`).
const Retained = struct {
    at: Mark,
    res: interp.Retained,
};

/// One `MH_FN_PURE` call of the live run, while `Options.verify_frontier`
/// is on: where it was made, and a digest of its results
/// (`purityDigest`). A replay's call of it must match (doc 86 §9.6).
pub const PureCall = struct {
    at: Mark,
    digest: u64,
};

/// A digest of a host function's results that a replay reproduces: a
/// string by its bytes, any other heap object by its id (deterministic, as
/// a restore keeps it), a scalar by its tag and bits. A string's id alone
/// would not do: interning different bytes takes the same next id.
pub fn purityDigest(results: []const Value) u64 {
    const string = @import("../string.zig");
    var hasher = std.hash.Wyhash.init(0x9e37_79b9_7f4a_7c15);
    for (results) |v| {
        hasher.update(&.{@intFromEnum(v.tag)});
        if (v.isHeap()) {
            const header = v.asHeap();
            hasher.update(&.{@intFromEnum(header.type)});
            if (v.heapType() == .string) {
                const b = string.String.fromHeader(header).bytes();
                hasher.update(std.mem.asBytes(&b.len));
                hasher.update(b);
            } else hasher.update(std.mem.asBytes(&header.id));
        } else hasher.update(std.mem.asBytes(&v.payload.bits));
    }
    return hasher.final();
}

pub const default_budget: usize = 1 << 30;

/// Encoded bytes per heap unit, for sizing the interval from a keyframe.
const bytes_per_unit: usize = 16;

/// A breakpoint's hit count at a keyframe's step (§5.2): replay starts
/// from these.
pub const HitCount = @import("breakpoints.zig").HitCount;

pub const Keyframe = struct {
    /// `safepoint_seq` at the keyframe: the prologue it was taken in.
    /// With `cursor`, its place in the run (`mark`).
    step: u64,
    /// Owned.
    bytes: []u8,
    /// Owned. The breakpoints' counts at `step`.
    hits: []HitCount,
    /// Taken by a replay, not the live run (§6.4): thinned first.
    zoom: bool = false,
    /// The log position the keyframe's VM was at: replay from it reads the
    /// log from here, so nothing before the oldest keyframe's is needed.
    cursor: usize = 0,
    /// The top frame's `visit_pc` before the prologue the keyframe was taken
    /// in. The snapshot holds the state after that prologue, which a restore
    /// resumes past, so the replay runs the prologue's check itself and
    /// judges its line visit by this (doc 86 §5.3).
    last: u32 = interp.CallFrame.no_visit,
    /// Doc 86 §9.6: the embedding host had a wait function set, the one
    /// piece of box state the VM does not hold. A replay installs its
    /// scratch box's wait when it did (`Scratch.host`).
    host_wait: bool = false,

    pub fn mark(self: Keyframe) Mark {
        return .{ .step = self.step, .cursor = self.cursor };
    }

    fn cost(self: Keyframe) usize {
        return self.bytes.len + self.hits.len * @sizeOf(HitCount);
    }
};

pub const History = struct {
    gpa: Allocator,
    options: Options,
    /// The effect log the live VM records into and every scratch VM
    /// replays from (`Vm.shareEffectLog`).
    log: effectlog.EffectLog = .{},
    /// Oldest first, by `Keyframe.mark`.
    keyframes: std.ArrayList(Keyframe) = .empty,
    /// The step the next periodic keyframe is due at.
    next_due: u64 = 0,
    /// The log's held memory (`EffectLog.held`) at which the next keyframe
    /// is due whatever the step (`Options.log_share`).
    log_mark: usize = std.math.maxInt(usize),
    /// Resident bytes of `keyframes`.
    keyframe_bytes: usize = 0,
    /// The oldest keyframe is no longer the start of the program: older
    /// ones were dropped to stay in the budget, or a barrier cut history
    /// (§6.2, §6.3).
    trimmed: bool = false,
    /// Where the keyframe a running scratch VM was restored from is, while
    /// one runs: the log from its cursor on, and what was retained after
    /// it, stay.
    hold: Mark = .end,
    /// A call that cannot be recorded ran live (§6.2): history starts afresh
    /// at the next keyframe, and until then reaches no further than the call.
    barrier_pending: bool = false,
    /// History starts where a barrier cut it, not where the program did.
    barrier: bool = false,
    /// The step of the keyframe the last barrier cut history at. A barrier
    /// keyframe is taken no sooner than `Options.min_steps` after it, so a
    /// host calling an unflagged function every frame costs no more
    /// captures than the periodic rate (doc 86 §9.6).
    last_cut: ?u64 = null,
    /// Live keyframes taken (zoom ones not counted): what the coalescing
    /// is measured by.
    taken: u64 = 0,
    /// Host resources kept for replays, in run order (doc 86 §9.6). One
    /// goes once no keyframe and no running scratch VM is from before it.
    retained: std.ArrayList(Retained) = .empty,
    /// What `retained` costs, counted in `resident`.
    retained_bytes: usize = 0,
    /// The live run's pure calls, in order, while `verify_frontier` is on
    /// (doc 86 §9.6). Those before the oldest keyframe are dropped, so an
    /// index into it is kept absolute: `pure_dropped` plus the position.
    pure_calls: std.ArrayList(PureCall) = .empty,
    pure_dropped: u64 = 0,

    pub fn init(gpa: Allocator, options: Options) History {
        var h: History = .{ .gpa = gpa, .options = options, .next_due = 0 };
        h.markLog();
        return h;
    }

    /// The log may grow its share of the budget from here before the next
    /// keyframe falls due.
    fn markLog(self: *History) void {
        self.log_mark = self.log.held() +| self.options.budget / @max(1, self.options.log_share);
    }

    /// No keyframe could be taken now: the next is asked for at `step`, or
    /// once the log grows its share again.
    pub fn postpone(self: *History, step: u64) void {
        self.next_due = step;
        self.markLog();
    }

    pub fn deinit(self: *History) void {
        for (self.keyframes.items) |k| self.free(k);
        self.keyframes.deinit(self.gpa);
        self.log.deinit(self.gpa);
        for (self.retained.items) |r| r.res.release(r.res.ctx);
        self.retained.deinit(self.gpa);
        self.pure_calls.deinit(self.gpa);
    }

    /// The live run made a pure call at `where` (`verify_frontier` only).
    pub fn notePure(self: *History, where: Mark, digest: u64) Allocator.Error!void {
        try self.pure_calls.append(self.gpa, .{ .at = where, .digest = digest });
    }

    /// The absolute index of the first pure call a replay from a keyframe
    /// at `from` makes. A call at the keyframe's own mark was made after it:
    /// the keyframe was taken before anything else happened there.
    pub fn pureFrom(self: *const History, from: Mark) u64 {
        const items = self.pure_calls.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].at.lt(from)) lo = mid + 1 else hi = mid;
        }
        return self.pure_dropped + lo;
    }

    /// The pure call at absolute index `i`, if the live run made it and it
    /// has not been dropped.
    pub fn pureAt(self: *const History, i: u64) ?PureCall {
        if (i < self.pure_dropped) return null;
        const local = i - self.pure_dropped;
        if (local >= self.pure_calls.items.len) return null;
        return self.pure_calls.items[@intCast(local)];
    }

    /// Drop the pure calls no replay can make any more: those before
    /// `limit` (`releaseRetained`'s).
    fn dropPureCalls(self: *History, limit: Mark) void {
        var n: usize = 0;
        while (n < self.pure_calls.items.len and self.pure_calls.items[n].at.lt(limit)) n += 1;
        if (n == 0) return;
        self.pure_calls.replaceRangeAssumeCapacity(0, n, &.{});
        self.pure_dropped += n;
    }

    /// Keep `res`, which the live run released at `where`, for as long as
    /// a replay can reach back before it. False when it cannot be kept (out
    /// of memory): the caller releases it, and a replay from before `where`
    /// then fails to restore instead of reading freed memory.
    pub fn retain(self: *History, where: Mark, res: interp.Retained) bool {
        if (self.keyframes.items.len == 0) return false;
        std.debug.assert(self.retained.items.len == 0 or !where.lt(self.retained.items[self.retained.items.len - 1].at));
        self.retained.append(self.gpa, .{ .at = where, .res = res }) catch return false;
        self.retained_bytes += res.bytes;
        return true;
    }

    /// Release what no replay can reach any more: the resources released
    /// before the oldest keyframe and before a running scratch VM's. A
    /// keyframe at the same mark may still hold the resource (taken in the
    /// prologue, before the sweep that released it).
    fn releaseRetained(self: *History) void {
        const oldest: Mark = if (self.keyframes.items.len == 0) .end else self.keyframes.items[0].mark();
        const limit = oldest.min(self.hold);
        self.dropPureCalls(limit);
        var n: usize = 0;
        while (n < self.retained.items.len and self.retained.items[n].at.lt(limit)) n += 1;
        if (n == 0) return;
        for (self.retained.items[0..n]) |r| {
            self.retained_bytes -= r.res.bytes;
            r.res.release(r.res.ctx);
        }
        self.retained.replaceRangeAssumeCapacity(0, n, &.{});
    }

    fn free(self: *History, k: Keyframe) void {
        self.gpa.free(k.bytes);
        self.gpa.free(k.hits);
    }

    /// What the log occupies in memory: what its lists hold allocated, not
    /// only what they use.
    pub fn logBytes(self: *const History) usize {
        return self.log.entries.capacity * @sizeOf(effectlog.Effect) + self.log.bytes.capacity;
    }

    /// The budget's resident side (§6.3): keyframes and log.
    pub fn resident(self: *const History) usize {
        return self.keyframe_bytes + self.logBytes() + self.retained_bytes + self.pure_calls.capacity * @sizeOf(PureCall);
    }

    /// Where history starts: the oldest keyframe, or null while there is
    /// none.
    pub fn start(self: *const History) ?Mark {
        return if (self.keyframes.items.len == 0) null else self.keyframes.items[0].mark();
    }

    /// Whether a keyframe is due at `step`: the periodic one, or an early
    /// one because the log has grown its share of the budget.
    pub fn due(self: *const History, step: u64) bool {
        return step >= self.next_due or self.log.held() >= self.log_mark;
    }

    /// The newest keyframe at or before `m`, as an index.
    pub fn at(self: *const History, m: Mark) ?usize {
        const items = self.keyframes.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (!m.lt(items[mid].mark())) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else lo - 1;
    }

    /// Take the periodic keyframe of `vm`, which must be at a capturable
    /// prologue (`Vm.canCaptureHere`), or idle (doc 86 §9.6: an embedded VM
    /// between host entries, `last` then `no_visit`). `hits` is the breakpoints' counts now (copied). Fails with
    /// `error.CaptureInsideNativeActivation` where capture is refused, and
    /// leaves the history as it was.
    pub fn capture(self: *History, vm: *Vm, hits: []const HitCount, last: u32) !void {
        const units = try self.take(vm, hits, last, false);
        self.next_due = vm.safepoint_seq +| @max(self.options.min_steps, self.options.ratio *| units);
        if (self.barrier_pending) self.cutAtNewest();
        self.markLog();
    }

    /// An unrecordable call ran (§6.2): the next live keyframe becomes the
    /// start of history. It is taken at the next prologue that can carry
    /// one, but no sooner than `min_steps` after the previous barrier's
    /// keyframe, and a barrier while one is already pending changes nothing
    /// (doc 86 §9.6: barriers are coalesced).
    pub fn markBarrier(self: *History) void {
        if (self.barrier_pending) return;
        self.barrier_pending = true;
        const floor: u64 = if (self.last_cut) |s| s +| self.options.min_steps else 0;
        self.next_due = @min(self.next_due, floor);
    }

    /// Every keyframe before the newest goes, and the log before it: the
    /// replay from an older one would run the barrier's call again.
    fn cutAtNewest(self: *History) void {
        // Removed together, then one cut of the log: one at a time would
        // move what is left of the log once per keyframe.
        const n = self.keyframes.items.len - 1;
        for (self.keyframes.items[0..n]) |k| {
            self.keyframe_bytes -= k.cost();
            self.free(k);
        }
        self.keyframes.replaceRangeAssumeCapacity(0, n, &.{});
        if (n > 0) self.trimmed = true;
        self.trimLog();
        self.barrier_pending = false;
        self.barrier = true;
        self.last_cut = self.keyframes.items[0].step;
    }

    /// Take a zoom keyframe of a scratch VM (§6.4): the periodic schedule
    /// is the live run's, and is left alone.
    pub fn captureZoom(self: *History, vm: *Vm, hits: []const HitCount, last: u32) !void {
        _ = try self.take(vm, hits, last, true);
    }

    fn take(self: *History, vm: *Vm, hits: []const HitCount, last: u32, zoom: bool) !u64 {
        const bytes = try keyframeser.encodeSnapshot(self.gpa, vm);
        const here = Mark.of(vm);
        if (!zoom) self.taken += 1;
        const units: u64 = @max(1, bytes.len / bytes_per_unit);
        const hits_copy = self.gpa.dupe(HitCount, hits) catch |e| {
            self.gpa.free(bytes);
            return e;
        };
        // `add` owns both from here, failing or not.
        try self.add(.{
            .step = here.step,
            .bytes = bytes,
            .hits = hits_copy,
            .zoom = zoom,
            .cursor = here.cursor,
            .last = last,
            .host_wait = vm.host_wait != null,
        });
        return units;
    }

    /// Add `k`, owned from here on, in run order (`Keyframe.mark`), then
    /// thin to the budget. A keyframe larger than the whole budget replaces
    /// every other one: history then starts at it (§6.3).
    pub fn add(self: *History, k: Keyframe) !void {
        errdefer self.free(k);
        const m = k.mark();
        var at_ix = self.keyframes.items.len;
        while (at_ix > 0 and m.lt(self.keyframes.items[at_ix - 1].mark())) at_ix -= 1;
        if (at_ix > 0 and self.keyframes.items[at_ix - 1].mark().order(m) == .eq) {
            // One keyframe per mark: the first stands.
            self.free(k);
            return;
        }
        try self.keyframes.insert(self.gpa, at_ix, k);
        self.keyframe_bytes += k.cost();
        if (k.cost() > self.options.budget) {
            while (self.keyframes.items.len > 1) {
                const drop_ix: usize = if (self.keyframes.items[0].mark().order(m) == .eq) 1 else 0;
                self.drop(drop_ix);
            }
            self.trimLog();
            return;
        }
        self.thin();
    }

    /// How wide the gap would grow if `items[i]` went, per step of its age:
    /// gap / age as a fixed-point number, so no division by zero or float.
    fn score(items: []const Keyframe, i: usize, newest: u64) u128 {
        const gap: u128 = items[i + 1].step - items[i - 1].step;
        const age: u128 = newest - items[i].step + 1;
        return (gap << 32) / age;
    }

    /// Drop one keyframe. Dropping the oldest leaves the log before the new
    /// oldest unread; the caller cuts it (`trimLog`) once it is done
    /// dropping.
    fn drop(self: *History, ix: usize) void {
        const k = self.keyframes.orderedRemove(ix);
        self.keyframe_bytes -= k.cost();
        self.free(k);
        if (ix == 0) self.trimmed = true;
    }

    /// Cut the log before the oldest keyframe's position, which nothing
    /// reads any more (§6.3), unless a running scratch VM still does.
    /// It also releases the retained resources nothing reaches any more.
    pub fn trimLog(self: *History) void {
        if (self.keyframes.items.len == 0) return;
        const upto = @min(self.keyframes.items[0].cursor, self.hold.cursor, self.log.len());
        if (upto > self.log.base) self.log.dropBefore(self.gpa, upto);
        self.releaseRetained();
    }

    /// A scratch VM restored from keyframe `kf` is about to run: it reads
    /// the log from the keyframe's cursor on, and may use what was retained
    /// after it.
    pub fn holdLog(self: *History, kf: Keyframe) void {
        self.hold = kf.mark();
    }

    /// The scratch VM is gone: the log may be cut again.
    pub fn releaseLog(self: *History) void {
        self.hold = .end;
        self.trimLog();
    }

    /// Bring `resident` under the budget (§6.3): drop the keyframe whose
    /// absence widens the gap least in proportion to its age, zoom
    /// keyframes first, so the newest stay dense and older ones fall at
    /// doubling gaps. The oldest and the newest stay while another can go;
    /// with only those two left the oldest goes, and history starts at the
    /// newest.
    fn thin(self: *History) void {
        while (self.resident() > self.options.budget and self.keyframes.items.len > 1) {
            const items = self.keyframes.items;
            if (items.len == 2) {
                self.drop(0);
                self.trimLog();
                break;
            }
            const newest = items[items.len - 1].step;
            var best: usize = 1;
            var best_zoom = items[1].zoom;
            var best_score: u128 = score(items, 1, newest);
            for (2..items.len - 1) |i| {
                const zoom = items[i].zoom;
                const s = score(items, i, newest);
                if ((zoom and !best_zoom) or (zoom == best_zoom and s < best_score)) {
                    best = i;
                    best_zoom = zoom;
                    best_score = s;
                }
            }
            self.drop(best);
        }
    }
};
