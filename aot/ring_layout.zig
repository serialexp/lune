//! Wire layout shared only by the compiler and its position-independent stencil.
pub const Fold = extern struct {
    period: u32,
    base: u32,
    modulus: u32,
    intercept: u32,
    slope: u32,
    initial: u32,
};
pub const Operands = struct {
    modulus: u32,
    period: u32,
    bucket: u32,
    reciprocal: u64,
    shift: u8,
    last: u32,
};
pub const Row = extern struct { a: u32, anchors: [2]u32 };
pub const Line = extern struct { slope: u32, constant: u32 };
pub const Block = extern struct { force: [4]u32, linear: u32 };
pub const Walk = extern struct { index: u32, start: i32, step: i32 };
pub const Plan = extern struct {
    reciprocal: u64,
    middle: [48]u64,
    high: [31]u64,
    prefix: [5]u64,
    tiny: [8][64]u64,
    low: [1024]u32,
    rows: [4096]Row,
    lines: [13][13]Line,
    blocks: [13][13]Block,
    walks: [13]Walk,
    initial_sum: [13]Line,
    fold: Fold,
    bucket_mul: u32,
    quadratic: u32,
    prefix_quadratic: u32,
    seed: u32,
    offset: u32,
    negative_scale: u32,
};
comptime {
    var bytes: usize = 0;
    for (@typeInfo(Plan).@"struct".field_types) |T| bytes += @sizeOf(T);
    if (@sizeOf(Plan) > 65536 or bytes != @sizeOf(Plan)) @compileError("invalid ring image layout");
}
