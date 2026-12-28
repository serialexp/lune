//! JSON5 ES5 IdentifierName classes, pinned to Unicode 16.0.0.
const ranges = @import("../gen/json_identifiers.zig").ranges;

pub fn contains(cp: u21, first: bool) bool {
    if (cp < 128) return switch (cp) {
        'a'...'z', 'A'...'Z', '_', '$' => true,
        '0'...'9' => !first,
        else => false,
    };
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const range = ranges[mid];
        if (cp < range.first) {
            hi = mid;
        } else if (cp > range.last) {
            lo = mid + 1;
        } else {
            return !first or range.start;
        }
    }
    return false;
}
