//! Test-only stub providing `zobject_next_shape_id` when running `z-object`'s
//! own test suite with `-Dexternal-shape-counter=true`.
const std = @import("std");

var test_shape_counter = std.atomic.Value(u32).init(2);

export fn zobject_next_shape_id() callconv(.c) u32 {
    const id = test_shape_counter.fetchAdd(1, .monotonic);
    return 0x8000_0000 | (id & 0x7FFF_FFFF);
}
