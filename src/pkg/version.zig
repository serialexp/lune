//! Package and mahina versions (doc 92 §3, §6; gothab `mahina-registry.md`).
//!
//! Accepted manifest forms: `X.Y`, `X.Y.Z`, or `X.Y.Z-pre`.
//! `X.Y` means `X.Y.0`. Build metadata (`+...`) is refused because it would
//! allow two distinct version strings that compare equal.
//!
//! Ordering follows SemVer 2.0.0 (`VersionOrder::Semver` on the registry).

const std = @import("std");

pub const Version = struct {
    major: u64,
    minor: u64,
    patch: u64,
    /// Borrowed slice of the pre-release part after `-`, or `""` for a release.
    pre: []const u8 = "",

    /// Compatibility line (doc 92 §6):
    /// - `major >= 1`: `{ .major = major, .minor = null }` (`>= X.Y.Z` and `< (X+1).0.0`)
    /// - `major == 0`: `{ .major = 0, .minor = minor }` (`>= 0.Y.Z` and `< 0.(Y+1).0`)
    pub const Line = struct {
        major: u64,
        minor: ?u64,

        pub fn eql(a: Line, b: Line) bool {
            return a.major == b.major and a.minor == b.minor;
        }
    };

    pub fn line(self: Version) Line {
        return if (self.major == 0)
            .{ .major = 0, .minor = self.minor }
        else
            .{ .major = self.major, .minor = null };
    }

    pub fn isPrerelease(self: Version) bool {
        return self.pre.len > 0;
    }

    pub fn eql(a: Version, b: Version) bool {
        return a.major == b.major and
            a.minor == b.minor and
            a.patch == b.patch and
            std.mem.eql(u8, a.pre, b.pre);
    }

    /// SemVer 2.0.0 precedence ordering.
    pub fn order(a: Version, b: Version) std.math.Order {
        const maj = std.math.order(a.major, b.major);
        if (maj != .eq) return maj;
        const min = std.math.order(a.minor, b.minor);
        if (min != .eq) return min;
        const pat = std.math.order(a.patch, b.patch);
        if (pat != .eq) return pat;

        if (a.pre.len == 0 and b.pre.len == 0) return .eq;
        if (a.pre.len == 0) return .gt; // release > pre-release
        if (b.pre.len == 0) return .lt;
        return orderPre(a.pre, b.pre);
    }

    /// Whether `self` satisfies a request for `min` (doc 92 §6):
    /// - If `min` is a pre-release, only an exact match satisfies it.
    /// - Otherwise, `self` must be a release on the same line with `self >= min`.
    pub fn satisfies(self: Version, min: Version) bool {
        if (min.isPrerelease()) return self.eql(min);
        if (self.isPrerelease()) return false;
        if (!self.line().eql(min.line())) return false;
        return order(self, min) != .lt;
    }

    /// Format as canonical `X.Y.Z` or `X.Y.Z-pre`.
    pub fn formatAlloc(self: Version, a: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        if (self.pre.len == 0) {
            return std.fmt.allocPrint(a, "{d}.{d}.{d}", .{ self.major, self.minor, self.patch });
        }
        return std.fmt.allocPrint(a, "{d}.{d}.{d}-{s}", .{ self.major, self.minor, self.patch, self.pre });
    }

    /// Append canonical `X.Y.Z` or `X.Y.Z-pre` to `out`.
    pub fn appendCanonical(self: Version, a: std.mem.Allocator, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
        if (self.pre.len == 0) {
            try out.print(a, "{d}.{d}.{d}", .{ self.major, self.minor, self.patch });
        } else {
            try out.print(a, "{d}.{d}.{d}-{s}", .{ self.major, self.minor, self.patch, self.pre });
        }
    }
};

/// Parse a manifest version: `X.Y`, `X.Y.Z`, or `X.Y.Z-pre`.
/// `X.Y` normalizes to `X.Y.0`. Build metadata (`+...`) is refused.
/// The returned `pre` slice borrows from `s`.
pub fn parse(s: []const u8) ?Version {
    return parseImpl(s, true);
}

/// Parse a full SemVer 2.0.0 version without build metadata: `X.Y.Z` or `X.Y.Z-pre`.
/// The returned `pre` slice borrows from `s`.
pub fn parseFull(s: []const u8) ?Version {
    return parseImpl(s, false);
}

fn parseImpl(s: []const u8, allow_short: bool) ?Version {
    if (s.len == 0) return null;
    // Build metadata is explicitly refused everywhere.
    if (std.mem.indexOfScalar(u8, s, '+') != null) return null;

    const dash = std.mem.indexOfScalar(u8, s, '-');
    const core = if (dash) |d| s[0..d] else s;
    const pre = if (dash) |d| s[d + 1 ..] else "";

    // Split core into dot-separated numeric parts.
    const dot1 = std.mem.indexOfScalar(u8, core, '.') orelse return null;
    const major = parseNumericPart(core[0..dot1]) orelse return null;

    const rest1 = core[dot1 + 1 ..];
    if (std.mem.indexOfScalar(u8, rest1, '.')) |dot2| {
        const minor = parseNumericPart(rest1[0..dot2]) orelse return null;
        const patch = parseNumericPart(rest1[dot2 + 1 ..]) orelse return null;
        if (dash != null) {
            if (!isValidPre(pre)) return null;
        }
        return .{ .major = major, .minor = minor, .patch = patch, .pre = pre };
    } else {
        // Two-part form `X.Y`: only allowed when `allow_short` and no `-pre`.
        if (!allow_short or dash != null) return null;
        const minor = parseNumericPart(rest1) orelse return null;
        return .{ .major = major, .minor = minor, .patch = 0, .pre = "" };
    }
}

/// Parse a non-negative base-10 integer with no leading zeros (`0` or `[1-9][0-9]*`).
fn parseNumericPart(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    if (s.len > 1 and s[0] == '0') return null;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(u64, s, 10) catch null;
}

/// SemVer 2.0.0 pre-release validation: dot-separated non-empty `[0-9A-Za-z-]+`
/// identifiers, where purely numeric identifiers must not have leading zeros.
fn isValidPre(pre: []const u8) bool {
    if (pre.len == 0) return false;
    var it = std.mem.splitScalar(u8, pre, '.');
    while (it.next()) |ident| {
        if (ident.len == 0) return false;
        var all_digits = true;
        for (ident) |c| {
            const is_digit = c >= '0' and c <= '9';
            const is_alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
            if (!is_digit and !is_alpha and c != '-') return false;
            if (!is_digit) all_digits = false;
        }
        if (all_digits and ident.len > 1 and ident[0] == '0') return false;
    }
    return true;
}

fn isAllDigits(s: []const u8) bool {
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return s.len > 0;
}

/// SemVer 2.0.0 rule 11.4 pre-release identifier comparison.
fn orderPre(a: []const u8, b: []const u8) std.math.Order {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const pa = ia.next();
        const pb = ib.next();
        if (pa == null and pb == null) return .eq;
        if (pa == null) return .lt;
        if (pb == null) return .gt;
        const sa = pa.?;
        const sb = pb.?;
        const na = isAllDigits(sa);
        const nb = isAllDigits(sb);
        if (na and nb) {
            // Both have no leading zeros, so longer means numerically greater.
            const len_ord = std.math.order(sa.len, sb.len);
            if (len_ord != .eq) return len_ord;
            const byte_ord = std.mem.order(u8, sa, sb);
            if (byte_ord != .eq) return byte_ord;
        } else if (na) {
            return .lt; // numeric identifiers have lower precedence than non-numeric
        } else if (nb) {
            return .gt;
        } else {
            const byte_ord = std.mem.order(u8, sa, sb);
            if (byte_ord != .eq) return byte_ord;
        }
    }
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

test "version: parse X.Y, X.Y.Z, and X.Y.Z-pre" {
    const v_short = parse("1.2").?;
    try testing.expectEqual(@as(u64, 1), v_short.major);
    try testing.expectEqual(@as(u64, 2), v_short.minor);
    try testing.expectEqual(@as(u64, 0), v_short.patch);
    try testing.expectEqualStrings("", v_short.pre);
    try testing.expect(v_short.eql(parse("1.2.0").?));

    const v_full = parse("0.2.15").?;
    try testing.expectEqual(@as(u64, 0), v_full.major);
    try testing.expectEqual(@as(u64, 2), v_full.minor);
    try testing.expectEqual(@as(u64, 15), v_full.patch);

    const v_pre = parse("1.0.0-rc.1-beta").?;
    try testing.expectEqualStrings("rc.1-beta", v_pre.pre);
    try testing.expect(v_pre.isPrerelease());

    // Zero components and alphanumeric pre-release starting with 0 are valid SemVer.
    try testing.expect(parse("0.0") != null);
    try testing.expect(parse("0.0.0") != null);
    try testing.expect(parse("1.0.0-0") != null);
    try testing.expect(parse("1.0.0-0a") != null);

    // parseFull refuses X.Y shorthand.
    try testing.expect(parseFull("1.2") == null);
    try testing.expect(parseFull("1.2.0") != null);
    try testing.expect(parseFull("1.2.0-alpha.1") != null);
}

test "version: invalid forms are refused" {
    const bad = [_][]const u8{
        "",
        "1",
        "1.",
        ".1",
        "1.2.",
        "1.2.3.4",
        "v1.2.3",
        "01.2.3",
        "1.02.3",
        "1.2.03",
        "00.1",
        "1.2-rc.1", // pre-release on X.Y shorthand
        "1.2.3-", // empty pre-release
        "1.2.3-.a",
        "1.2.3-a.",
        "1.2.3-a..b",
        "1.2.3-01", // leading zero in numeric pre-release ident
        "1.2.3-a_b", // underscore not allowed in SemVer pre-release
        "1.2.3+build.1", // build metadata refused
        "1.2.3-rc.1+build",
        "+1.2.3",
        "-1.2.3",
        " 1.2.3",
        "1.2.3 ",
        "999999999999999999999999999999.0.0", // u64 overflow
    };
    for (bad) |s| {
        if (parse(s) != null) {
            std.debug.print("unexpectedly accepted version: '{s}'\n", .{s});
            return error.UnexpectedSuccess;
        }
    }
}

test "version: SemVer 2.0.0 precedence order" {
    // Canonical SemVer 2.0.0 example chain plus numeric > lexicographic cases.
    const chain = [_][]const u8{
        "0.1.0",
        "0.2.0",
        "1.0.0-alpha",
        "1.0.0-alpha.1",
        "1.0.0-alpha.2",
        "1.0.0-alpha.10",
        "1.0.0-alpha.beta",
        "1.0.0-beta",
        "1.0.0-beta.2",
        "1.0.0-beta.11",
        "1.0.0-rc.1",
        "1.0.0",
        "1.0.1",
        "1.1.0",
        "2.0.0",
    };
    for (chain, 0..) |sa, i| {
        const va = parse(sa).?;
        try testing.expectEqual(std.math.Order.eq, va.order(va));
        for (chain[i + 1 ..]) |sb| {
            const vb = parse(sb).?;
            try testing.expectEqual(std.math.Order.lt, va.order(vb));
            try testing.expectEqual(std.math.Order.gt, vb.order(va));
        }
    }
}

test "version: compatibility lines and satisfies" {
    const req21 = parse("2.1").?;
    try testing.expect(parse("2.1.0").?.satisfies(req21));
    try testing.expect(parse("2.9.9").?.satisfies(req21));
    try testing.expect(!parse("2.0.9").?.satisfies(req21));
    try testing.expect(!parse("3.0.0").?.satisfies(req21));
    try testing.expect(!parse("2.2.0-rc.1").?.satisfies(req21));

    // Below 1.0, minor acts as major.
    const req03 = parse("0.3").?;
    try testing.expect(parse("0.3.0").?.satisfies(req03));
    try testing.expect(parse("0.3.5").?.satisfies(req03));
    try testing.expect(!parse("0.4.0").?.satisfies(req03));
    try testing.expect(!parse("0.2.9").?.satisfies(req03));

    // Pre-release requests match only themselves.
    const req_pre = parse("1.0.0-rc.1").?;
    try testing.expect(parse("1.0.0-rc.1").?.satisfies(req_pre));
    try testing.expect(!parse("1.0.0-rc.2").?.satisfies(req_pre));
    try testing.expect(!parse("1.0.0").?.satisfies(req_pre));
}

test "version: canonical formatting" {
    const s1 = try parse("1.2").?.formatAlloc(testing.allocator);
    defer testing.allocator.free(s1);
    try testing.expectEqualStrings("1.2.0", s1);

    const s2 = try parse("1.2.3-rc.1").?.formatAlloc(testing.allocator);
    defer testing.allocator.free(s2);
    try testing.expectEqualStrings("1.2.3-rc.1", s2);
}
