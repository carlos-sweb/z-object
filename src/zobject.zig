//! Generic objects with Fast Shapes (inline 8B slots + contiguous ext_slots),
//! automatic Dictionary Mode fallback, property descriptors, and prototype lookup.
//! Values and prototypes are borrowed: the caller manages their lifetime.
//! Enumeration follows ECMAScript array-index order, then string insertion order.
const std = @import("std");
const Allocator = std.mem.Allocator;
const property_mod = @import("property.zig");
const errors_mod = @import("errors.zig");
const zobject_options = @import("zobject_options");

const use_external_shape_counter = zobject_options.external_shape_counter;
extern fn zobject_next_shape_id() callconv(.c) u32;
extern fn zobject_thread_shape_state() callconv(.c) *anyopaque;

pub const ROOT_SHAPE_BUCKETS: usize = 256;
pub const CHILD_SHAPE_BUCKETS: usize = 8;

/// Reserved shape ID for freshly initialized empty objects (Fast Mode, 0 properties).
pub const EMPTY_SHAPE_ID: u32 = 1;

/// Bit 31 of `shape_id`: 1 = Dictionary Mode (automatic miss in VM/JIT Fast Shape ICs).
pub const DICT_SHAPE_BIT: u32 = 0x8000_0000;

/// Bit 30 of `shape_id`: 1 = Fast Shape contains at least one non-writable property
/// (or frozen state), preventing fast write assumptions while allowing fast reads.
pub const NON_WRITABLE_SHAPE_BIT: u32 = 0x4000_0000;

/// Bit 29 of `shape_id`: 1 = Fast Shape contains at least one non-default data property
/// (`!writable or !enumerable or !configurable`), gating inline JIT shape-preservation recycle.
pub const NON_DEFAULT_SHAPE_BIT: u32 = 0x2000_0000;

const SHAPE_RAW_ID_MASK: u32 = 0x1FFF_FFFF;

/// Thread-local root transition table + active cache pin stack.
/// Zero-allocation POD struct shared across `.o` boundaries when
/// `-Dexternal-shape-counter=true` is enabled.
pub const ShapeThreadState = extern struct {
    buckets: [ROOT_SHAPE_BUCKETS]?*anyopaque = @splat(null),
    active_pin: ?*anyopaque = null,
};

const LocalShapeCounter = struct {
    var value = std.atomic.Value(u32).init(2);
    threadlocal var state: ShapeThreadState = .{};
};

inline fn getThreadShapeState() *ShapeThreadState {
    if (comptime use_external_shape_counter) {
        return @ptrCast(@alignCast(zobject_thread_shape_state()));
    }
    return &LocalShapeCounter.state;
}

fn nextRawShapeCounter() u32 {
    while (true) {
        const raw_full = if (comptime use_external_shape_counter)
            zobject_next_shape_id()
        else
            LocalShapeCounter.value.fetchAdd(1, .monotonic);
        const raw = raw_full & SHAPE_RAW_ID_MASK;
        if (raw >= 2) return raw;
    }
}

/// Returns a globally unique, monotonically increasing Dictionary Mode shape ID (bit 31 = 1).
/// Shape ID 1 is reserved for freshly initialized empty objects.
pub fn nextGlobalShapeId() u32 {
    return DICT_SHAPE_BIT | nextRawShapeCounter();
}

/// Returns a globally unique Fast Shape ID (bit 31 = 0, bit 30 = `has_non_writable`,
/// bit 29 = `has_non_default`).
pub fn nextFastShapeId(has_non_writable: bool, has_non_default: bool) u32 {
    const nw_bit: u32 = if (has_non_writable) NON_WRITABLE_SHAPE_BIT else 0;
    const nd_bit: u32 = if (has_non_default) NON_DEFAULT_SHAPE_BIT else 0;
    return nw_bit | nd_bit | nextRawShapeCounter();
}

inline fn hashKey(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0, key);
}

inline fn normalizeFastDesc(d: property_mod.PropertyDescriptor) property_mod.PropertyDescriptor {
    return .{
        .writable = d.writable,
        .enumerable = d.enumerable,
        .configurable = d.configurable,
        .is_accessor = false,
        .borrowed_key = false,
    };
}

inline fn descMask3(d: property_mod.PropertyDescriptor) u8 {
    return @as(u8, @intFromBool(d.writable)) |
        (@as(u8, @intFromBool(d.enumerable)) << 1) |
        (@as(u8, @intFromBool(d.configurable)) << 2);
}

inline fn isDefaultDataDesc(d: property_mod.PropertyDescriptor) bool {
    return !d.is_accessor and d.writable and d.enumerable and d.configurable;
}

/// Per-slot metadata inside an immutable `Shape`.
pub const ShapeProp = struct {
    key: []const u8,
    key_hash: u64,
    desc: property_mod.PropertyDescriptor,
};

/// Optional per-Interpreter pin keeping created `Shape` transitions alive across
/// GC sweeps and `obj_pool` churn, releasing 100% of them on `Interpreter.deinit()`
/// so `std.testing.allocator` and multi-thread `$262.agent` workers leak 0 bytes.
pub const ShapeCachePin = struct {
    head: ?*Shape = null,
    alloc_ptr: ?*anyopaque = null,
    alloc_vtable: ?*const Allocator.VTable = null,
    prev_pin: ?*ShapeCachePin = null,
    next_pin: ?*ShapeCachePin = null,
    active: bool = false,

    pub fn activate(self: *ShapeCachePin, allocator: Allocator) void {
        std.debug.assert(!self.active);
        const state = getThreadShapeState();
        const old_top: ?*ShapeCachePin = if (state.active_pin) |p| @ptrCast(@alignCast(p)) else null;
        self.* = .{
            .head = null,
            .alloc_ptr = allocator.ptr,
            .alloc_vtable = allocator.vtable,
            .prev_pin = null,
            .next_pin = old_top,
            .active = true,
        };
        if (old_top) |top| {
            top.prev_pin = self;
        }
        state.active_pin = self;
    }

    pub fn deactivateAndRelease(self: *ShapeCachePin) void {
        if (!self.active) return;
        const state = getThreadShapeState();
        if (self.prev_pin) |prev| {
            prev.next_pin = self.next_pin;
        } else if (state.active_pin == @as(?*anyopaque, self)) {
            state.active_pin = if (self.next_pin) |n| @ptrCast(n) else null;
        }
        if (self.next_pin) |next| {
            next.prev_pin = self.prev_pin;
        }
        self.prev_pin = null;
        self.next_pin = null;
        self.active = false;

        var cur = self.head;
        self.head = null;
        while (cur) |node| {
            const next = node.pin_next;
            node.pin_next = null;
            node.pinned = false;
            node.release();
            cur = next;
        }
    }

    fn findMatching(allocator: Allocator) ?*ShapeCachePin {
        const state = getThreadShapeState();
        var cur: ?*ShapeCachePin = if (state.active_pin) |p| @ptrCast(@alignCast(p)) else null;
        while (cur) |pin| : (cur = pin.next_pin) {
            if (pin.alloc_ptr == allocator.ptr and pin.alloc_vtable == allocator.vtable) {
                return pin;
            }
        }
        return null;
    }
};

/// Dedicated backing allocator for every `Shape` node (and its `owned_key` / `props`).
///
/// `Shape`s are linked into the thread-local transition forest (`ShapeThreadState`)
/// and shared by every `ZObject` on the thread, so their memory must NEVER come from
/// a `ZObject.allocator`: a short-lived `ArenaAllocator` bulk-freed without calling
/// `obj.deinit()` would otherwise leave dangling `*Shape` pointers in the forest
/// (use-after-free on the next transition lookup). `smp_allocator` is thread-safe,
/// process-lifetime and invisible to `std.testing.allocator` leak accounting.
const shape_allocator: Allocator = std.heap.smp_allocator;

/// Type-independent hidden class (`Shape`) node in the thread-local transition forest.
/// Intrusive doubly-linked root/child transition buckets require 0 auxiliary hash-map
/// allocations and automatically unlink when `rc` drops to 0. Memory always comes from
/// `shape_allocator`, independent of the allocator backing any `ZObject`.
pub const Shape = struct {
    rc: usize,
    shape_id: u32,
    prop_count: u16,
    bucket_idx: u8,
    desc_bits: u8,
    has_non_writable: bool,
    all_default_data: bool,
    can_recycle: bool,
    pinned: bool = false,
    last_key_hash: u64,
    owned_key: []u8,
    props: []ShapeProp,
    parent: ?*Shape,
    sibling_prev: ?*Shape = null,
    sibling_next: ?*Shape = null,
    child_buckets: [CHILD_SHAPE_BUCKETS]?*Shape = @splat(null),
    pin_next: ?*Shape = null,

    pub inline fn retain(self: *Shape) void {
        self.rc += 1;
    }

    pub fn release(self: *Shape) void {
        var cur: ?*Shape = self;
        while (cur) |node| {
            std.debug.assert(node.rc > 0);
            node.rc -= 1;
            if (node.rc != 0) return;
            std.debug.assert(!node.pinned);
            node.unlinkFromLookup();
            const parent = node.parent;
            shape_allocator.free(node.props);
            shape_allocator.free(node.owned_key);
            shape_allocator.destroy(node);
            cur = parent;
        }
    }

    fn unlinkFromLookup(self: *Shape) void {
        if (self.parent) |p| {
            const head_ptr = &p.child_buckets[self.bucket_idx];
            if (self.sibling_prev) |prev| {
                prev.sibling_next = self.sibling_next;
            } else if (head_ptr.* == self) {
                head_ptr.* = self.sibling_next;
            }
            if (self.sibling_next) |next| {
                next.sibling_prev = self.sibling_prev;
            }
        } else {
            const state = getThreadShapeState();
            const head_ptr = &state.buckets[self.bucket_idx];
            if (self.sibling_prev) |prev| {
                prev.sibling_next = self.sibling_next;
            } else if (head_ptr.* == @as(?*anyopaque, self)) {
                head_ptr.* = if (self.sibling_next) |n| @ptrCast(n) else null;
            }
            if (self.sibling_next) |next| {
                next.sibling_prev = self.sibling_prev;
            }
        }
        self.sibling_prev = null;
        self.sibling_next = null;
    }

    inline fn rootBucketIdx(key_hash: u64, d_bits: u8) u8 {
        return @truncate((key_hash ^ (@as(u64, d_bits) *% 0x9E37_79B9)) & (ROOT_SHAPE_BUCKETS - 1));
    }

    inline fn childBucketIdx(key_hash: u64, d_bits: u8) u8 {
        return @truncate((key_hash ^ (@as(u64, d_bits) *% 0x517C_C1B7)) & (CHILD_SHAPE_BUCKETS - 1));
    }

    /// Returns a `+1` retained root `Shape` for a 1-property object `{ key: desc }`.
    /// `allocator` (the object's allocator) is only compared by identity to select a
    /// matching `ShapeCachePin`; it is never used to allocate or free the `Shape`.
    pub fn transitionRoot(
        allocator: Allocator,
        key: []const u8,
        raw_desc: property_mod.PropertyDescriptor,
    ) errors_mod.ZObjectError!*Shape {
        const clean_desc = normalizeFastDesc(raw_desc);
        const d_bits = descMask3(clean_desc);
        const k_hash = hashKey(key);
        const b_idx = rootBucketIdx(k_hash, d_bits);
        const state = getThreadShapeState();

        var cur: ?*Shape = if (state.buckets[b_idx]) |p| @ptrCast(@alignCast(p)) else null;
        while (cur) |s| : (cur = s.sibling_next) {
            if (s.last_key_hash == k_hash and
                s.desc_bits == d_bits and
                std.mem.eql(u8, s.owned_key, key))
            {
                s.retain();
                return s;
            }
        }

        const owned_key = try shape_allocator.dupe(u8, key);
        errdefer shape_allocator.free(owned_key);
        const props = try shape_allocator.alloc(ShapeProp, 1);
        errdefer shape_allocator.free(props);
        const node = try shape_allocator.create(Shape);

        const has_nw = !clean_desc.writable;
        const all_def = isDefaultDataDesc(clean_desc);
        props[0] = .{
            .key = owned_key,
            .key_hash = k_hash,
            .desc = clean_desc,
        };

        const old_head: ?*Shape = if (state.buckets[b_idx]) |p| @ptrCast(@alignCast(p)) else null;
        node.* = .{
            .rc = 1,
            .shape_id = nextFastShapeId(has_nw, !all_def),
            .prop_count = 1,
            .bucket_idx = b_idx,
            .desc_bits = d_bits,
            .has_non_writable = has_nw,
            .all_default_data = all_def,
            .can_recycle = all_def,
            .last_key_hash = k_hash,
            .owned_key = owned_key,
            .props = props,
            .parent = null,
            .sibling_prev = null,
            .sibling_next = old_head,
        };
        if (old_head) |h| h.sibling_prev = node;
        state.buckets[b_idx] = node;

        if (ShapeCachePin.findMatching(allocator)) |pin| {
            node.rc += 1;
            node.pinned = true;
            node.pin_next = pin.head;
            pin.head = node;
        }
        return node;
    }

    /// Returns a `+1` retained child `Shape` appending `(key, raw_desc)` after `self`.
    /// `allocator` (the object's allocator) is only compared by identity to select a
    /// matching `ShapeCachePin`; it is never used to allocate or free the `Shape`.
    pub fn transitionChild(
        self: *Shape,
        allocator: Allocator,
        key: []const u8,
        raw_desc: property_mod.PropertyDescriptor,
    ) errors_mod.ZObjectError!*Shape {
        const clean_desc = normalizeFastDesc(raw_desc);
        const d_bits = descMask3(clean_desc);
        const k_hash = hashKey(key);
        const b_idx = childBucketIdx(k_hash, d_bits);

        var cur = self.child_buckets[b_idx];
        while (cur) |s| : (cur = s.sibling_next) {
            if (s.last_key_hash == k_hash and
                s.desc_bits == d_bits and
                std.mem.eql(u8, s.owned_key, key))
            {
                s.retain();
                return s;
            }
        }

        const new_count: usize = @as(usize, self.prop_count) + 1;
        const owned_key = try shape_allocator.dupe(u8, key);
        errdefer shape_allocator.free(owned_key);
        const props = try shape_allocator.alloc(ShapeProp, new_count);
        errdefer shape_allocator.free(props);
        const node = try shape_allocator.create(Shape);

        @memcpy(props[0..self.prop_count], self.props);
        props[self.prop_count] = .{
            .key = owned_key,
            .key_hash = k_hash,
            .desc = clean_desc,
        };

        const has_nw = self.has_non_writable or !clean_desc.writable;
        const all_def = self.all_default_data and isDefaultDataDesc(clean_desc);
        const can_rec = all_def and new_count <= 8;

        self.retain();
        const old_head = self.child_buckets[b_idx];
        node.* = .{
            .rc = 1,
            .shape_id = nextFastShapeId(has_nw, !all_def),
            .prop_count = @intCast(new_count),
            .bucket_idx = b_idx,
            .desc_bits = d_bits,
            .has_non_writable = has_nw,
            .all_default_data = all_def,
            .can_recycle = can_rec,
            .last_key_hash = k_hash,
            .owned_key = owned_key,
            .props = props,
            .parent = self,
            .sibling_prev = null,
            .sibling_next = old_head,
        };
        if (old_head) |h| h.sibling_prev = node;
        self.child_buckets[b_idx] = node;

        if (ShapeCachePin.findMatching(allocator)) |pin| {
            node.rc += 1;
            node.pinned = true;
            node.pin_next = pin.head;
            pin.head = node;
        }
        return node;
    }

    pub fn ancestorAt(self: *Shape, target_count: u16) *Shape {
        std.debug.assert(target_count >= 1 and target_count <= self.prop_count);
        var cur: *Shape = self;
        while (cur.prop_count > target_count) {
            cur = cur.parent.?;
        }
        return cur;
    }

    pub inline fn findSlotPrefix(self: *const Shape, limit: usize, key: []const u8) ?usize {
        const items = self.props[0..limit];
        if (items.len == 0) return null;
        const k_hash = hashKey(key);
        for (items, 0..) |*p, idx| {
            if (p.key_hash == k_hash and p.key.len == key.len and (p.key.ptr == key.ptr or std.mem.eql(u8, p.key, key))) {
                return idx;
            }
        }
        return null;
    }
};

/// Optional opaque payload attached to a JSObject by C-ABI host plugins.
pub const NativeExternal = struct {
    ptr: ?*anyopaque = null,
    type_tag: u64 = 0,
    fin: ?*const fn (ctx: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void = null,
    fin_ctx: ?*anyopaque = null,
};

fn DictStorage(comptime T: type) type {
    return struct {
        map: std.array_hash_map.String(property_mod.Property(T)) = .empty,

        fn deinit(self: *@This(), allocator: Allocator) void {
            for (self.map.keys()) |k| {
                allocator.free(k);
            }
            self.map.deinit(allocator);
        }

        fn clearRetainingCapacity(self: *@This(), allocator: Allocator) void {
            for (self.map.keys()) |k| {
                allocator.free(k);
            }
            self.map.clearRetainingCapacity();
        }
    };
}

/// Generic ECMAScript-compatible Object implementation with Fast Shapes (inline 8 B slots)
/// and lazy Dictionary Mode fallback.
pub fn ZObject(comptime T: type) type {
    return struct {
        const Self = @This();
        const Dict = DictStorage(T);

        pub const INLINE_SLOTS_CAP: usize = 4;
        pub const MAX_FAST_SLOTS: usize = 64;
        pub const SLOT_STRIDE: usize = @sizeOf(T);
        pub const EMPTY_SHAPE_ID_CONST: u32 = EMPTY_SHAPE_ID;
        pub const DICT_SHAPE_BIT_CONST: u32 = DICT_SHAPE_BIT;
        pub const NON_WRITABLE_SHAPE_BIT_CONST: u32 = NON_WRITABLE_SHAPE_BIT;

        inline_slots: [INLINE_SLOTS_CAP]T = undefined,
        ext_slots: ?[*]T = null,
        shape_or_dict: ?*anyopaque = null,
        prototype: ?*Self = null,
        native_external: ?*NativeExternal = null,
        allocator: Allocator,
        shape_id: u32 = EMPTY_SHAPE_ID,
        cached_shape_id: u32 = 0,
        prop_count: u16 = 0,
        cached_len: u16 = 0,
        ext_cap: u8 = 0,
        is_frozen: bool = false,
        is_sealed: bool = false,
        is_extensible: bool = true,
        is_error_data: bool = false,
        is_dict: bool = false,

        pub const INLINE_SLOTS_OFFSET: usize = @offsetOf(Self, "inline_slots");
        pub const EXT_SLOTS_PTR_OFFSET: usize = @offsetOf(Self, "ext_slots");
        pub const SHAPE_OR_DICT_OFFSET: usize = @offsetOf(Self, "shape_or_dict");
        pub const PROTOTYPE_OFFSET: usize = @offsetOf(Self, "prototype");
        pub const SHAPE_ID_OFFSET: usize = @offsetOf(Self, "shape_id");
        pub const CACHED_SHAPE_ID_OFFSET: usize = @offsetOf(Self, "cached_shape_id");
        pub const PROP_COUNT_OFFSET: usize = @offsetOf(Self, "prop_count");
        pub const CACHED_LEN_OFFSET: usize = @offsetOf(Self, "cached_len");
        pub const IS_FROZEN_OFFSET: usize = @offsetOf(Self, "is_frozen");
        pub const IS_EXTENSIBLE_OFFSET: usize = @offsetOf(Self, "is_extensible");
        pub const IS_ERROR_DATA_OFFSET: usize = @offsetOf(Self, "is_error_data");

        /// View yielded by `OwnPropertiesIterator`.
        pub const OwnPropertyView = struct {
            key: []const u8,
            value: T,
            getter: ?T = null,
            setter: ?T = null,
            descriptor: property_mod.PropertyDescriptor,

            pub fn isAccessor(self: *const OwnPropertyView) bool {
                return self.getter != null or self.setter != null or self.descriptor.is_accessor;
            }
        };

        /// Iterates every stored `T` value slot (`value`, plus non-null `getter` and `setter`
        /// in Dictionary Mode) for GC marking/sweeping and refcount release.
        pub const OwnValuesIterator = struct {
            obj: *const Self,
            idx: usize = 0,
            phase: u8 = 0,

            pub fn next(self: *OwnValuesIterator) ?T {
                if (!self.obj.is_dict) {
                    const count: usize = self.obj.prop_count;
                    if (self.idx >= count) return null;
                    const v = self.obj.slotsConstPtr()[self.idx];
                    self.idx += 1;
                    return v;
                }
                const dict = self.obj.dictConstPtr();
                const vals = dict.map.values();
                while (self.idx < vals.len) {
                    const p = &vals[self.idx];
                    switch (self.phase) {
                        0 => {
                            self.phase = 1;
                            return p.value;
                        },
                        1 => {
                            self.phase = 2;
                            if (p.getter) |g| return g;
                        },
                        else => {
                            self.idx += 1;
                            self.phase = 0;
                            if (p.setter) |s| return s;
                        },
                    }
                }
                return null;
            }
        };

        /// Iterates own properties in insertion order across both Fast Mode and Dictionary Mode.
        pub const OwnPropertiesIterator = struct {
            obj: *const Self,
            idx: usize = 0,

            pub fn next(self: *OwnPropertiesIterator) ?OwnPropertyView {
                if (!self.obj.is_dict) {
                    const count: usize = self.obj.prop_count;
                    if (self.idx >= count) return null;
                    const shape = self.obj.fastShape().?;
                    const sp = &shape.props[self.idx];
                    const val = self.obj.slotsConstPtr()[self.idx];
                    self.idx += 1;
                    return .{
                        .key = sp.key,
                        .value = val,
                        .descriptor = self.obj.effectiveFastDesc(sp.desc),
                    };
                }
                const dict = self.obj.dictConstPtr();
                const ks = dict.map.keys();
                const vs = dict.map.values();
                if (self.idx >= ks.len) return null;
                const k = ks[self.idx];
                const p = &vs[self.idx];
                self.idx += 1;
                return .{
                    .key = k,
                    .value = p.value,
                    .getter = p.getter,
                    .setter = p.setter,
                    .descriptor = p.descriptor,
                };
            }
        };

        /// Initialize a new empty ZObject in Fast Mode (0 heap allocations).
        pub fn init(allocator: Allocator) Self {
            return .{
                .allocator = allocator,
                .prototype = null,
                .is_frozen = false,
                .is_sealed = false,
                .is_extensible = true,
                .is_error_data = false,
                .is_dict = false,
                .shape_id = EMPTY_SHAPE_ID,
                .cached_shape_id = 0,
                .prop_count = 0,
                .cached_len = 0,
                .ext_cap = 0,
            };
        }

        /// Precomputes a reusable `Shape` for `HostObjectTemplate` when all keys are unique
        /// and `keys_slice.len` is in `1..MAX_FAST_SLOTS`. Caller owns `+1` refcount via `shape.release()`.
        pub fn buildTemplateShape(allocator: Allocator, keys_slice: []const []const u8) errors_mod.ZObjectError!?*Shape {
            if (keys_slice.len == 0 or keys_slice.len > MAX_FAST_SLOTS) return null;
            for (keys_slice, 0..) |k, i| {
                for (keys_slice[0..i]) |prev| {
                    if (std.mem.eql(u8, prev, k)) return null;
                }
            }
            const default_desc = property_mod.PropertyDescriptor.dataDescriptor();
            var cur: ?*Shape = null;
            errdefer if (cur) |s| s.release();
            for (keys_slice) |k| {
                const next = if (cur) |parent|
                    try parent.transitionChild(allocator, k, default_desc)
                else
                    try Shape.transitionRoot(allocator, k, default_desc);
                if (cur) |parent| parent.release();
                cur = next;
            }
            return cur;
        }

        /// O(1) instantiation from a precomputed template `Shape`: 0 hashing, 0 transitions.
        pub fn initWithTemplateShape(
            allocator: Allocator,
            proto: ?*Self,
            shape: *Shape,
            vals: []const T,
        ) errors_mod.ZObjectError!Self {
            std.debug.assert(vals.len == shape.prop_count and vals.len <= MAX_FAST_SLOTS);
            var obj = Self.init(allocator);
            obj.prototype = proto;
            if (vals.len <= INLINE_SLOTS_CAP) {
                if (vals.len > 0) {
                    @memcpy(obj.inline_slots[0..vals.len], vals);
                }
            } else {
                const cap = nextExtCap(vals.len);
                const ext = try allocator.alloc(T, cap);
                @memcpy(ext[0..vals.len], vals);
                obj.ext_slots = ext.ptr;
                obj.ext_cap = @intCast(cap);
            }
            shape.retain();
            obj.shape_or_dict = shape;
            obj.prop_count = @intCast(vals.len);
            obj.shape_id = shape.shape_id;
            return obj;
        }

        pub inline fn isDictionaryMode(self: *const Self) bool {
            return self.is_dict;
        }

        pub inline fn isFastMode(self: *const Self) bool {
            return !self.is_dict;
        }

        pub inline fn fastShape(self: *const Self) ?*Shape {
            if (self.is_dict) return null;
            return if (self.shape_or_dict) |p| @ptrCast(@alignCast(p)) else null;
        }

        inline fn dictPtr(self: *Self) *Dict {
            std.debug.assert(self.is_dict);
            return @ptrCast(@alignCast(self.shape_or_dict.?));
        }

        inline fn dictConstPtr(self: *const Self) *const Dict {
            std.debug.assert(self.is_dict);
            return @ptrCast(@alignCast(self.shape_or_dict.?));
        }

        inline fn effectiveFastDesc(self: *const Self, d: property_mod.PropertyDescriptor) property_mod.PropertyDescriptor {
            var out = d;
            if (self.is_frozen) {
                out.writable = false;
                out.configurable = false;
            } else if (self.is_sealed) {
                out.configurable = false;
            }
            return out;
        }

        /// Contiguous slot array base pointer in Fast Mode (`ext_slots` if allocated, else `&inline_slots`).
        pub inline fn slotsPtr(self: *Self) [*]T {
            return if (self.ext_slots) |ext| ext else &self.inline_slots;
        }

        /// Const contiguous slot array base pointer in Fast Mode.
        pub inline fn slotsConstPtr(self: *const Self) [*]const T {
            return if (self.ext_slots) |ext| ext else &self.inline_slots;
        }

        pub inline fn fastSlotsSlice(self: *Self) []T {
            std.debug.assert(!self.is_dict);
            return self.slotsPtr()[0..self.prop_count];
        }

        pub inline fn fastSlotsConstSlice(self: *const Self) []const T {
            std.debug.assert(!self.is_dict);
            return self.slotsConstPtr()[0..self.prop_count];
        }

        pub inline fn getSlotPtr(self: *Self, slot_idx: usize) *T {
            std.debug.assert(!self.is_dict and slot_idx < @max(@as(usize, self.prop_count), @as(usize, self.cached_len)));
            return &self.slotsPtr()[slot_idx];
        }

        pub inline fn getSlotConstPtr(self: *const Self, slot_idx: usize) *const T {
            std.debug.assert(!self.is_dict and slot_idx < self.prop_count);
            return &self.slotsConstPtr()[slot_idx];
        }

        pub inline fn getSlotValue(self: *const Self, slot_idx: usize) T {
            std.debug.assert(!self.is_dict and slot_idx < self.prop_count);
            return self.slotsConstPtr()[slot_idx];
        }

        pub inline fn setAtSlot(self: *Self, slot_idx: usize, val: T) void {
            std.debug.assert(!self.is_dict);
            self.slotsPtr()[slot_idx] = val;
        }

        pub fn findFastSlot(self: *const Self, key: []const u8) ?usize {
            if (self.is_dict or self.prop_count == 0) return null;
            const shape = self.fastShape() orelse return null;
            return shape.findSlotPrefix(self.prop_count, key);
        }

        pub fn isFastSlotWritable(self: *const Self, slot_idx: usize) bool {
            if (self.is_dict or self.is_frozen or slot_idx >= self.prop_count) return false;
            const shape = self.fastShape() orelse return false;
            return shape.props[slot_idx].desc.writable;
        }

        pub fn getFastKey(self: *const Self, slot_idx: usize) []const u8 {
            std.debug.assert(!self.is_dict);
            const shape = self.fastShape().?;
            return shape.props[slot_idx].key;
        }

        pub fn ownValuesIterator(self: *const Self) OwnValuesIterator {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            return .{ .obj = self };
        }

        pub fn ownPropertiesIterator(self: *const Self) OwnPropertiesIterator {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            return .{ .obj = self };
        }

        inline fn nextExtCap(needed: usize) usize {
            var cap: usize = 8;
            while (cap < needed) cap *= 2;
            return @min(cap, MAX_FAST_SLOTS);
        }

        fn ensureFastSlotCapacity(self: *Self, needed: usize) errors_mod.ZObjectError!void {
            std.debug.assert(!self.is_dict and needed <= MAX_FAST_SLOTS);
            if (needed <= INLINE_SLOTS_CAP) return;
            if (needed <= self.ext_cap) return;
            const new_cap = nextExtCap(needed);
            const new_ext = try self.allocator.alloc(T, new_cap);
            if (self.ext_slots) |old_ext| {
                const active = @max(@as(usize, self.prop_count), @as(usize, self.cached_len));
                if (active > 0) @memcpy(new_ext[0..active], old_ext[0..active]);
                self.allocator.free(old_ext[0..self.ext_cap]);
            } else {
                const active = @min(@max(@as(usize, self.prop_count), @as(usize, self.cached_len)), INLINE_SLOTS_CAP);
                if (active > 0) @memcpy(new_ext[0..active], self.inline_slots[0..active]);
            }
            self.ext_slots = new_ext.ptr;
            self.ext_cap = @intCast(new_cap);
        }

        pub fn reserveCapacity(self: *Self, total_cap: usize) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_dict) {
                try self.dictPtr().map.ensureTotalCapacity(self.allocator, total_cap);
                return;
            }
            if (total_cap <= INLINE_SLOTS_CAP) return;
            if (total_cap <= MAX_FAST_SLOTS) {
                try self.ensureFastSlotCapacity(total_cap);
                return;
            }
            try self.ensureDictionaryMode();
            try self.dictPtr().map.ensureTotalCapacity(self.allocator, total_cap);
        }

        /// OOM-atomic conversion from Fast Mode to Dictionary Mode.
        pub fn ensureDictionaryMode(self: *Self) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_dict) return;

            const dict = try self.allocator.create(Dict);
            dict.* = .{};
            errdefer {
                dict.deinit(self.allocator);
                self.allocator.destroy(dict);
            }

            const count: usize = self.prop_count;
            if (count > 0) {
                try dict.map.ensureTotalCapacity(self.allocator, count);
                const shape = self.fastShape().?;
                const slots = self.slotsConstPtr();
                for (0..count) |i| {
                    const sp = &shape.props[i];
                    const key_copy = try self.allocator.dupe(u8, sp.key);
                    errdefer self.allocator.free(key_copy);
                    dict.map.putAssumeCapacityNoClobber(
                        key_copy,
                        property_mod.Property(T).initWithDescriptor(slots[i], self.effectiveFastDesc(sp.desc)),
                    );
                }
            }

            if (self.fastShape()) |shape| {
                shape.release();
            }
            if (self.ext_slots) |ext| {
                self.allocator.free(ext[0..self.ext_cap]);
                self.ext_slots = null;
                self.ext_cap = 0;
            }
            self.shape_or_dict = dict;
            self.prop_count = 0;
            self.is_dict = true;
            self.shape_id = nextGlobalShapeId();
        }

        fn appendFastProp(
            self: *Self,
            key: []const u8,
            value: T,
            raw_desc: property_mod.PropertyDescriptor,
        ) errors_mod.ZObjectError!void {
            std.debug.assert(!self.is_dict and self.cached_len == 0 and self.prop_count < MAX_FAST_SLOTS);
            const slot_idx: usize = self.prop_count;
            try self.ensureFastSlotCapacity(slot_idx + 1);
            const old_shape = self.fastShape();
            const new_shape = if (old_shape) |parent|
                try parent.transitionChild(self.allocator, key, raw_desc)
            else
                try Shape.transitionRoot(self.allocator, key, raw_desc);
            if (old_shape) |parent| parent.release();

            self.slotsPtr()[slot_idx] = value;
            self.shape_or_dict = new_shape;
            self.prop_count = @intCast(slot_idx + 1);
            self.shape_id = new_shape.shape_id;
        }

        /// Inserts or replaces an own default data property on a fresh/mutable object,
        /// returning the previous `T` value if an existing slot was overwritten.
        pub fn putOrReplaceData(self: *Self, key: []const u8, value: T) errors_mod.ZObjectError!?T {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (!self.is_dict) {
                if (self.findFastSlot(key)) |slot_idx| {
                    const ptr = &self.slotsPtr()[slot_idx];
                    const old = ptr.*;
                    ptr.* = value;
                    return old;
                }
                if (self.prop_count < MAX_FAST_SLOTS) {
                    try self.appendFastProp(key, value, property_mod.PropertyDescriptor.dataDescriptor());
                    return null;
                }
                try self.ensureDictionaryMode();
            }
            const dict = self.dictPtr();
            const gop = try dict.map.getOrPut(self.allocator, key);
            if (gop.found_existing) {
                const old = gop.value_ptr.value;
                gop.value_ptr.* = property_mod.Property(T).init(value);
                return old;
            }
            const key_copy = self.allocator.dupe(u8, key) catch |err| {
                dict.map.swapRemoveAt(gop.index);
                return err;
            };
            gop.key_ptr.* = key_copy;
            gop.value_ptr.* = property_mod.Property(T).init(value);
            self.shape_id = nextGlobalShapeId();
            return null;
        }

        /// Deinitialize and free all owned resources (`Shape` ref, `ext_slots`, `DictStorage`, `NativeExternal`).
        pub fn deinit(self: *Self) void {
            if (self.native_external) |ext| {
                if (ext.fin) |f| f(ext.fin_ctx, ext.ptr);
                self.allocator.destroy(ext);
                self.native_external = null;
            }
            if (self.is_dict) {
                const dict = self.dictPtr();
                dict.deinit(self.allocator);
                self.allocator.destroy(dict);
            } else {
                if (self.fastShape()) |shape| {
                    shape.release();
                }
                if (self.ext_slots) |ext| {
                    self.allocator.free(ext[0..self.ext_cap]);
                }
            }
            self.shape_or_dict = null;
            self.ext_slots = null;
            self.ext_cap = 0;
            self.prop_count = 0;
            self.cached_len = 0;
            self.cached_shape_id = 0;
            self.is_dict = false;
        }

        /// Clear all properties retaining slot capacity (up to 16) and resetting state flags to Fast Mode.
        pub fn clearRetainingCapacity(self: *Self) void {
            if (self.native_external) |ext| {
                if (ext.fin) |f| f(ext.fin_ctx, ext.ptr);
                self.allocator.destroy(ext);
                self.native_external = null;
            }
            if (self.is_dict) {
                const dict = self.dictPtr();
                dict.deinit(self.allocator);
                self.allocator.destroy(dict);
                self.is_dict = false;
                self.shape_or_dict = null;
            } else {
                if (self.fastShape()) |shape| {
                    shape.release();
                    self.shape_or_dict = null;
                }
                if (self.ext_cap > 16) {
                    if (self.ext_slots) |ext| {
                        self.allocator.free(ext[0..self.ext_cap]);
                        self.ext_slots = null;
                        self.ext_cap = 0;
                    }
                }
            }
            self.cached_shape_id = 0;
            self.cached_len = 0;
            self.prop_count = 0;
            self.prototype = null;
            self.shape_id = EMPTY_SHAPE_ID;
            self.is_frozen = false;
            self.is_sealed = false;
            self.is_extensible = true;
            self.is_error_data = false;
        }

        pub inline fn canPoolReuse(self: *const Self) bool {
            return !self.is_dict and !self.is_frozen and self.is_extensible and self.ext_cap <= 16 and self.native_external == null;
        }

        pub fn canPreserveShape(self: *const Self) bool {
            if (self.is_dict or self.cached_len != 0) return false;
            if (self.is_frozen or self.is_sealed or !self.is_extensible) return false;
            if (self.prop_count == 0 or self.prop_count > 8) return false;
            const shape = self.fastShape() orelse return false;
            return shape.can_recycle;
        }

        pub fn recyclePreserveShape(self: *Self) void {
            std.debug.assert(!self.is_dict and self.shape_or_dict != null);
            self.cached_shape_id = self.shape_id;
            self.cached_len = self.prop_count;
            self.prop_count = 0;
            self.shape_id = EMPTY_SHAPE_ID;
            self.prototype = null;
            self.is_frozen = false;
            self.is_sealed = false;
            self.is_extensible = true;
            self.is_error_data = false;
        }

        pub fn syncPartialRecycle(self: *Self) void {
            if (self.cached_len == 0) return;
            const active = self.prop_count;
            const full_len = self.cached_len;
            self.cached_len = 0;
            self.cached_shape_id = 0;
            if (self.is_dict) return;
            const cur_shape = self.fastShape() orelse {
                self.prop_count = 0;
                self.shape_id = EMPTY_SHAPE_ID;
                return;
            };
            if (active == 0) {
                cur_shape.release();
                self.shape_or_dict = null;
                self.shape_id = EMPTY_SHAPE_ID;
            } else if (active < full_len) {
                const anc = cur_shape.ancestorAt(active);
                anc.retain();
                cur_shape.release();
                self.shape_or_dict = anc;
                self.shape_id = anc.shape_id;
            } else {
                self.shape_id = cur_shape.shape_id;
            }
        }

        /// ECMA-262 CanonicalNumericIndexString / array-index test: no sign,
        /// no leading zeros (except "0" itself), value <= 2^32-2.
        fn arrayIndexValue(key: []const u8) ?u32 {
            if (key.len == 0) return null;
            if (key.len > 1 and key[0] == '0') return null;
            var value: u32 = 0;
            for (key) |c| {
                if (c < '0' or c > '9') return null;
                const digit: u32 = c - '0';
                if (value > (std.math.maxInt(u32) - digit) / 10) return null;
                value = value * 10 + digit;
            }
            if (value == std.math.maxInt(u32)) return null;
            return value;
        }

        inline fn keyOrderCategory(key: []const u8) u8 {
            if (arrayIndexValue(key) != null) return 0;
            if (key.len > 0 and key[0] == 0) return 2;
            return 1;
        }

        inline fn keyOrderLessThan(ka: []const u8, kb: []const u8) bool {
            const ca = keyOrderCategory(ka);
            const cb = keyOrderCategory(kb);
            if (ca != cb) return ca < cb;
            if (ca == 0) return arrayIndexValue(ka).? < arrayIndexValue(kb).?;
            return false;
        }

        /// Indices into own properties in ECMA-262 OrdinaryOwnPropertyKeys order:
        /// array-index keys ascending numerically first, then string keys in insertion order,
        /// then `\x00`-encoded symbol keys in insertion order.
        fn enumerationOrder(self: *const Self, allocator: Allocator) ![]usize {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (!self.is_dict) {
                const count: usize = self.prop_count;
                const idx = try allocator.alloc(usize, count);
                if (count == 0) return idx;
                for (idx, 0..) |*v, i| v.* = i;
                const shape = self.fastShape().?;
                const Ctx = struct {
                    props: []const ShapeProp,
                    pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                        return keyOrderLessThan(ctx.props[a].key, ctx.props[b].key);
                    }
                };
                std.mem.sort(usize, idx, Ctx{ .props = shape.props[0..count] }, Ctx.lessThan);
                return idx;
            }

            const ks = self.dictConstPtr().map.keys();
            const idx = try allocator.alloc(usize, ks.len);
            for (idx, 0..) |*v, i| v.* = i;
            const Ctx = struct {
                keys: [][]const u8,
                pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                    return keyOrderLessThan(ctx.keys[a], ctx.keys[b]);
                }
            };
            std.mem.sort(usize, idx, Ctx{ .keys = ks }, Ctx.lessThan);
            return idx;
        }

        // ===== Instance Methods =====

        /// Set property with validations in Fast Mode (up to 64 slots) or Dictionary Mode.
        pub fn set(self: *Self, key: []const u8, value: T) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_frozen) {
                return errors_mod.ZObjectError.ObjectIsFrozen;
            }

            if (!self.is_dict) {
                if (self.findFastSlot(key)) |slot_idx| {
                    const shape = self.fastShape().?;
                    if (!shape.props[slot_idx].desc.writable) {
                        return errors_mod.ZObjectError.PropertyNotWritable;
                    }
                    self.slotsPtr()[slot_idx] = value;
                    return;
                }
                if (!self.is_extensible) {
                    return errors_mod.ZObjectError.ObjectNotExtensible;
                }
                if (self.prop_count < MAX_FAST_SLOTS) {
                    try self.appendFastProp(key, value, property_mod.PropertyDescriptor.dataDescriptor());
                    return;
                }
                try self.ensureDictionaryMode();
            }

            const dict = self.dictPtr();
            if (!self.is_extensible) {
                const prop = dict.map.getPtr(key) orelse return errors_mod.ZObjectError.ObjectNotExtensible;
                const was_accessor = prop.isAccessor();
                if (!was_accessor and !prop.descriptor.writable) {
                    return errors_mod.ZObjectError.PropertyNotWritable;
                }
                prop.value = value;
                prop.getter = null;
                prop.setter = null;
                prop.descriptor.is_accessor = false;
                if (was_accessor) {
                    prop.descriptor.writable = true;
                    self.shape_id = nextGlobalShapeId();
                }
                return;
            }

            const gop = try dict.map.getOrPut(self.allocator, key);
            if (gop.found_existing) {
                const was_accessor = gop.value_ptr.isAccessor();
                if (!was_accessor and !gop.value_ptr.descriptor.writable) {
                    return errors_mod.ZObjectError.PropertyNotWritable;
                }
                gop.value_ptr.value = value;
                gop.value_ptr.getter = null;
                gop.value_ptr.setter = null;
                gop.value_ptr.descriptor.is_accessor = false;
                if (was_accessor) {
                    gop.value_ptr.descriptor.writable = true;
                    self.shape_id = nextGlobalShapeId();
                }
            } else {
                const key_copy = self.allocator.dupe(u8, key) catch |err| {
                    dict.map.swapRemoveAt(gop.index);
                    return err;
                };
                gop.key_ptr.* = key_copy;
                gop.value_ptr.* = property_mod.Property(T).init(value);
                self.shape_id = nextGlobalShapeId();
            }
        }

        /// Fast-path property set using an interned/borrowed key. In Fast Mode, keys live once
        /// in the shared `Shape` transition node, so `ZObject` makes 0 inner allocations for <= 4 props.
        pub fn setBorrowedKey(self: *Self, key: []const u8, value: T) errors_mod.ZObjectError!void {
            return self.set(key, value);
        }

        /// Fast-path property insertion for transition ICs (`set_prop_transition` & `setPropSlow`).
        pub fn putBorrowedTransition(
            self: *Self,
            key: []const u8,
            value: T,
            expected_slot: usize,
            next_shape: u32,
        ) errors_mod.ZObjectError!bool {
            if (self.is_dict or self.is_frozen or !self.is_extensible) {
                return false;
            }
            if (self.cached_len > 0) {
                if (expected_slot == self.prop_count and expected_slot < self.cached_len) {
                    const shape = self.fastShape().?;
                    const target_key = shape.props[expected_slot].key;
                    if (target_key.ptr == key.ptr or std.mem.eql(u8, target_key, key)) {
                        const next_count: u16 = @intCast(expected_slot + 1);
                        const expected_anc = shape.ancestorAt(next_count);
                        if (expected_anc.shape_id == next_shape) {
                            self.slotsPtr()[expected_slot] = value;
                            self.prop_count = next_count;
                            self.shape_id = next_shape;
                            if (next_count == self.cached_len) {
                                self.cached_len = 0;
                                self.cached_shape_id = 0;
                            }
                            return true;
                        }
                    }
                }
                self.syncPartialRecycle();
            }
            if (self.prop_count != expected_slot or expected_slot >= MAX_FAST_SLOTS) {
                return false;
            }
            const default_desc = property_mod.PropertyDescriptor.dataDescriptor();
            const old_shape = self.fastShape();
            const target_shape = if (old_shape) |parent|
                try parent.transitionChild(self.allocator, key, default_desc)
            else
                try Shape.transitionRoot(self.allocator, key, default_desc);
            if (target_shape.shape_id != next_shape) {
                target_shape.release();
                return false;
            }
            self.ensureFastSlotCapacity(expected_slot + 1) catch |err| {
                target_shape.release();
                return err;
            };
            if (old_shape) |parent| parent.release();
            self.slotsPtr()[expected_slot] = value;
            self.shape_or_dict = target_shape;
            self.prop_count = @intCast(expected_slot + 1);
            self.shape_id = next_shape;
            return true;
        }

        /// Defines (or merges) a JS accessor property, degrading to Dictionary Mode.
        pub fn defineAccessor(self: *Self, key: []const u8, getter: ?T, setter: ?T, empty_value: T) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_frozen) return errors_mod.ZObjectError.ObjectIsFrozen;
            if (!self.is_extensible and !self.hasOwnProperty(key)) {
                return errors_mod.ZObjectError.ObjectNotExtensible;
            }
            try self.ensureDictionaryMode();
            const dict = self.dictPtr();
            if (!self.is_extensible) {
                const prop = dict.map.getPtr(key) orelse return errors_mod.ZObjectError.ObjectNotExtensible;
                if (!prop.isAccessor()) prop.value = empty_value;
                if (getter) |g| prop.getter = g;
                if (setter) |s| prop.setter = s;
                prop.descriptor.is_accessor = true;
                prop.descriptor.writable = false;
                self.shape_id = nextGlobalShapeId();
                return;
            }
            const gop = try dict.map.getOrPut(self.allocator, key);
            if (gop.found_existing) {
                if (!gop.value_ptr.isAccessor()) gop.value_ptr.value = empty_value;
                if (getter) |g| gop.value_ptr.getter = g;
                if (setter) |s| gop.value_ptr.setter = s;
                gop.value_ptr.descriptor.is_accessor = true;
                gop.value_ptr.descriptor.writable = false;
                self.shape_id = nextGlobalShapeId();
                return;
            }
            const key_copy = self.allocator.dupe(u8, key) catch |err| {
                dict.map.swapRemoveAt(gop.index);
                return err;
            };
            gop.key_ptr.* = key_copy;
            var prop = property_mod.Property(T).init(empty_value);
            prop.getter = getter;
            prop.setter = setter;
            prop.descriptor.is_accessor = true;
            prop.descriptor.writable = false;
            gop.value_ptr.* = prop;
            self.shape_id = nextGlobalShapeId();
        }

        /// Own-property record by value, exposing accessor slots and descriptors across
        /// both Fast Mode and Dictionary Mode with zero allocations.
        pub fn getOwnRecord(self: *const Self, key: []const u8) ?property_mod.Property(T) {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (!self.is_dict) {
                const slot_idx = self.findFastSlot(key) orelse return null;
                const shape = self.fastShape().?;
                return .{
                    .value = self.slotsConstPtr()[slot_idx],
                    .getter = null,
                    .setter = null,
                    .descriptor = self.effectiveFastDesc(shape.props[slot_idx].desc),
                };
            }
            return self.dictConstPtr().map.get(key);
        }

        /// Mutable own-property record. If `key` does not exist on `self`, returns `null`
        /// WITHOUT degrading `self` to Dictionary Mode. If `key` exists, lazily converts
        /// to Dictionary Mode and bumps `shape_id` so inline descriptor merges invalidate ICs.
        pub fn getOwnRecordMut(self: *Self, key: []const u8) ?*property_mod.Property(T) {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (!self.is_dict) {
                if (self.findFastSlot(key) == null) return null;
                self.ensureDictionaryMode() catch return null;
            }
            if (self.dictPtr().map.getPtr(key)) |prop| {
                self.shape_id = nextGlobalShapeId();
                return prop;
            }
            return null;
        }

        /// Object [[Get]] - own properties first, then walks the prototype chain.
        pub fn get(self: *const Self, key: []const u8) ?T {
            return self.lookupInChain(key);
        }

        /// Own-property-only value lookup, no prototype chain walk.
        pub fn getOwn(self: *const Self, key: []const u8) ?T {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (!self.is_dict) {
                const slot_idx = self.findFastSlot(key) orelse return null;
                return self.slotsConstPtr()[slot_idx];
            }
            if (self.dictConstPtr().map.get(key)) |prop| {
                return prop.value;
            }
            return null;
        }

        /// Delete own property, preserving Fast Mode on LIFO deletion and degrading
        /// to Dictionary Mode (ordered removal) when deleting an interior property.
        pub fn delete(self: *Self, key: []const u8) errors_mod.ZObjectError!bool {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_frozen) {
                return errors_mod.ZObjectError.ObjectIsFrozen;
            }

            if (!self.is_dict) {
                const slot_idx = self.findFastSlot(key) orelse return false;
                const shape = self.fastShape().?;
                const eff_desc = self.effectiveFastDesc(shape.props[slot_idx].desc);
                if (!eff_desc.configurable) {
                    return errors_mod.ZObjectError.PropertyNotConfigurable;
                }
                if (slot_idx + 1 == self.prop_count) {
                    if (self.prop_count == 1) {
                        shape.release();
                        self.shape_or_dict = null;
                        self.prop_count = 0;
                        self.shape_id = EMPTY_SHAPE_ID;
                    } else {
                        const parent = shape.parent.?;
                        parent.retain();
                        shape.release();
                        self.shape_or_dict = parent;
                        self.prop_count -= 1;
                        self.shape_id = if (self.is_sealed) nextFastShapeId(parent.has_non_writable, true) else parent.shape_id;
                    }
                    return true;
                }
                try self.ensureDictionaryMode();
            }

            const dict = self.dictPtr();
            const entry = dict.map.getEntry(key) orelse return false;
            if (!entry.value_ptr.descriptor.configurable) {
                return errors_mod.ZObjectError.PropertyNotConfigurable;
            }
            if (dict.map.fetchOrderedRemove(key)) |removed| {
                self.allocator.free(removed.key);
                self.shape_id = nextGlobalShapeId();
                return true;
            }
            return false;
        }

        /// Check if property exists (own property only).
        pub fn hasOwnProperty(self: *const Self, key: []const u8) bool {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (!self.is_dict) {
                return self.findFastSlot(key) != null;
            }
            return self.dictConstPtr().map.contains(key);
        }

        /// Check if property exists (includes prototype chain).
        pub fn has(self: *const Self, key: []const u8) bool {
            if (self.hasOwnProperty(key)) return true;
            return self.hasInChain(key);
        }

        /// Get number of own properties.
        pub fn size(self: *const Self) usize {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (!self.is_dict) return self.prop_count;
            return self.dictConstPtr().map.count();
        }

        /// Clear all own properties if none are non-configurable.
        pub fn clear(self: *Self) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_frozen) {
                return errors_mod.ZObjectError.ObjectIsFrozen;
            }

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    if (self.is_sealed) return errors_mod.ZObjectError.PropertyNotConfigurable;
                    const shape = self.fastShape().?;
                    for (shape.props[0..self.prop_count]) |*sp| {
                        if (!sp.desc.configurable) {
                            return errors_mod.ZObjectError.PropertyNotConfigurable;
                        }
                    }
                    shape.release();
                    self.shape_or_dict = null;
                    self.prop_count = 0;
                }
                self.shape_id = EMPTY_SHAPE_ID;
                return;
            }

            const dict = self.dictPtr();
            for (dict.map.values()) |*p| {
                if (!p.descriptor.configurable) {
                    return errors_mod.ZObjectError.PropertyNotConfigurable;
                }
            }
            dict.clearRetainingCapacity(self.allocator);
            self.shape_id = nextGlobalShapeId();
        }

        /// Check if own property is enumerable.
        pub fn propertyIsEnumerable(self: *const Self, key: []const u8) bool {
            if (self.getOwnRecord(key)) |prop| {
                return prop.descriptor.enumerable;
            }
            return false;
        }

        pub fn toString(self: *const Self, allocator: Allocator) ![]u8 {
            _ = self;
            return try allocator.dupe(u8, "[object Object]");
        }

        pub fn toLocaleString(self: *const Self, allocator: Allocator) ![]u8 {
            return self.toString(allocator);
        }

        pub fn valueOf(self: *const Self) *const Self {
            return self;
        }

        pub fn hasOwn(self: *const Self, key: []const u8) bool {
            return self.hasOwnProperty(key);
        }

        pub fn is(comptime FT: type, a: FT, b: FT) bool {
            if (@typeInfo(FT) != .float) return a == b;
            if (std.math.isNan(a) and std.math.isNan(b)) return true;
            if (a == 0 and b == 0) return std.math.signbit(a) == std.math.signbit(b);
            return a == b;
        }

        pub fn isPrototypeOf(self: *const Self, other: *const Self) bool {
            var current = other.prototype;
            while (current) |proto| {
                if (proto == self) return true;
                current = proto.prototype;
            }
            return false;
        }

        // ===== Static / Enumeration Methods =====

        /// Object.keys() - Get array of enumerable property keys.
        pub fn keys(self: *const Self, allocator: Allocator) ![][]const u8 {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            var key_list: std.ArrayList([]const u8) = .empty;
            errdefer key_list.deinit(allocator);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable) {
                            try key_list.append(allocator, shape.props[i].key);
                        }
                    }
                }
            } else {
                const dict = self.dictConstPtr();
                const ks = dict.map.keys();
                const vs = dict.map.values();
                for (order) |i| {
                    if (vs[i].descriptor.enumerable) {
                        try key_list.append(allocator, ks[i]);
                    }
                }
            }
            return try key_list.toOwnedSlice(allocator);
        }

        /// Object.values() - Get array of enumerable property values in OrdinaryOwnPropertyKeys order.
        pub fn values(self: *const Self, allocator: Allocator) ![]T {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            var value_list: std.ArrayList(T) = .empty;
            errdefer value_list.deinit(allocator);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable) {
                            try value_list.append(allocator, slots[i]);
                        }
                    }
                }
            } else {
                const vs = self.dictConstPtr().map.values();
                for (order) |i| {
                    if (vs[i].descriptor.enumerable) {
                        try value_list.append(allocator, vs[i].value);
                    }
                }
            }
            return try value_list.toOwnedSlice(allocator);
        }

        pub const Entry = struct {
            key: []const u8,
            value: T,
        };

        pub const PropertyDefinition = struct {
            key: []const u8,
            value: T,
            descriptor: property_mod.PropertyDescriptor,
        };

        /// Object.entries() - Get array of [key, value] pairs in OrdinaryOwnPropertyKeys order.
        pub fn entries(self: *const Self, allocator: Allocator) ![]Entry {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            var entry_list: std.ArrayList(Entry) = .empty;
            errdefer entry_list.deinit(allocator);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable) {
                            try entry_list.append(allocator, .{
                                .key = shape.props[i].key,
                                .value = slots[i],
                            });
                        }
                    }
                }
            } else {
                const dict = self.dictConstPtr();
                const ks = dict.map.keys();
                const vs = dict.map.values();
                for (order) |i| {
                    if (vs[i].descriptor.enumerable) {
                        try entry_list.append(allocator, .{
                            .key = ks[i],
                            .value = vs[i].value,
                        });
                    }
                }
            }
            return try entry_list.toOwnedSlice(allocator);
        }

        /// Object.assign() - Copy enumerable own properties from sources.
        pub fn assign(target: *Self, sources: []const *const Self) errors_mod.ZObjectError!void {
            for (sources) |source| {
                if (target.is_frozen) {
                    return errors_mod.ZObjectError.ObjectIsFrozen;
                }
                const order = try source.enumerationOrder(target.allocator);
                defer target.allocator.free(order);

                if (!source.is_dict) {
                    if (source.prop_count > 0) {
                        const shape = source.fastShape().?;
                        const slots = source.slotsConstPtr();
                        for (order) |i| {
                            if (!shape.props[i].desc.enumerable) continue;
                            try target.set(shape.props[i].key, slots[i]);
                        }
                    }
                } else {
                    const dict = source.dictConstPtr();
                    const ks = dict.map.keys();
                    const vs = dict.map.values();
                    for (order) |i| {
                        if (!vs[i].descriptor.enumerable) continue;
                        try target.set(ks[i], vs[i].value);
                    }
                }
            }
        }

        pub fn create(allocator: Allocator, proto: ?*Self) Self {
            var obj = Self.init(allocator);
            obj.prototype = proto;
            return obj;
        }

        pub fn createWithProperties(allocator: Allocator, proto: ?*Self, props: []const PropertyDefinition) errors_mod.ZObjectError!Self {
            var obj = Self.create(allocator, proto);
            errdefer obj.deinit();
            try obj.defineProperties(props);
            return obj;
        }

        /// Object.freeze() - Freezes object in O(1) without heap allocation.
        pub fn freeze(self: *Self) void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            self.is_frozen = true;
            self.is_sealed = true;
            self.is_extensible = false;

            if (self.is_dict) {
                for (self.dictPtr().map.values()) |*prop| {
                    prop.descriptor.writable = false;
                    prop.descriptor.configurable = false;
                }
                self.shape_id = nextGlobalShapeId();
            } else {
                self.shape_id = nextFastShapeId(true, true);
            }
        }

        /// Object.seal() - Seals object in O(1) without heap allocation.
        pub fn seal(self: *Self) void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            self.is_sealed = true;
            self.is_extensible = false;

            if (self.is_dict) {
                for (self.dictPtr().map.values()) |*prop| {
                    prop.descriptor.configurable = false;
                }
                self.shape_id = nextGlobalShapeId();
            } else {
                const has_nw = if (self.fastShape()) |s| s.has_non_writable else false;
                self.shape_id = nextFastShapeId(has_nw, true);
            }
        }

        pub fn preventExtensions(self: *Self) void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            self.is_extensible = false;
        }

        pub fn isFrozen(self: *const Self) bool {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (!self.is_frozen) return false;
            if (!self.is_dict) return true;
            for (self.dictConstPtr().map.values()) |prop| {
                if (prop.descriptor.writable or prop.descriptor.configurable) {
                    return false;
                }
            }
            return true;
        }

        pub fn isSealed(self: *const Self) bool {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (!self.is_sealed or self.is_extensible) return false;
            if (!self.is_dict) return true;
            for (self.dictConstPtr().map.values()) |prop| {
                if (prop.descriptor.configurable) {
                    return false;
                }
            }
            return true;
        }

        pub fn isExtensible(self: *const Self) bool {
            return self.is_extensible;
        }

        /// Object.getOwnPropertyNames() - Get all own property keys in OrdinaryOwnPropertyKeys order.
        pub fn getOwnPropertyNames(self: *const Self, allocator: Allocator) ![][]const u8 {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            const name_list = try allocator.alloc([]const u8, order.len);
            errdefer allocator.free(name_list);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    for (order, 0..) |i, out_i| name_list[out_i] = shape.props[i].key;
                }
            } else {
                const ks = self.dictConstPtr().map.keys();
                for (order, 0..) |i, out_i| name_list[out_i] = ks[i];
            }
            return name_list;
        }

        pub fn fromEntries(allocator: Allocator, entry_list: []const Entry) errors_mod.ZObjectError!Self {
            var obj = Self.init(allocator);
            errdefer obj.deinit();
            for (entry_list) |entry| {
                try obj.set(entry.key, entry.value);
            }
            return obj;
        }

        // ===== Property Descriptor Methods =====

        pub fn defineProperty(
            self: *Self,
            key: []const u8,
            value: T,
            descriptor: property_mod.PropertyDescriptor,
        ) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            try descriptor.validate();

            if (!self.is_dict) {
                if (self.findFastSlot(key)) |slot_idx| {
                    const shape = self.fastShape().?;
                    const old = self.effectiveFastDesc(shape.props[slot_idx].desc);
                    if (!old.configurable) {
                        return errors_mod.ZObjectError.PropertyNotConfigurable;
                    }
                    if (!descriptor.is_accessor and
                        old.writable == descriptor.writable and
                        old.enumerable == descriptor.enumerable and
                        old.configurable == descriptor.configurable)
                    {
                        self.slotsPtr()[slot_idx] = value;
                        return;
                    }
                    try self.ensureDictionaryMode();
                } else {
                    if (!self.is_extensible) {
                        return errors_mod.ZObjectError.ObjectNotExtensible;
                    }
                    if (!descriptor.is_accessor and self.prop_count < MAX_FAST_SLOTS) {
                        try self.appendFastProp(key, value, descriptor);
                        return;
                    }
                    try self.ensureDictionaryMode();
                }
            }

            const dict = self.dictPtr();
            var clean_desc = descriptor;
            clean_desc.borrowed_key = false;

            if (self.is_extensible) {
                const gop = try dict.map.getOrPut(self.allocator, key);
                if (gop.found_existing) {
                    if (!gop.value_ptr.descriptor.configurable) {
                        return errors_mod.ZObjectError.PropertyNotConfigurable;
                    }
                    const old = gop.value_ptr.descriptor;
                    const desc_changed = old.writable != clean_desc.writable or
                        old.enumerable != clean_desc.enumerable or
                        old.configurable != clean_desc.configurable or
                        old.is_accessor != clean_desc.is_accessor or
                        gop.value_ptr.isAccessor() != clean_desc.is_accessor;
                    gop.value_ptr.value = value;
                    if (!clean_desc.is_accessor) {
                        gop.value_ptr.getter = null;
                        gop.value_ptr.setter = null;
                    }
                    gop.value_ptr.descriptor = clean_desc;
                    if (desc_changed) {
                        self.shape_id = nextGlobalShapeId();
                    }
                } else {
                    errdefer _ = dict.map.orderedRemove(key);
                    const key_copy = try self.allocator.dupe(u8, key);
                    gop.key_ptr.* = key_copy;
                    gop.value_ptr.* = property_mod.Property(T).initWithDescriptor(value, clean_desc);
                    self.shape_id = nextGlobalShapeId();
                }
            } else {
                const prop_ptr = dict.map.getPtr(key) orelse {
                    return errors_mod.ZObjectError.ObjectNotExtensible;
                };
                if (!prop_ptr.descriptor.configurable) {
                    return errors_mod.ZObjectError.PropertyNotConfigurable;
                }
                const old = prop_ptr.descriptor;
                const desc_changed = old.writable != clean_desc.writable or
                    old.enumerable != clean_desc.enumerable or
                    old.configurable != clean_desc.configurable or
                    old.is_accessor != clean_desc.is_accessor or
                    prop_ptr.isAccessor() != clean_desc.is_accessor;
                prop_ptr.value = value;
                if (!clean_desc.is_accessor) {
                    prop_ptr.getter = null;
                    prop_ptr.setter = null;
                }
                prop_ptr.descriptor = clean_desc;
                if (desc_changed) {
                    self.shape_id = nextGlobalShapeId();
                }
            }
        }

        pub fn defineProperties(
            self: *Self,
            props: []const PropertyDefinition,
        ) errors_mod.ZObjectError!void {
            for (props) |prop| {
                try self.defineProperty(prop.key, prop.value, prop.descriptor);
            }
        }

        pub fn getOwnPropertyDescriptor(
            self: *const Self,
            key: []const u8,
        ) ?PropertyDescriptor {
            if (self.getOwnRecord(key)) |prop| {
                return prop.descriptor;
            }
            return null;
        }

        pub fn getOwnPropertyDescriptors(
            self: *const Self,
            allocator: Allocator,
        ) !std.array_hash_map.String(property_mod.PropertyDescriptor) {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            var desc_map: std.array_hash_map.String(property_mod.PropertyDescriptor) = .empty;
            errdefer desc_map.deinit(allocator);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    for (order) |i| {
                        try desc_map.put(allocator, shape.props[i].key, self.effectiveFastDesc(shape.props[i].desc));
                    }
                }
            } else {
                const dict = self.dictConstPtr();
                const ks = dict.map.keys();
                const vs = dict.map.values();
                for (order) |i| {
                    try desc_map.put(allocator, ks[i], vs[i].descriptor);
                }
            }
            return desc_map;
        }

        pub fn updateDescriptor(
            self: *Self,
            key: []const u8,
            descriptor: property_mod.PropertyDescriptor,
        ) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (!self.is_dict) {
                const slot_idx = self.findFastSlot(key) orelse return errors_mod.ZObjectError.PropertyNotFound;
                const shape = self.fastShape().?;
                const eff = self.effectiveFastDesc(shape.props[slot_idx].desc);
                if (!eff.configurable) {
                    return errors_mod.ZObjectError.PropertyNotConfigurable;
                }
                try descriptor.validate();
                try self.ensureDictionaryMode();
            }

            const prop_ptr = self.dictPtr().map.getPtr(key) orelse {
                return errors_mod.ZObjectError.PropertyNotFound;
            };
            if (!prop_ptr.descriptor.configurable) {
                return errors_mod.ZObjectError.PropertyNotConfigurable;
            }
            try descriptor.validate();
            var clean_desc = descriptor;
            clean_desc.borrowed_key = false;
            prop_ptr.descriptor = clean_desc;
            self.shape_id = nextGlobalShapeId();
        }

        // ===== Prototype Chain Methods =====

        pub fn setPrototype(self: *Self, proto: ?*Self) errors_mod.ZObjectError!void {
            if (proto) |p| {
                if (p == self) return errors_mod.ZObjectError.PrototypeCycle;
                var current = p.prototype;
                while (current) |curr| {
                    if (curr == self) return errors_mod.ZObjectError.PrototypeCycle;
                    current = curr.prototype;
                }
            }
            if (!self.is_extensible and self.prototype != proto) {
                return errors_mod.ZObjectError.ObjectNotExtensible;
            }
            self.prototype = proto;
        }

        pub fn getPrototype(self: *const Self) ?*Self {
            return self.prototype;
        }

        pub fn lookupInChain(self: *const Self, key: []const u8) ?T {
            var current: ?*const Self = self;
            while (current) |obj| {
                if (obj.getOwn(key)) |val| return val;
                current = obj.prototype;
            }
            return null;
        }

        pub fn hasInChain(self: *const Self, key: []const u8) bool {
            var current = self.prototype;
            while (current) |proto| {
                if (proto.hasOwnProperty(key)) return true;
                current = proto.prototype;
            }
            return false;
        }

        pub fn getAllPropertiesInChain(
            self: *const Self,
            allocator: Allocator,
        ) ![][]const u8 {
            var prop_set = std.StringHashMap(void).init(allocator);
            defer prop_set.deinit();

            var current: ?*const Self = self;
            while (current) |obj| : (current = obj.prototype) {
                var pit = obj.ownPropertiesIterator();
                while (pit.next()) |prop| {
                    try prop_set.put(prop.key, {});
                }
            }

            var prop_list: std.ArrayList([]const u8) = .empty;
            errdefer prop_list.deinit(allocator);

            var set_it = prop_set.keyIterator();
            while (set_it.next()) |key| {
                try prop_list.append(allocator, key.*);
            }
            return try prop_list.toOwnedSlice(allocator);
        }

        // ===== Iteration Methods =====

        pub fn forEach(
            self: *const Self,
            context: anytype,
            comptime callback: fn (@TypeOf(context), []const u8, T) void,
        ) void {
            const order = self.enumerationOrder(self.allocator) catch return;
            defer self.allocator.free(order);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable) {
                            callback(context, shape.props[i].key, slots[i]);
                        }
                    }
                }
                return;
            }
            const dict = self.dictConstPtr();
            const ks = dict.map.keys();
            const vs = dict.map.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    callback(context, ks[i], vs[i].value);
                }
            }
        }

        pub fn map(
            self: *const Self,
            comptime U: type,
            context: anytype,
            comptime callback: fn (@TypeOf(context), []const u8, T) U,
        ) !ZObject(U) {
            var result = ZObject(U).init(self.allocator);
            errdefer result.deinit();

            const order = try self.enumerationOrder(self.allocator);
            defer self.allocator.free(order);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable) {
                            const new_value = callback(context, shape.props[i].key, slots[i]);
                            try result.set(shape.props[i].key, new_value);
                        }
                    }
                }
                return result;
            }
            const dict = self.dictConstPtr();
            const ks = dict.map.keys();
            const vs = dict.map.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    const new_value = callback(context, ks[i], vs[i].value);
                    try result.set(ks[i], new_value);
                }
            }
            return result;
        }

        pub fn filter(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) !Self {
            var result = Self.init(self.allocator);
            errdefer result.deinit();

            const order = try self.enumerationOrder(self.allocator);
            defer self.allocator.free(order);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable and predicate(context, shape.props[i].key, slots[i])) {
                            try result.set(shape.props[i].key, slots[i]);
                        }
                    }
                }
                return result;
            }
            const dict = self.dictConstPtr();
            const ks = dict.map.keys();
            const vs = dict.map.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable and predicate(context, ks[i], vs[i].value)) {
                    try result.set(ks[i], vs[i].value);
                }
            }
            return result;
        }

        pub fn reduce(
            self: *const Self,
            comptime U: type,
            initial: U,
            context: anytype,
            comptime callback: fn (@TypeOf(context), U, []const u8, T) U,
        ) U {
            var accumulator = initial;
            const order = self.enumerationOrder(self.allocator) catch return accumulator;
            defer self.allocator.free(order);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable) {
                            accumulator = callback(context, accumulator, shape.props[i].key, slots[i]);
                        }
                    }
                }
                return accumulator;
            }
            const dict = self.dictConstPtr();
            const ks = dict.map.keys();
            const vs = dict.map.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    accumulator = callback(context, accumulator, ks[i], vs[i].value);
                }
            }
            return accumulator;
        }

        pub fn some(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) bool {
            const order = self.enumerationOrder(self.allocator) catch return false;
            defer self.allocator.free(order);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable and predicate(context, shape.props[i].key, slots[i])) {
                            return true;
                        }
                    }
                }
                return false;
            }
            const dict = self.dictConstPtr();
            const ks = dict.map.keys();
            const vs = dict.map.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable and predicate(context, ks[i], vs[i].value)) {
                    return true;
                }
            }
            return false;
        }

        pub fn every(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) bool {
            const order = self.enumerationOrder(self.allocator) catch return true;
            defer self.allocator.free(order);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable and !predicate(context, shape.props[i].key, slots[i])) {
                            return false;
                        }
                    }
                }
                return true;
            }
            const dict = self.dictConstPtr();
            const ks = dict.map.keys();
            const vs = dict.map.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable and !predicate(context, ks[i], vs[i].value)) {
                    return false;
                }
            }
            return true;
        }

        pub fn find(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) ?struct { key: []const u8, value: T } {
            const order = self.enumerationOrder(self.allocator) catch return null;
            defer self.allocator.free(order);

            if (!self.is_dict) {
                if (self.prop_count > 0) {
                    const shape = self.fastShape().?;
                    const slots = self.slotsConstPtr();
                    for (order) |i| {
                        if (shape.props[i].desc.enumerable and predicate(context, shape.props[i].key, slots[i])) {
                            return .{ .key = shape.props[i].key, .value = slots[i] };
                        }
                    }
                }
                return null;
            }
            const dict = self.dictConstPtr();
            const ks = dict.map.keys();
            const vs = dict.map.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable and predicate(context, ks[i], vs[i].value)) {
                    return .{ .key = ks[i], .value = vs[i].value };
                }
            }
            return null;
        }

        // ===== Validation =====

        pub fn validate(self: *const Self) errors_mod.ZObjectError!void {
            if (self.is_frozen and !self.is_sealed) {
                return errors_mod.ZObjectError.InvalidState;
            }
            if (self.is_sealed and self.is_extensible) {
                return errors_mod.ZObjectError.InvalidState;
            }
            var pit = self.ownPropertiesIterator();
            while (pit.next()) |prop| {
                try prop.descriptor.validate();
            }
        }
    };
}

// Re-export commonly used types for external use
pub const PropertyDescriptor = @import("property.zig").PropertyDescriptor;
pub const Property = @import("property.zig").Property;
pub const ZObjectError = @import("errors.zig").ZObjectError;
pub const ErrorContext = @import("errors.zig").ErrorContext;

comptime {
    std.debug.assert(@sizeOf(ZObject(u64)) == 104);
}

test "basic ZObject usage" {
    const testing = std.testing;

    var obj = ZObject(i32).init(testing.allocator);
    defer obj.deinit();

    try obj.set("age", 25);
    try testing.expectEqual(@as(?i32, 25), obj.get("age"));
}

test "compact ZObject(u64) layout is 104B with 4 inline 8B slots and zero inner allocs" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 104), @sizeOf(ZObject(u64)));
    try testing.expectEqual(@as(usize, 0), ZObject(u64).INLINE_SLOTS_OFFSET);
    try testing.expectEqual(@as(usize, 32), ZObject(u64).EXT_SLOTS_PTR_OFFSET);

    var fa = std.testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = fa.allocator();

    var pin: ShapeCachePin = .{};
    pin.activate(alloc);
    defer pin.deactivateAndRelease();

    // Warm up shape transitions once under pin.
    {
        var warm = ZObject(u64).init(alloc);
        defer warm.deinit();
        try warm.set("a", 1);
        try warm.set("b", 2);
        try warm.set("c", 3);
        try warm.set("d", 4);
    }

    // Second object of same 4-prop shape must perform ZERO heap allocations inside ZObject.
    var obj = ZObject(u64).init(alloc);
    defer obj.deinit();
    const allocs_before = fa.alloc_index;
    fa.fail_index = allocs_before;

    try obj.set("a", 10);
    try obj.set("b", 20);
    try obj.set("c", 30);
    try obj.set("d", 40);
    fa.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(allocs_before, fa.alloc_index);
    try testing.expect(obj.isFastMode());
    try testing.expect(obj.ext_slots == null);
    try testing.expectEqual(@as(u8, 0), obj.ext_cap);
    try testing.expectEqual(@as(u16, 4), obj.prop_count);
    try testing.expectEqual(@as(u64, 10), obj.getSlotValue(0));
    try testing.expectEqual(@as(u64, 40), obj.getSlotValue(3));
    try testing.expect(!obj.is_error_data);
    obj.is_error_data = true;
    try testing.expect(obj.is_error_data);
}

test "Fast Shape ext_slots growth (5..64) and Dictionary Mode fallback (> 64 and middle delete)" {
    const testing = std.testing;
    var obj = ZObject(u64).init(testing.allocator);
    defer obj.deinit();

    var key_buf: [16]u8 = undefined;
    for (0..64) |i| {
        const k = try std.fmt.bufPrint(&key_buf, "p{d}", .{i});
        try obj.set(k, @intCast(i * 10));
    }
    try testing.expect(obj.isFastMode());
    try testing.expect((obj.shape_id & DICT_SHAPE_BIT) == 0);
    try testing.expect(obj.ext_slots != null);
    try testing.expectEqual(@as(u16, 64), obj.prop_count);
    try testing.expectEqual(@as(?u64, 630), obj.get("p63"));

    // LIFO delete keeps Fast Mode!
    try testing.expect(try obj.delete("p63"));
    try testing.expect(obj.isFastMode());
    try testing.expectEqual(@as(u16, 63), obj.prop_count);
    try obj.set("p63", 6300);
    try testing.expect(obj.isFastMode());
    try testing.expectEqual(@as(?u64, 6300), obj.get("p63"));

    // 65th property automatically transitions to Dictionary Mode (bit 31 = 1).
    try obj.set("p64", 640);
    try testing.expect(obj.isDictionaryMode());
    try testing.expect((obj.shape_id & DICT_SHAPE_BIT) != 0);
    try testing.expectEqual(@as(usize, 65), obj.size());
    try testing.expectEqual(@as(?u64, 0), obj.get("p0"));
    try testing.expectEqual(@as(?u64, 6300), obj.get("p63"));
    try testing.expectEqual(@as(?u64, 640), obj.get("p64"));
}

test "buildTemplateShape and initWithTemplateShape O(1) instantiation" {
    const testing = std.testing;
    const tmpl_keys = [_][]const u8{ "id", "code", "amount", "active" };
    const shape = (try ZObject(u64).buildTemplateShape(testing.allocator, &tmpl_keys)).?;
    defer shape.release();

    var obj = try ZObject(u64).initWithTemplateShape(testing.allocator, null, shape, &.{ 7, 101, 500, 1 });
    defer obj.deinit();

    try testing.expect(obj.isFastMode());
    try testing.expect(obj.ext_slots == null);
    try testing.expectEqual(shape.shape_id, obj.shape_id);
    try testing.expectEqual(@as(?u64, 7), obj.get("id"));
    try testing.expectEqual(@as(?u64, 101), obj.get("code"));
    try testing.expectEqual(@as(?u64, 500), obj.get("amount"));
    try testing.expectEqual(@as(?u64, 1), obj.get("active"));

    // Duplicate template keys return null so caller falls back cleanly.
    const dup_keys = [_][]const u8{ "a", "b", "a" };
    try testing.expect((try ZObject(u64).buildTemplateShape(testing.allocator, &dup_keys)) == null);
}

test "OrdinaryOwnPropertyKeys order across numeric indices, strings, and encoded symbols" {
    const testing = std.testing;
    var obj = ZObject(i32).init(testing.allocator);
    defer obj.deinit();

    try obj.set("b", 1);
    try obj.set("10", 2);
    try obj.set("\x00sym:iter", 3);
    try obj.set("2", 4);
    try obj.set("a", 5);
    try obj.set("0", 6);

    const names_fast = try obj.getOwnPropertyNames(testing.allocator);
    defer testing.allocator.free(names_fast);
    try testing.expectEqual(@as(usize, 6), names_fast.len);
    try testing.expectEqualStrings("0", names_fast[0]);
    try testing.expectEqualStrings("2", names_fast[1]);
    try testing.expectEqualStrings("10", names_fast[2]);
    try testing.expectEqualStrings("b", names_fast[3]);
    try testing.expectEqualStrings("a", names_fast[4]);
    try testing.expectEqualStrings("\x00sym:iter", names_fast[5]);

    // Interior delete transitions to Dictionary Mode and preserves surviving order.
    try testing.expect(try obj.delete("2"));
    try testing.expect(obj.isDictionaryMode());
    const names_dict = try obj.getOwnPropertyNames(testing.allocator);
    defer testing.allocator.free(names_dict);
    try testing.expectEqual(@as(usize, 5), names_dict.len);
    try testing.expectEqualStrings("0", names_dict[0]);
    try testing.expectEqualStrings("10", names_dict[1]);
    try testing.expectEqualStrings("b", names_dict[2]);
    try testing.expectEqualStrings("a", names_dict[3]);
    try testing.expectEqualStrings("\x00sym:iter", names_dict[4]);
}

test "recyclePreserveShape and putBorrowedTransition" {
    var obj = ZObject(i32).init(std.testing.allocator);
    defer obj.deinit();

    try obj.setBorrowedKey("x", 10);
    const s1 = obj.shape_id;
    try obj.setBorrowedKey("y", 20);
    const s2 = obj.shape_id;
    try obj.setBorrowedKey("z", 30);
    const s3 = obj.shape_id;
    try std.testing.expect(obj.canPreserveShape());

    obj.recyclePreserveShape();
    try std.testing.expectEqual(@as(u16, 3), obj.cached_len);
    try std.testing.expectEqual(@as(u16, 0), obj.prop_count);
    try std.testing.expectEqual(@as(u32, 1), obj.shape_id);

    const hit1 = try obj.putBorrowedTransition("x", 100, 0, s1);
    try std.testing.expect(hit1);
    try std.testing.expectEqual(@as(u16, 1), obj.prop_count);

    const hit2 = try obj.putBorrowedTransition("y", 200, 1, s2);
    try std.testing.expect(hit2);
    try std.testing.expectEqual(@as(u16, 2), obj.prop_count);

    const hit3 = try obj.putBorrowedTransition("z", 300, 2, s3);
    try std.testing.expect(hit3);
    try std.testing.expectEqual(@as(u16, 0), obj.cached_len);
    try std.testing.expectEqual(@as(u16, 3), obj.prop_count);

    try std.testing.expectEqual(@as(?i32, 100), obj.get("x"));
    try std.testing.expectEqual(@as(?i32, 200), obj.get("y"));
    try std.testing.expectEqual(@as(?i32, 300), obj.get("z"));
}

test "recyclePreserveShape partial sync on early read" {
    var obj = ZObject(i32).init(std.testing.allocator);
    defer obj.deinit();

    try obj.setBorrowedKey("x", 10);
    const s1 = obj.shape_id;
    try obj.setBorrowedKey("y", 20);
    try obj.setBorrowedKey("z", 30);

    obj.recyclePreserveShape();
    _ = try obj.putBorrowedTransition("x", 100, 0, s1);
    const ks = try obj.keys(std.testing.allocator);
    defer std.testing.allocator.free(ks);
    try std.testing.expectEqual(@as(usize, 1), ks.len);
    try std.testing.expectEqualStrings("x", ks[0]);
    try std.testing.expectEqual(@as(?i32, null), obj.get("y"));
}

test "Shape forest survives an ephemeral ArenaAllocator bulk-freed without obj.deinit (no UAF)" {
    const testing = std.testing;
    var arena_shape_id: u32 = 0;
    {
        // page_allocator-backed arena: arena.deinit() really munmaps its pages.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        var obj = ZObject(i32).init(arena.allocator());
        try obj.set("readFile", 1);
        try obj.set("writeFile", 2);
        try obj.set("args", 3);
        // 5+ props force ext_slots out of the arena as well.
        try obj.set("exists", 4);
        try obj.set("which", 5);
        arena_shape_id = obj.shape_id;
        try testing.expect(obj.isFastMode());
        // Standard arena idiom: bulk free WITHOUT obj.deinit().
        arena.deinit();
    }

    var obj2 = ZObject(i32).init(testing.allocator);
    defer obj2.deinit();
    try obj2.set("readFile", 10);
    try obj2.set("writeFile", 20);
    try obj2.set("args", 30);
    try obj2.set("exists", 40);
    try obj2.set("which", 50);
    try testing.expect(obj2.isFastMode());
    // Shapes are shared across allocators on the same thread.
    try testing.expectEqual(arena_shape_id, obj2.shape_id);
    try testing.expectEqual(@as(?i32, 10), obj2.get("readFile"));
    try testing.expectEqual(@as(?i32, 20), obj2.get("writeFile"));
    try testing.expectEqual(@as(?i32, 30), obj2.get("args"));
    try testing.expectEqual(@as(?i32, 50), obj2.get("which"));

    // A brand-new root key after the arena is gone must also work.
    var obj3 = ZObject(i32).init(testing.allocator);
    defer obj3.deinit();
    try obj3.set("readFile", 7);
    try obj3.set("freshKey", 8);
    try testing.expectEqual(@as(?i32, 8), obj3.get("freshKey"));
}
