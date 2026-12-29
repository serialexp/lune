//! Closed-shape record layout planner (Gate 4 transfer rules):
//! - Contiguous unboxed AoS when post-init loops access all payload fields
//!   uniformly (e.g. 24 B/rec for three i64 fields).
//! - Hot/cold split (ctrl[1] + cold[] + contiguous hot AoS) when pre-sized
//!   arrays have post-init loops or random gathers touching a strict subset
//!   of payload fields.
//! - Packed ctrl bits for bool / optional (T | nil) / dynamic-scalar tags.
//! Zero benchmark-specific bit-packing or range compression.
const std = @import("std");

pub const nil_mask: u8 = 1;
pub const int_mask: u8 = 2;
pub const float_mask: u8 = 4;
pub const bool_mask: u8 = 8;
pub const string_mask: u8 = 16;
pub const number_mask: u8 = int_mask | float_mask;
pub const scalar_mask: u8 = number_mask | nil_mask | bool_mask;

pub const FieldRep = enum(u8) {
    always_nil,
    pure_int,
    pure_float,
    pure_bool,
    opt_int,
    opt_float,
    opt_bool,
    dyn_scalar,
};

pub const Group = enum(u8) {
    none,
    ctrl,
    cold,
    hot,
};

pub const ExactState = enum(u8) { none, exact, varied };

pub const FieldSpec = struct {
    name: []const u8 = "",
    mask: u8 = 0,
    always_written: bool = false,
    exact_state: ExactState = .none,
    exact_val: i64 = 0,
    lower_set: bool = false,
    lower_val: i64 = -1,
    origin_state: ExactState = .none,
    origin_plan: ?*const anyopaque = null,
    origin_rep: u32 = 0,
    /// Bitmask of post-init loop IDs that access this field.
    hot_reads: bool = false,
    random_access: bool = false,
    post_init_access: bool = false,
    // Computed layout properties:
    rep: FieldRep = .always_nil,
    group: Group = .none,
    /// Byte offset inside its payload group (hot or cold), multiple of 8.
    payload_off: u16 = 0,
    /// Bit offset inside ctrl byte(s) when rep uses ctrl bits.
    ctrl_byte: u16 = 0,
    ctrl_shift: u3 = 0,

    pub fn mergeExact(self: *FieldSpec, st: ExactState, v: i64) bool {
        if (st == .none or self.exact_state == .varied) return false;
        if (self.exact_state == .none) {
            self.exact_state = st;
            self.exact_val = v;
            return true;
        }
        if (st == .varied or self.exact_val != v) {
            self.exact_state = .varied;
            return true;
        }
        return false;
    }

    pub fn mergeLower(self: *FieldSpec, set: bool, v: i64) bool {
        if (!set) return false;
        if (!self.lower_set) {
            self.lower_set = true;
            self.lower_val = v;
            return true;
        }
        const next = @min(self.lower_val, v);
        if (next != self.lower_val) {
            self.lower_val = next;
            return true;
        }
        return false;
    }

    pub fn mergeOrigin(self: *FieldSpec, st: ExactState, plan_ptr: ?*const anyopaque, rep: u32) bool {
        if (st == .none or self.origin_state == .varied) return false;
        if (self.origin_state == .none) {
            self.origin_state = st;
            self.origin_plan = plan_ptr;
            self.origin_rep = rep;
            return true;
        }
        if (st == .varied or self.origin_plan != plan_ptr or self.origin_rep != rep) {
            self.origin_state = .varied;
            self.origin_plan = null;
            self.origin_rep = 0;
            return true;
        }
        return false;
    }
};

pub const max_fields = 32;

pub const Layout = struct {
    fields: [max_fields]FieldSpec = @splat(.{}),
    field_count: u8 = 0,
    /// True if layout splits ctrl / cold / hot into separate sibling spans in one allocation.
    split: bool = false,
    /// Bytes per row in ctrl span (0 if no ctrl bits needed).
    ctrl_stride: u16 = 0,
    /// Bytes per row in cold span (0 if no cold fields).
    cold_stride: u16 = 0,
    /// Bytes per row in hot span (or unified AoS stride when split == false).
    hot_stride: u16 = 0,
    /// Byte offset of ctrl byte(s) within AoS row when split == false.
    aos_ctrl_off: u16 = 0,
    /// Total bytes per row (sum of all strides).
    total_stride: u16 = 0,

    pub fn classifyField(mask: u8, always_written: bool) FieldRep {
        const eff = if (always_written) mask else (mask | nil_mask);
        if (eff == 0 or eff == nil_mask) return .always_nil;
        if (eff == int_mask) return .pure_int;
        if (eff == float_mask) return .pure_float;
        if (eff == bool_mask) return .pure_bool;
        if (eff == (int_mask | nil_mask)) return .opt_int;
        if (eff == (float_mask | nil_mask)) return .opt_float;
        if (eff == (bool_mask | nil_mask)) return .opt_bool;
        return .dyn_scalar;
    }

    pub fn ctrlBits(rep: FieldRep) u8 {
        return switch (rep) {
            .always_nil, .pure_int, .pure_float => 0,
            .pure_bool, .opt_int, .opt_float => 1,
            .opt_bool, .dyn_scalar => 2,
        };
    }

    pub fn hasPayload(rep: FieldRep) bool {
        return switch (rep) {
            .pure_int, .pure_float, .opt_int, .opt_float, .dyn_scalar => true,
            .always_nil, .pure_bool, .opt_bool => false,
        };
    }

    /// Finalize layout for a closed shape.
    /// `allow_split` is true for pre-sized arrays (known capacity before fill);
    /// dynamically grown arrays use single-span AoS so mremap grows in place.
    pub fn plan(self: *Layout, allow_split: bool) void {
        var total_bits: u16 = 0;
        var payload_count: u8 = 0;
        var random_payload: u8 = 0;
        var post_payload: u8 = 0;

        for (self.fields[0..self.field_count]) |*f| {
            f.rep = classifyField(f.mask, f.always_written);
            const bits = ctrlBits(f.rep);
            if (bits != 0) {
                // Keep 2-bit fields within a single byte (never straddle byte boundary).
                if (bits == 2 and (total_bits & 7) == 7) total_bits += 1;
                f.ctrl_byte = total_bits >> 3;
                f.ctrl_shift = @intCast(total_bits & 7);
                total_bits += bits;
            }
            if (hasPayload(f.rep)) {
                payload_count += 1;
                if (f.random_access) random_payload += 1;
                if (f.post_init_access) post_payload += 1;
            }
        }
        const ctrl_bytes: u16 = (total_bits + 7) >> 3;

        // Decide whether to split hot/cold payload fields:
        // If there are random-indexed accesses touching a strict non-empty subset
        // of payload fields, put those in hot and the rest in cold.
        // Otherwise if post-init accesses touch a strict non-empty subset, split
        // post-init accessed fields (hot) from init-only fields (cold).
        const split_by_random = allow_split and random_payload > 0 and random_payload < payload_count;
        const split_by_post = allow_split and !split_by_random and post_payload > 0 and post_payload < payload_count;
        const want_split_payload = split_by_random or split_by_post;
        const want_split_ctrl = allow_split and ctrl_bytes > 0 and payload_count > 0;

        self.split = want_split_payload or want_split_ctrl;

        if (self.split) {
            self.ctrl_stride = ctrl_bytes;
            var cold_off: u16 = 0;
            var hot_off: u16 = 0;
            for (self.fields[0..self.field_count]) |*f| {
                if (!hasPayload(f.rep)) {
                    f.group = if (ctrlBits(f.rep) != 0) .ctrl else .none;
                    continue;
                }
                const is_hot = if (split_by_random) f.random_access else if (split_by_post) f.post_init_access else true;
                if (is_hot) {
                    f.group = .hot;
                    f.payload_off = hot_off;
                    hot_off += 8;
                } else {
                    f.group = .cold;
                    f.payload_off = cold_off;
                    cold_off += 8;
                }
            }
            self.cold_stride = cold_off;
            self.hot_stride = hot_off;
            self.aos_ctrl_off = 0;
            self.total_stride = self.ctrl_stride + self.cold_stride + self.hot_stride;
        } else {
            // Single contiguous AoS span (pure unboxed AoS when ctrl_bytes == 0).
            self.ctrl_stride = 0;
            self.cold_stride = 0;
            var off: u16 = 0;
            for (self.fields[0..self.field_count]) |*f| {
                if (hasPayload(f.rep)) {
                    f.group = .hot;
                    f.payload_off = off;
                    off += 8;
                } else if (ctrlBits(f.rep) != 0) {
                    f.group = .ctrl;
                } else {
                    f.group = .none;
                }
            }
            self.aos_ctrl_off = off;
            const raw_stride = off + ctrl_bytes;
            // Align to 8 bytes if any 8-byte payload is present, else byte-packed.
            self.hot_stride = if (off > 0) (raw_stride + 7) & ~@as(u16, 7) else raw_stride;
            self.total_stride = self.hot_stride;
        }
    }
};
