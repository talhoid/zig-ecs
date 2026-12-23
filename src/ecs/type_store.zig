const std = @import("std");
const utils = @import("utils.zig");

/// stores a single object of type T for each T added
pub fn TypeStore(Registry: type) type {
    return struct {
        const SingletonsTuple = @Tuple(singletons: {
            var singletons: []const type = &[_]type{};
            for (Registry.Components) |Component| {
                singletons = singletons ++ .{struct { exists: bool, instance: Component }};
            }
            break :singletons singletons;
        });
        map: SingletonsTuple,

        pub const init: @This() = .{
            .map = components: {
                var components: SingletonsTuple = undefined;
                for (0..Registry.Components.len) |index| {
                    components[index] = std.mem.zeroes(@TypeOf(components[index]));
                }
                break :components components;
            },
        };

        /// adds instance, returning a pointer to the item as it lives in the store
        pub fn add(self: *@This(), instance: anytype) void {
            self.map[Registry.typeId(@TypeOf(instance))].exists = true;
            self.map[Registry.typeId(@TypeOf(instance))].instance = instance;
        }

        pub fn get(self: *@This(), comptime T: type) *T {
            return &self.map[Registry.typeId(T)].instance;
        }

        pub fn getConst(self: *@This(), comptime T: type) T {
            return self.get(T).*;
        }

        pub fn getOrAdd(self: *@This(), comptime T: type) *T {
            if (!self.has(T)) {
                self.add(std.mem.zeroes(T));
            }
            return self.get(T);
        }

        pub fn remove(self: *@This(), comptime T: type) void {
            self.map[Registry.typeId(T)].exists = false;
        }

        pub fn has(self: *@This(), comptime T: type) bool {
            return self.map[Registry.typeId(T)].exists;
        }
    };
}

const MyRegistry = @import("registry.zig").Registry(.{});

test "TypeStore" {
    const Vector = struct { x: f32 = 0, y: f32 = 0, z: f32 = 0 };

    var store = TypeStore(MyRegistry.extend(.{ Vector, u32 })).init;

    const orig = Vector{ .x = 5, .y = 6, .z = 8 };
    store.add(orig);
    try std.testing.expect(store.has(Vector));
    try std.testing.expectEqual(store.get(Vector).*, orig);

    const v = store.get(Vector);
    try std.testing.expectEqual(v.*, Vector{ .x = 5, .y = 6, .z = 8 });
    v.*.x = 666;

    const v2 = store.get(Vector);
    try std.testing.expectEqual(v2.*, Vector{ .x = 666, .y = 6, .z = 8 });

    store.remove(Vector);
    try std.testing.expect(!store.has(Vector));

    const v3 = store.getOrAdd(u32);
    try std.testing.expectEqual(v3.*, 0);
    v3.* = 777;

    _ = store.get(u32);
    try std.testing.expectEqual(v3.*, 777);
}
