//! ASCII hot path reads in order; a NUL never grants a speculative next byte.
inline fn continuation(c: u8) bool {
    return c & 0xc0 == 0x80;
}
pub export fn utf8(s: [*:0]const u8) linksection(".entry") u32 {
    var i: usize = 0;
    while (true) {
        inline for (0..8) |_| {
            const c = s[i];
            if (c -% 1 >= 127) {
                if (c == 0) return 1;
                if (c < 0xc2 or c > 0xf4) return 0;
                const d = s[i + 1];
                if (!continuation(d)) return 0;
                if (c < 0xe0) {
                    i += 2;
                    break;
                }
                if ((c == 0xe0 and d < 0xa0) or (c == 0xed and d >= 0xa0)) return 0;
                if (!continuation(s[i + 2])) return 0;
                if (c < 0xf0) {
                    i += 3;
                    break;
                }
                if ((c == 0xf0 and d < 0x90) or (c == 0xf4 and d >= 0x90)) return 0;
                if (!continuation(s[i + 3])) return 0;
                i += 4;
                break;
            }
            i += 1;
        }
    }
}
