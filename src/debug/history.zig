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

const Allocator = std.mem.Allocator;
const Vm = interp.Vm;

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
};

pub const default_budget: usize = 1 << 30;

/// Encoded bytes per heap unit, for sizing the interval from a keyframe.
const bytes_per_unit: usize = 16;

/// A breakpoint's hit count at a keyframe's step (§5.2): replay starts
/// from these.
pub const HitCount = @import("breakpoints.zig").HitCount;

pub const Keyframe = struct {
    /// `safepoint_seq` at the keyframe: the prologue it was taken in.
    step: u64,
    /// Owned.
    bytes: []u8,
    /// Owned. The breakpoints' counts at `step`.
    hits: []HitCount,
    /// Taken by a replay, not the live run (§6.4): thinned first.
    zoom: bool = false,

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
    /// Oldest first, by step.
    keyframes: std.ArrayList(Keyframe) = .empty,
    /// The step the next periodic keyframe is due at.
    next_due: u64 = 0,
    /// Resident bytes of `keyframes`.
    keyframe_bytes: usize = 0,
    /// The oldest keyframe is no longer the start of the program: older
    /// ones were dropped to stay in the budget, or a barrier cut history
    /// (§6.2, §6.3).
    trimmed: bool = false,

    pub fn init(gpa: Allocator, options: Options) History {
        return .{ .gpa = gpa, .options = options, .next_due = 0 };
    }

    pub fn deinit(self: *History) void {
        for (self.keyframes.items) |k| self.free(k);
        self.keyframes.deinit(self.gpa);
        self.log.deinit(self.gpa);
    }

    fn free(self: *History, k: Keyframe) void {
        self.gpa.free(k.bytes);
        self.gpa.free(k.hits);
    }

    /// What the log occupies in memory.
    pub fn logBytes(self: *const History) usize {
        return self.log.entries.items.len * @sizeOf(effectlog.Effect) + self.log.bytes.items.len;
    }

    /// The budget's resident side (§6.3): keyframes and log.
    pub fn resident(self: *const History) usize {
        return self.keyframe_bytes + self.logBytes();
    }

    /// The step history starts at: the oldest keyframe's, or null while
    /// there is none.
    pub fn startStep(self: *const History) ?u64 {
        return if (self.keyframes.items.len == 0) null else self.keyframes.items[0].step;
    }

    /// Whether a periodic keyframe is due at `step`.
    pub fn due(self: *const History, step: u64) bool {
        return step >= self.next_due;
    }

    /// The newest keyframe at or before `step`, as an index.
    pub fn at(self: *const History, step: u64) ?usize {
        const items = self.keyframes.items;
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].step <= step) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else lo - 1;
    }

    /// Take the periodic keyframe of `vm`, which must be at a capturable
    /// prologue. `hits` is the breakpoints' counts now (copied). Fails with
    /// `error.CaptureInsideNativeActivation` where capture is refused, and
    /// leaves the history as it was.
    pub fn capture(self: *History, vm: *Vm, hits: []const HitCount) !void {
        const units = try self.take(vm, hits, false);
        self.next_due = vm.safepoint_seq +| @max(self.options.min_steps, self.options.ratio *| units);
    }

    /// Take a zoom keyframe of a scratch VM (§6.4): the periodic schedule
    /// is the live run's, and is left alone.
    pub fn captureZoom(self: *History, vm: *Vm, hits: []const HitCount) !void {
        _ = try self.take(vm, hits, true);
    }

    fn take(self: *History, vm: *Vm, hits: []const HitCount, zoom: bool) !u64 {
        const bytes = try keyframeser.encodeSnapshot(self.gpa, vm);
        errdefer self.gpa.free(bytes);
        const units: u64 = @max(1, bytes.len / bytes_per_unit);
        try self.add(.{ .step = vm.safepoint_seq, .bytes = bytes, .hits = try self.gpa.dupe(HitCount, hits), .zoom = zoom });
        return units;
    }

    /// Add `k`, owned from here on, in step order, then thin to the budget.
    /// A keyframe larger than the whole budget replaces every other one:
    /// history then starts at it (§6.3).
    pub fn add(self: *History, k: Keyframe) !void {
        errdefer self.free(k);
        var at_ix = self.keyframes.items.len;
        while (at_ix > 0 and self.keyframes.items[at_ix - 1].step > k.step) at_ix -= 1;
        if (at_ix > 0 and self.keyframes.items[at_ix - 1].step == k.step) {
            // One keyframe per step: the first stands.
            self.free(k);
            return;
        }
        try self.keyframes.insert(self.gpa, at_ix, k);
        self.keyframe_bytes += k.cost();
        if (k.cost() > self.options.budget) {
            while (self.keyframes.items.len > 1) {
                const drop_ix: usize = if (self.keyframes.items[0].step == k.step) 1 else 0;
                self.drop(drop_ix);
            }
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

    fn drop(self: *History, ix: usize) void {
        if (ix == 0) self.trimmed = true;
        const k = self.keyframes.orderedRemove(ix);
        self.keyframe_bytes -= k.cost();
        self.free(k);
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
