//! Test-only stub providing `zobject_next_shape_id` and `zobject_thread_shape_state`
//! when running `z-object`'s own test suite with `-Dexternal-shape-counter=true`.
const std = @import("std");

const StubShapeThreadState = extern struct {
    buckets: [256]?*anyopaque = @splat(null),
    active_pin: ?*anyopaque = null,
};

var test_shape_counter = std.atomic.Value(u32).init(2);
threadlocal var test_shape_state: StubShapeThreadState = .{};

export fn zobject_next_shape_id() callconv(.c) u32 {
    const id = test_shape_counter.fetchAdd(1, .monotonic);
    return 0x8000_0000 | (id & 0x7FFF_FFFF);
}

export fn zobject_thread_shape_state() callconv(.c) *anyopaque {
    return @ptrCast(&test_shape_state);
}
