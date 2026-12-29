//! Generic objects with owned string keys, property descriptors and prototype lookup.
//! Values and prototypes are borrowed: the caller manages their lifetime.
//! Enumeration follows ECMAScript array-index order, then string insertion order.
const std = @import("std");
const Allocator = std.mem.Allocator;
const property_mod = @import("property.zig");
const errors_mod = @import("errors.zig");
const zobject_options = @import("zobject_options");

const use_external_shape_counter = zobject_options.external_shape_counter;
extern fn zobject_next_shape_id() callconv(.c) u32;

const LocalShapeCounter = struct {
    var value = std.atomic.Value(u32).init(2);
};

/// Returns a globally unique, monotonically increasing non-structural shape ID (bit 31 = 1).
/// Shape ID 1 is reserved for freshly initialized empty objects.
/// When built with `-Dexternal-shape-counter=true`, delegates to the host-exported
/// `extern fn zobject_next_shape_id() callconv(.c) u32`.
pub fn nextGlobalShapeId() u32 {
    if (comptime use_external_shape_counter) {
        return zobject_next_shape_id();
    }
    const id = LocalShapeCounter.value.fetchAdd(1, .monotonic);
    return 0x8000_0000 | (id & 0x7FFF_FFFF);
}

fn mixStructuralShape(prev_shape: u32, key: []const u8, slot_idx: usize, flags: u8) u32 {
    if ((prev_shape & 0x8000_0000) != 0) return nextGlobalShapeId();
    const seed = @as(u64, prev_shape) ^ ((@as(u64, slot_idx) << 8) | flags);
    const h = std.hash.Wyhash.hash(seed, key);
    const folded: u32 = @truncate(h ^ (h >> 32));
    const clean = folded & 0x7FFF_FFFF;
    return if (clean <= 1) clean | 2 else clean;
}

/// Optional opaque payload attached to a JSObject by C-ABI host plugins.
pub const NativeExternal = struct {
    ptr: ?*anyopaque = null,
    type_tag: u64 = 0,
    fin: ?*const fn (ctx: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void = null,
    fin_ctx: ?*anyopaque = null,
};

/// Generic ECMAScript-compatible Object implementation
pub fn ZObject(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Map of properties (string -> Property). Array-backed (not a plain
        /// hashmap) so that iteration order is insertion order, matching
        /// ECMA-262 OrdinaryOwnPropertyKeys — see enumerationOrder() for the
        /// additional array-index-keys-first partitioning applied on top.
        properties: std.array_hash_map.String(property_mod.Property(T)),

        /// Prototype chain (can be null)
        prototype: ?*Self,

        /// Allocator for memory management
        allocator: Allocator,

        /// Object state flags
        is_frozen: bool,
        is_sealed: bool,
        is_extensible: bool,
        is_error_data: bool = false,
        shape_id: u32,
        cached_shape_id: u32 = 0,
        cached_len: u16 = 0,
        active_len: u16 = 0,
        native_external: ?*NativeExternal = null,

        /// Initialize a new ZObject
        pub fn init(allocator: Allocator) Self {
            return .{
                .properties = .empty,
                .prototype = null,
                .allocator = allocator,
                .is_frozen = false,
                .is_sealed = false,
                .is_extensible = true,
                .is_error_data = false,
                .shape_id = 1,
                .cached_shape_id = 0,
                .cached_len = 0,
                .active_len = 0,
            };
        }

        /// Deinitialize and free all resources
        pub fn deinit(self: *Self) void {
            if (self.native_external) |ext| {
                if (ext.fin) |f| f(ext.fin_ctx, ext.ptr);
                self.allocator.destroy(ext);
                self.native_external = null;
            }
            if (self.cached_len > 0) self.syncPartialRecycle();
            // Free all owned keys (borrowed keys live in external intern pool)
            var it = self.properties.iterator();
            while (it.next()) |entry| {
                if (!entry.value_ptr.descriptor.borrowed_key) {
                    self.allocator.free(entry.key_ptr.*);
                }
            }
            self.properties.deinit(self.allocator);
        }

        /// Clear all properties retaining capacity and resetting state flags.
        pub fn clearRetainingCapacity(self: *Self) void {
            if (self.native_external) |ext| {
                if (ext.fin) |f| f(ext.fin_ctx, ext.ptr);
                self.allocator.destroy(ext);
                self.native_external = null;
            }
            self.cached_shape_id = 0;
            self.cached_len = 0;
            self.active_len = 0;
            var it = self.properties.iterator();
            while (it.next()) |entry| {
                if (!entry.value_ptr.descriptor.borrowed_key) {
                    self.allocator.free(entry.key_ptr.*);
                }
            }
            self.properties.clearRetainingCapacity();
            self.prototype = null;
            self.shape_id = 1;
            self.is_frozen = false;
            self.is_sealed = false;
            self.is_extensible = true;
            self.is_error_data = false;
        }

        pub fn canPreserveShape(self: *const Self) bool {
            if (self.properties.count() == 0 or self.properties.count() > 8) return false;
            if (self.is_frozen or !self.is_extensible) return false;
            for (self.properties.entries.items(.value)) |rec| {
                if (!rec.descriptor.borrowed_key or rec.isAccessor()) return false;
                if (!rec.descriptor.writable or !rec.descriptor.enumerable or !rec.descriptor.configurable) return false;
            }
            return true;
        }

        pub fn recyclePreserveShape(self: *Self) void {
            self.cached_shape_id = self.shape_id;
            self.cached_len = @intCast(self.properties.count());
            self.active_len = 0;
            self.shape_id = 1;
            self.prototype = null;
            self.is_frozen = false;
            self.is_sealed = false;
            self.is_extensible = true;
            self.is_error_data = false;
        }

        pub fn syncPartialRecycle(self: *Self) void {
            if (self.cached_len == 0) return;
            const active = self.active_len;
            self.cached_len = 0;
            self.cached_shape_id = 0;
            self.active_len = 0;
            if (active == 0) {
                self.properties.clearRetainingCapacity();
            } else {
                var saved_keys: [8][]const u8 = undefined;
                var saved_vals: [8]property_mod.Property(T) = undefined;
                for (0..active) |i| {
                    saved_keys[i] = self.properties.keys()[i];
                    saved_vals[i] = self.properties.values()[i];
                }
                self.properties.clearRetainingCapacity();
                for (0..active) |i| {
                    self.properties.putNoClobber(self.allocator, saved_keys[i], saved_vals[i]) catch unreachable;
                }
            }
        }

        /// ECMA-262 CanonicalNumericIndexString / array-index test: no sign,
        /// no leading zeros (except "0" itself), value <= 2^32-2 (2^32-1 is
        /// reserved by spec as an "invalid index" sentinel).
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

        /// Indices into self.properties.keys()/.values() in the enumeration
        /// order required by OrdinaryOwnPropertyKeys: array-index keys
        /// ascending numerically first, then the rest in their relative
        /// (insertion) order. Caller owns the returned slice.
        fn enumerationOrder(self: *const Self, allocator: Allocator) ![]usize {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            const ks = self.properties.keys();
            const idx = try allocator.alloc(usize, ks.len);
            for (idx, 0..) |*v, i| v.* = i;

            const Ctx = struct {
                keys: [][]const u8,
                pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                    const ai = arrayIndexValue(ctx.keys[a]);
                    const bi = arrayIndexValue(ctx.keys[b]);
                    if (ai != null and bi != null) return ai.? < bi.?;
                    if (ai != null) return true;
                    if (bi != null) return false;
                    return false; // neither is an index: preserve order (stable sort)
                }
            };
            std.mem.sort(usize, idx, Ctx{ .keys = ks }, Ctx.lessThan);
            return idx;
        }

        // ===== Instance Methods =====

        /// Set property with validations in a single hash lookup
        pub fn set(self: *Self, key: []const u8, value: T) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_frozen) {
                return errors_mod.ZObjectError.ObjectIsFrozen;
            }

            if (!self.is_extensible) {
                const prop = self.properties.getPtr(key) orelse return errors_mod.ZObjectError.ObjectNotExtensible;
                if (!prop.descriptor.writable) {
                    return errors_mod.ZObjectError.PropertyNotWritable;
                }
                const was_accessor = prop.isAccessor();
                prop.value = value;
                prop.getter = null;
                prop.setter = null;
                prop.descriptor.is_accessor = false;
                if (was_accessor) self.shape_id = nextGlobalShapeId();
                return;
            }

            // Update existing property value in place (no key dupe, no shape_id bump for data update).
            const gop = try self.properties.getOrPut(self.allocator, key);
            if (gop.found_existing) {
                if (!gop.value_ptr.descriptor.writable) {
                    return errors_mod.ZObjectError.PropertyNotWritable;
                }
                const was_accessor = gop.value_ptr.isAccessor();
                gop.value_ptr.value = value;
                gop.value_ptr.getter = null;
                gop.value_ptr.setter = null;
                gop.value_ptr.descriptor.is_accessor = false;
                if (was_accessor) self.shape_id = nextGlobalShapeId();
            } else {
                const key_copy = self.allocator.dupe(u8, key) catch |err| {
                    self.properties.swapRemoveAt(gop.index);
                    return err;
                };
                gop.key_ptr.* = key_copy;
                gop.value_ptr.* = property_mod.Property(T).init(value);
                self.shape_id = mixStructuralShape(self.shape_id, key, gop.index, 0b111);
            }
        }

        /// Fast-path property set using a caller-owned borrowed key whose lifetime
        /// outlives this ZObject (e.g. an interned constant pool key). Skips key
        /// allocation and pre-sizes empty objects to 4 slots.
        pub fn setBorrowedKey(self: *Self, key: []const u8, value: T) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_frozen) {
                return errors_mod.ZObjectError.ObjectIsFrozen;
            }
            if (!self.is_extensible) {
                const prop = self.properties.getPtr(key) orelse return errors_mod.ZObjectError.ObjectNotExtensible;
                if (!prop.descriptor.writable) {
                    return errors_mod.ZObjectError.PropertyNotWritable;
                }
                const was_accessor = prop.isAccessor();
                prop.value = value;
                prop.getter = null;
                prop.setter = null;
                prop.descriptor.is_accessor = false;
                if (was_accessor) self.shape_id = nextGlobalShapeId();
                return;
            }
            if (self.properties.capacity() == 0) {
                try self.properties.ensureTotalCapacity(self.allocator, 4);
            }
            const gop = try self.properties.getOrPut(self.allocator, key);
            if (gop.found_existing) {
                if (!gop.value_ptr.descriptor.writable) {
                    return errors_mod.ZObjectError.PropertyNotWritable;
                }
                const was_accessor = gop.value_ptr.isAccessor();
                gop.value_ptr.value = value;
                gop.value_ptr.getter = null;
                gop.value_ptr.setter = null;
                gop.value_ptr.descriptor.is_accessor = false;
                if (was_accessor) self.shape_id = nextGlobalShapeId();
            } else {
                gop.key_ptr.* = key;
                gop.value_ptr.* = property_mod.Property(T).initWithDescriptor(value, .{
                    .writable = true,
                    .enumerable = true,
                    .configurable = true,
                    .borrowed_key = true,
                });
                self.shape_id = mixStructuralShape(self.shape_id, key, gop.index, 0b111);
            }
        }

        /// Fast-path property insertion for transition ICs. If the object currently has
        /// expected_slot properties, is not frozen/sealed, and extensible, appends the property
        /// directly without rehashing/searching or recalculating shape_id.
        pub fn putBorrowedTransition(self: *Self, key: []const u8, value: T, expected_slot: usize, next_shape: u32) errors_mod.ZObjectError!bool {
            if (self.is_frozen or !self.is_extensible) {
                return false;
            }
            if (self.cached_len > 0) {
                if (expected_slot == self.active_len and expected_slot < self.cached_len) {
                    const prop_keys = self.properties.keys();
                    if (prop_keys[expected_slot].ptr == key.ptr or std.mem.eql(u8, prop_keys[expected_slot], key)) {
                        self.properties.values()[expected_slot].value = value;
                        self.active_len += 1;
                        self.shape_id = next_shape;
                        if (self.active_len == self.cached_len) {
                            self.cached_len = 0;
                            self.cached_shape_id = 0;
                            self.active_len = 0;
                        }
                        return true;
                    }
                }
                self.syncPartialRecycle();
            }
            if (self.properties.count() != expected_slot) {
                return false;
            }
            if (expected_slot == 0) {
                try self.properties.ensureTotalCapacity(self.allocator, 4);
            }
            try self.properties.putNoClobber(self.allocator, key, property_mod.Property(T).initWithDescriptor(value, .{
                .writable = true,
                .enumerable = true,
                .configurable = true,
                .borrowed_key = true,
            }));
            self.shape_id = next_shape;
            return true;
        }

        /// Defines (or extends) a JS accessor property. Called once per
        /// `get x()` / `set x(v)` clause: when the key already holds an
        /// accessor, non-null slots merge into it -- `{ get x() {},
        /// set x(v) {} }` yields ONE property with both slots, matching
        /// real object-literal semantics. Defining over a *data* property
        /// replaces it. `empty_value` is what data-only consumers (keys/
        /// values/entries/JSON) see as the property's value; this type is
        /// generic so the caller supplies it (e.g. JSValue.UNDEFINED).
        pub fn defineAccessor(self: *Self, key: []const u8, getter: ?T, setter: ?T, empty_value: T) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.is_frozen) return errors_mod.ZObjectError.ObjectIsFrozen;
            if (!self.is_extensible) {
                const prop = self.properties.getPtr(key) orelse return errors_mod.ZObjectError.ObjectNotExtensible;
                if (!prop.isAccessor()) prop.value = empty_value;
                if (getter) |g| prop.getter = g;
                if (setter) |s| prop.setter = s;
                prop.descriptor.is_accessor = true;
                self.shape_id = nextGlobalShapeId();
                return;
            }
            const gop = try self.properties.getOrPut(self.allocator, key);
            if (gop.found_existing) {
                if (!gop.value_ptr.isAccessor()) gop.value_ptr.value = empty_value;
                if (getter) |g| gop.value_ptr.getter = g;
                if (setter) |s| gop.value_ptr.setter = s;
                gop.value_ptr.descriptor.is_accessor = true;
                self.shape_id = nextGlobalShapeId();
                return;
            }
            const key_copy = self.allocator.dupe(u8, key) catch |err| {
                self.properties.swapRemoveAt(gop.index);
                return err;
            };
            gop.key_ptr.* = key_copy;
            var prop = property_mod.Property(T).init(empty_value);
            prop.getter = getter;
            prop.setter = setter;
            prop.descriptor.is_accessor = true;
            gop.value_ptr.* = prop;
            self.shape_id = nextGlobalShapeId();
        }

        /// Own-property record, exposing accessor slots -- for callers
        /// (the interpreter) that need to distinguish data from accessor
        /// properties and walk the prototype chain themselves.
        pub fn getOwnRecord(self: *const Self, key: []const u8) ?*const property_mod.Property(T) {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (self.properties.getPtr(key)) |prop| return prop;
            return null;
        }

        /// Mutable own-property record -- the embedder's
        /// Object.defineProperty implements the spec's partial-descriptor
        /// MERGE through this (define bypasses `writable`, unlike set();
        /// the embedder enforces the configurable rules itself since only
        /// it knows which descriptor fields were present in the JS call).
        pub fn getOwnRecordMut(self: *Self, key: []const u8) ?*property_mod.Property(T) {
            if (self.cached_len > 0) self.syncPartialRecycle();
            if (self.properties.getPtr(key)) |prop| return prop;
            return null;
        }

        /// Object [[Get]] - own properties first, then walks the prototype
        /// chain. Matches real ECMAScript property access (obj.prop):
        /// enumerability never gates this, only iteration methods
        /// (keys/values/entries/forEach) do.
        pub fn get(self: *const Self, key: []const u8) ?T {
            return self.lookupInChain(key);
        }

        /// Own-property-only lookup, no prototype chain walk. Use this when
        /// you explicitly need "does *this* object (not its prototype) have
        /// the value", e.g. implementing hasOwnProperty-adjacent logic.
        pub fn getOwn(self: *const Self, key: []const u8) ?T {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            if (self.properties.get(key)) |prop| {
                return prop.value;
            }
            return null;
        }

        /// Delete property (labeled block example 2)
        pub fn delete(self: *Self, key: []const u8) errors_mod.ZObjectError!bool {
            if (self.cached_len > 0) self.syncPartialRecycle();
            deleter: {
                // Check if frozen
                if (self.is_frozen) {
                    return errors_mod.ZObjectError.ObjectIsFrozen;
                }

                // Check if property exists
                const entry = self.properties.getEntry(key) orelse {
                    return false; // Property doesn't exist
                };

                // Check if configurable
                if (!entry.value_ptr.descriptor.configurable) {
                    return errors_mod.ZObjectError.PropertyNotConfigurable;
                }

                break :deleter;
            }

            // Remove and free key (ordered: preserves the relative order of
            // surviving properties, per OrdinaryOwnPropertyKeys).
            if (self.properties.fetchOrderedRemove(key)) |removed| {
                if (!removed.value.descriptor.borrowed_key) {
                    self.allocator.free(removed.key);
                }
                self.shape_id = nextGlobalShapeId();
                return true;
            }

            return false;
        }

        /// Check if property exists (own property only)
        pub fn hasOwnProperty(self: *const Self, key: []const u8) bool {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            return self.properties.contains(key);
        }

        /// Check if property exists (includes prototype chain)
        pub fn has(self: *const Self, key: []const u8) bool {
            if (self.hasOwnProperty(key)) {
                return true;
            }
            // Check in prototype chain
            return self.hasInChain(key);
        }

        /// Get number of own properties
        pub fn size(self: *const Self) usize {
            if (self.cached_len > 0) @constCast(self).syncPartialRecycle();
            return self.properties.count();
        }

        /// Clear all properties (labeled block example 3)
        pub fn clear(self: *Self) errors_mod.ZObjectError!void {
            if (self.cached_len > 0) self.syncPartialRecycle();
            clearer: {
                if (self.is_frozen) {
                    return errors_mod.ZObjectError.ObjectIsFrozen;
                }

                // Check if any property is non-configurable
                var it = self.properties.iterator();
                while (it.next()) |entry| {
                    if (!entry.value_ptr.descriptor.configurable) {
                        return errors_mod.ZObjectError.PropertyNotConfigurable;
                    }
                }

                break :clearer;
            }

            // Free all keys
            var it = self.properties.iterator();
            while (it.next()) |entry| {
                if (!entry.value_ptr.descriptor.borrowed_key) {
                    self.allocator.free(entry.key_ptr.*);
                }
            }

            // Clear the map
            self.properties.clearRetainingCapacity();
            self.shape_id = nextGlobalShapeId();
        }

        /// Check if property is enumerable
        pub fn propertyIsEnumerable(self: *const Self, key: []const u8) bool {
            if (self.properties.get(key)) |prop| {
                return prop.descriptor.enumerable;
            }
            return false;
        }

        /// Convert to string representation
        pub fn toString(self: *const Self, allocator: Allocator) ![]u8 {
            _ = self;
            return try allocator.dupe(u8, "[object Object]");
        }

        /// Object.prototype.toLocaleString() - no real locale database
        /// exists here (same as z-array/z-number), so this is an alias of
        /// toString().
        pub fn toLocaleString(self: *const Self, allocator: Allocator) ![]u8 {
            return self.toString(allocator);
        }

        /// Get primitive value
        pub fn valueOf(self: *const Self) *const Self {
            return self;
        }

        /// Object.hasOwn() (ES2022) - alias of hasOwnProperty.
        pub fn hasOwn(self: *const Self, key: []const u8) bool {
            return self.hasOwnProperty(key);
        }

        /// Object.is() - SameValue algorithm. Differs from SameValueZero
        /// only in that +0 is -0 is false (SameValueZero treats them equal).
        /// Only observable for float T; for every other type this matches
        /// plain ==/eql.
        pub fn is(comptime FT: type, a: FT, b: FT) bool {
            if (@typeInfo(FT) != .float) return a == b;
            if (std.math.isNan(a) and std.math.isNan(b)) return true;
            if (a == 0 and b == 0) return std.math.signbit(a) == std.math.signbit(b);
            return a == b;
        }

        /// Check if this object is prototype of another
        pub fn isPrototypeOf(self: *const Self, other: *const Self) bool {
            var current = other.prototype;
            while (current) |proto| {
                if (proto == self) {
                    return true;
                }
                current = proto.prototype;
            }
            return false;
        }

        // ===== Static Methods =====

        /// Object.keys() - Get array of enumerable property keys
        pub fn keys(self: *const Self, allocator: Allocator) ![][]const u8 {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            var key_list: std.ArrayList([]const u8) = .empty;
            errdefer key_list.deinit(allocator);

            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    try key_list.append(allocator, ks[i]);
                }
            }

            return try key_list.toOwnedSlice(allocator);
        }

        /// Object.values() - Get array of enumerable property values, in
        /// ECMA-262 OrdinaryOwnPropertyKeys order.
        pub fn values(self: *const Self, allocator: Allocator) ![]T {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            const vs = self.properties.values();
            var value_list: std.ArrayList(T) = .empty;
            errdefer value_list.deinit(allocator);

            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    try value_list.append(allocator, vs[i].value);
                }
            }

            return try value_list.toOwnedSlice(allocator);
        }

        /// Entry type for Object.entries()
        pub const Entry = struct {
            key: []const u8,
            value: T,
        };

        /// PropertyDefinition for defineProperties()
        pub const PropertyDefinition = struct {
            key: []const u8,
            value: T,
            descriptor: property_mod.PropertyDescriptor,
        };

        /// Object.entries() - Get array of [key, value] pairs, in ECMA-262
        /// OrdinaryOwnPropertyKeys order.
        pub fn entries(self: *const Self, allocator: Allocator) ![]Entry {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            var entry_list: std.ArrayList(Entry) = .empty;
            errdefer entry_list.deinit(allocator);

            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    try entry_list.append(allocator, .{
                        .key = ks[i],
                        .value = vs[i].value,
                    });
                }
            }

            return try entry_list.toOwnedSlice(allocator);
        }

        /// Object.assign() - Copy enumerable properties (labeled block example 4)
        pub fn assign(target: *Self, sources: []const *const Self) errors_mod.ZObjectError!void {
            for (sources) |source| {
                assigner: {
                    if (target.is_frozen) {
                        return errors_mod.ZObjectError.ObjectIsFrozen;
                    }

                    const order = try source.enumerationOrder(target.allocator);
                    defer target.allocator.free(order);

                    const ks = source.properties.keys();
                    const vs = source.properties.values();
                    for (order) |i| {
                        if (!vs[i].descriptor.enumerable) continue;

                        // Set property on target
                        try target.set(ks[i], vs[i].value);
                    }

                    break :assigner;
                }
            }
        }

        /// Object.create() - Create object with specific prototype
        pub fn create(allocator: Allocator, proto: ?*Self) Self {
            var obj = Self.init(allocator);
            obj.prototype = proto;
            return obj;
        }

        /// Object.create(proto, propertiesObject) - like create(), but also
        /// defines properties in the same call, without changing create()'s
        /// existing signature.
        pub fn createWithProperties(allocator: Allocator, proto: ?*Self, props: []const PropertyDefinition) errors_mod.ZObjectError!Self {
            var obj = Self.create(allocator, proto);
            errdefer obj.deinit();
            try obj.defineProperties(props);
            return obj;
        }

        /// Object.freeze() - Freeze object (labeled block example 5)
        pub fn freeze(self: *Self) void {
            freezer: {
                self.is_frozen = true;
                self.is_sealed = true;
                self.is_extensible = false;

                for (self.properties.values()) |*prop| {
                    prop.descriptor.writable = false;
                    prop.descriptor.configurable = false;
                }
                self.shape_id = nextGlobalShapeId();

                break :freezer;
            }
        }

        /// Object.seal() - Seal object
        pub fn seal(self: *Self) void {
            self.is_sealed = true;
            self.is_extensible = false;

            for (self.properties.values()) |*prop| {
                prop.descriptor.configurable = false;
            }
            self.shape_id = nextGlobalShapeId();
        }

        /// Object.preventExtensions() - Prevent adding new properties
        pub fn preventExtensions(self: *Self) void {
            self.is_extensible = false;
        }

        /// Object.isFrozen()
        pub fn isFrozen(self: *const Self) bool {
            if (!self.is_frozen) return false;

            // All properties must be non-writable and non-configurable
            for (self.properties.values()) |prop| {
                if (prop.descriptor.writable or prop.descriptor.configurable) {
                    return false;
                }
            }

            return true;
        }

        /// Object.isSealed()
        pub fn isSealed(self: *const Self) bool {
            if (!self.is_sealed or self.is_extensible) return false;

            // All properties must be non-configurable
            for (self.properties.values()) |prop| {
                if (prop.descriptor.configurable) {
                    return false;
                }
            }

            return true;
        }

        /// Object.isExtensible()
        pub fn isExtensible(self: *const Self) bool {
            return self.is_extensible;
        }

        /// Object.getOwnPropertyNames() - Get all property names (including
        /// non-enumerable), in ECMA-262 OrdinaryOwnPropertyKeys order.
        pub fn getOwnPropertyNames(self: *const Self, allocator: Allocator) ![][]const u8 {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            const ks = self.properties.keys();
            const name_list = try allocator.alloc([]const u8, order.len);
            errdefer allocator.free(name_list);
            for (order, 0..) |i, out_i| name_list[out_i] = ks[i];

            return name_list;
        }

        /// Object.fromEntries() - Create object from entries
        pub fn fromEntries(allocator: Allocator, entry_list: []const Entry) errors_mod.ZObjectError!Self {
            var obj = Self.init(allocator);
            errdefer obj.deinit();

            for (entry_list) |entry| {
                try obj.set(entry.key, entry.value);
            }

            return obj;
        }

        // ===== Property Descriptor Methods =====

        /// Object.defineProperty() - Define property with descriptor (labeled block example 6)
        pub fn defineProperty(
            self: *Self,
            key: []const u8,
            value: T,
            descriptor: property_mod.PropertyDescriptor,
        ) errors_mod.ZObjectError!void {
            try descriptor.validate();

            if (self.is_extensible) {
                const gop = try self.properties.getOrPut(self.allocator, key);
                if (gop.found_existing) {
                    if (!gop.value_ptr.descriptor.configurable) {
                        return errors_mod.ZObjectError.PropertyNotConfigurable;
                    }
                    const old = gop.value_ptr.descriptor;
                    const desc_changed = old.writable != descriptor.writable or
                        old.enumerable != descriptor.enumerable or
                        old.configurable != descriptor.configurable or
                        old.is_accessor != descriptor.is_accessor;
                    gop.value_ptr.value = value;
                    gop.value_ptr.descriptor = descriptor;
                    if (desc_changed) {
                        self.shape_id = nextGlobalShapeId();
                    }
                } else {
                    errdefer _ = self.properties.orderedRemove(key);
                    const key_copy = try self.allocator.dupe(u8, key);
                    gop.key_ptr.* = key_copy;
                    gop.value_ptr.* = property_mod.Property(T).initWithDescriptor(value, descriptor);
                    const flags: u8 = @as(u8, @intFromBool(descriptor.writable)) |
                        (@as(u8, @intFromBool(descriptor.enumerable)) << 1) |
                        (@as(u8, @intFromBool(descriptor.configurable)) << 2) |
                        (@as(u8, @intFromBool(descriptor.is_accessor)) << 3);
                    self.shape_id = mixStructuralShape(self.shape_id, key, gop.index, flags);
                }
            } else {
                const prop_ptr = self.properties.getPtr(key) orelse {
                    return errors_mod.ZObjectError.ObjectNotExtensible;
                };
                if (!prop_ptr.descriptor.configurable) {
                    return errors_mod.ZObjectError.PropertyNotConfigurable;
                }
                const old = prop_ptr.descriptor;
                const desc_changed = old.writable != descriptor.writable or
                    old.enumerable != descriptor.enumerable or
                    old.configurable != descriptor.configurable or
                    old.is_accessor != descriptor.is_accessor;
                prop_ptr.value = value;
                prop_ptr.descriptor = descriptor;
                if (desc_changed) {
                    self.shape_id = nextGlobalShapeId();
                }
            }
        }

        /// Object.defineProperties() - Define multiple properties
        pub fn defineProperties(
            self: *Self,
            props: []const PropertyDefinition,
        ) errors_mod.ZObjectError!void {
            for (props) |prop| {
                try self.defineProperty(prop.key, prop.value, prop.descriptor);
            }
        }

        /// Object.getOwnPropertyDescriptor()
        pub fn getOwnPropertyDescriptor(
            self: *const Self,
            key: []const u8,
        ) ?PropertyDescriptor {
            if (self.properties.get(key)) |prop| {
                return prop.descriptor;
            }
            return null;
        }

        /// Object.getOwnPropertyDescriptors() - result preserves ECMA-262
        /// OrdinaryOwnPropertyKeys order, like the object itself.
        pub fn getOwnPropertyDescriptors(
            self: *const Self,
            allocator: Allocator,
        ) !std.array_hash_map.String(property_mod.PropertyDescriptor) {
            const order = try self.enumerationOrder(allocator);
            defer allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            var desc_map: std.array_hash_map.String(property_mod.PropertyDescriptor) = .empty;
            errdefer desc_map.deinit(allocator);

            for (order) |i| {
                try desc_map.put(allocator, ks[i], vs[i].descriptor);
            }

            return desc_map;
        }

        /// Update descriptor of existing property
        pub fn updateDescriptor(
            self: *Self,
            key: []const u8,
            descriptor: property_mod.PropertyDescriptor,
        ) errors_mod.ZObjectError!void {
            const prop_ptr = self.properties.getPtr(key) orelse {
                return errors_mod.ZObjectError.PropertyNotFound;
            };

            if (!prop_ptr.descriptor.configurable) {
                return errors_mod.ZObjectError.PropertyNotConfigurable;
            }

            try descriptor.validate();
            prop_ptr.descriptor = descriptor;
            self.shape_id = nextGlobalShapeId();
        }

        // ===== Prototype Chain Methods =====

        /// Object.setPrototypeOf()
        pub fn setPrototype(self: *Self, proto: ?*Self) errors_mod.ZObjectError!void {
            // Check for cycles
            if (proto) |p| {
                if (p == self) {
                    return errors_mod.ZObjectError.PrototypeCycle;
                }
                // Check if self is in proto's chain
                var current = p.prototype;
                while (current) |curr| {
                    if (curr == self) {
                        return errors_mod.ZObjectError.PrototypeCycle;
                    }
                    current = curr.prototype;
                }
            }

            if (!self.is_extensible and self.prototype != proto) {
                return errors_mod.ZObjectError.ObjectNotExtensible;
            }

            self.prototype = proto;
        }

        /// Object.getPrototypeOf()
        pub fn getPrototype(self: *const Self) ?*Self {
            return self.prototype;
        }

        /// Lookup property in own properties or the prototype chain
        /// (labeled block example 7). Per ECMA-262 [[Get]], enumerability
        /// never gates this — only iteration (keys/values/entries/forEach)
        /// filters by it.
        pub fn lookupInChain(self: *const Self, key: []const u8) ?T {
            var current: ?*const Self = self;

            chain_walker: {
                while (current) |obj| {
                    if (obj.properties.get(key)) |prop| {
                        return prop.value;
                    }
                    current = obj.prototype;
                }
                break :chain_walker;
            }

            return null;
        }

        /// Check if property exists in chain
        pub fn hasInChain(self: *const Self, key: []const u8) bool {
            var current = self.prototype;
            while (current) |proto| {
                if (proto.hasOwnProperty(key)) {
                    return true;
                }
                current = proto.prototype;
            }
            return false;
        }

        /// Get all properties in chain
        pub fn getAllPropertiesInChain(
            self: *const Self,
            allocator: Allocator,
        ) ![][]const u8 {
            var prop_set = std.StringHashMap(void).init(allocator);
            defer prop_set.deinit();

            // Add own properties
            for (self.properties.keys()) |key| {
                try prop_set.put(key, {});
            }

            // Add prototype chain properties
            var current = self.prototype;
            while (current) |proto| {
                for (proto.properties.keys()) |key| {
                    try prop_set.put(key, {});
                }
                current = proto.prototype;
            }

            // Convert to array
            var prop_list: std.ArrayList([]const u8) = .empty;
            errdefer prop_list.deinit(allocator);

            var set_it = prop_set.keyIterator();
            while (set_it.next()) |key| {
                try prop_list.append(allocator, key.*);
            }

            return try prop_list.toOwnedSlice(allocator);
        }

        // ===== Iteration Methods =====

        /// forEach over enumerable properties, in ECMA-262
        /// OrdinaryOwnPropertyKeys order.
        pub fn forEach(
            self: *const Self,
            context: anytype,
            comptime callback: fn (@TypeOf(context), []const u8, T) void,
        ) void {
            // forEach has no error return; an OOM on this tiny scratch
            // allocation is treated as "nothing to iterate" rather than propagated.
            const order = self.enumerationOrder(self.allocator) catch return;
            defer self.allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    callback(context, ks[i], vs[i].value);
                }
            }
        }

        /// map over properties (returns new object), in ECMA-262
        /// OrdinaryOwnPropertyKeys order.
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

            const ks = self.properties.keys();
            const vs = self.properties.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    const new_value = callback(context, ks[i], vs[i].value);
                    try result.set(ks[i], new_value);
                }
            }

            return result;
        }

        /// filter properties, in ECMA-262 OrdinaryOwnPropertyKeys order.
        pub fn filter(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) !Self {
            var result = Self.init(self.allocator);
            errdefer result.deinit();

            const order = try self.enumerationOrder(self.allocator);
            defer self.allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    if (predicate(context, ks[i], vs[i].value)) {
                        try result.set(ks[i], vs[i].value);
                    }
                }
            }

            return result;
        }

        /// reduce over properties, in ECMA-262 OrdinaryOwnPropertyKeys order.
        pub fn reduce(
            self: *const Self,
            comptime U: type,
            initial: U,
            context: anytype,
            comptime callback: fn (@TypeOf(context), U, []const u8, T) U,
        ) U {
            var accumulator = initial;

            // reduce has no error return; OOM on the scratch allocation falls back
            // to the untouched initial accumulator rather than propagating.
            const order = self.enumerationOrder(self.allocator) catch return accumulator;
            defer self.allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    accumulator = callback(context, accumulator, ks[i], vs[i].value);
                }
            }

            return accumulator;
        }

        /// some - at least one property satisfies predicate, checked in
        /// ECMA-262 OrdinaryOwnPropertyKeys order.
        pub fn some(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) bool {
            // some has no error return; OOM on the scratch allocation is treated
            // as "no match" rather than propagated.
            const order = self.enumerationOrder(self.allocator) catch return false;
            defer self.allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    if (predicate(context, ks[i], vs[i].value)) {
                        return true;
                    }
                }
            }
            return false;
        }

        /// every - all properties satisfy predicate, checked in ECMA-262
        /// OrdinaryOwnPropertyKeys order.
        pub fn every(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) bool {
            // every has no error return; OOM on the scratch allocation is treated
            // as vacuously true rather than propagated (matches every()'s own
            // empty-collection convention).
            const order = self.enumerationOrder(self.allocator) catch return true;
            defer self.allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    if (!predicate(context, ks[i], vs[i].value)) {
                        return false;
                    }
                }
            }
            return true;
        }

        /// find property, in ECMA-262 OrdinaryOwnPropertyKeys order.
        pub fn find(
            self: *const Self,
            context: anytype,
            comptime predicate: fn (@TypeOf(context), []const u8, T) bool,
        ) ?struct { key: []const u8, value: T } {
            // find has no error return; OOM on the scratch allocation is treated
            // as "not found" rather than propagated.
            const order = self.enumerationOrder(self.allocator) catch return null;
            defer self.allocator.free(order);

            const ks = self.properties.keys();
            const vs = self.properties.values();
            for (order) |i| {
                if (vs[i].descriptor.enumerable) {
                    if (predicate(context, ks[i], vs[i].value)) {
                        return .{
                            .key = ks[i],
                            .value = vs[i].value,
                        };
                    }
                }
            }
            return null;
        }

        // ===== Validation =====

        /// Validate object state (labeled block example 8)
        pub fn validate(self: *const Self) errors_mod.ZObjectError!void {
            validator: {
                // Validate state consistency
                if (self.is_frozen and !self.is_sealed) {
                    return errors_mod.ZObjectError.InvalidState;
                }

                if (self.is_sealed and self.is_extensible) {
                    return errors_mod.ZObjectError.InvalidState;
                }

                // Validate properties
                var it = self.properties.iterator();
                while (it.next()) |entry| {
                    try entry.value_ptr.descriptor.validate();
                }

                break :validator;
            }
        }
    };
}

// Re-export commonly used types for external use
/// Flags and optional legacy accessor callbacks for a property.
pub const PropertyDescriptor = @import("property.zig").PropertyDescriptor;
/// A typed property value, descriptor and optional accessor slots.
pub const Property = @import("property.zig").Property;
/// Allocation, descriptor, integrity and prototype errors returned by object operations.
pub const ZObjectError = @import("errors.zig").ZObjectError;
/// Formattable error message with an optional property name.
pub const ErrorContext = @import("errors.zig").ErrorContext;

test "basic ZObject usage" {
    const testing = std.testing;

    var obj = ZObject(i32).init(testing.allocator);
    defer obj.deinit();

    try obj.set("age", 25);
    try testing.expectEqual(@as(?i32, 25), obj.get("age"));
}

test "is_error_data fits in ZObject padding without increasing @sizeOf" {
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(ZObject(u64)));
    var obj = ZObject(u64).init(std.testing.allocator);
    defer obj.deinit();
    try std.testing.expect(!obj.is_error_data);
    obj.is_error_data = true;
    try std.testing.expect(obj.is_error_data);
}

test "recyclePreserveShape and putBorrowedTransition" {
    var obj = ZObject(i32).init(std.testing.allocator);
    defer obj.deinit();

    try obj.setBorrowedKey("x", 10);
    try obj.setBorrowedKey("y", 20);
    try obj.setBorrowedKey("z", 30);
    try std.testing.expect(obj.canPreserveShape());

    obj.recyclePreserveShape();
    try std.testing.expectEqual(@as(u16, 3), obj.cached_len);
    try std.testing.expectEqual(@as(u16, 0), obj.active_len);
    try std.testing.expectEqual(@as(u32, 1), obj.shape_id);

    const hit1 = try obj.putBorrowedTransition("x", 100, 0, 10);
    try std.testing.expect(hit1);
    try std.testing.expectEqual(@as(u16, 1), obj.active_len);

    const hit2 = try obj.putBorrowedTransition("y", 200, 1, 20);
    try std.testing.expect(hit2);
    try std.testing.expectEqual(@as(u16, 2), obj.active_len);

    const hit3 = try obj.putBorrowedTransition("z", 300, 2, 30);
    try std.testing.expect(hit3);
    try std.testing.expectEqual(@as(u16, 0), obj.cached_len);

    try std.testing.expectEqual(@as(?i32, 100), obj.get("x"));
    try std.testing.expectEqual(@as(?i32, 200), obj.get("y"));
    try std.testing.expectEqual(@as(?i32, 300), obj.get("z"));
}

test "recyclePreserveShape partial sync on early read" {
    var obj = ZObject(i32).init(std.testing.allocator);
    defer obj.deinit();

    try obj.setBorrowedKey("x", 10);
    try obj.setBorrowedKey("y", 20);
    try obj.setBorrowedKey("z", 30);

    obj.recyclePreserveShape();
    _ = try obj.putBorrowedTransition("x", 100, 0, 10);
    const ks = try obj.keys(std.testing.allocator);
    defer std.testing.allocator.free(ks);
    try std.testing.expectEqual(@as(usize, 1), ks.len);
    try std.testing.expectEqualStrings("x", ks[0]);
    try std.testing.expectEqual(@as(?i32, null), obj.get("y"));
}
