const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const utils = @import("utils.zig");

const Handles = @import("handles.zig").Handles;
const SparseSet = @import("sparse_set.zig").SparseSet;
const ComponentStorage = @import("component_storage.zig").ComponentStorage;
const Sink = @import("../signals/sink.zig").Sink;
const TypeStore = @import("type_store.zig").TypeStore;

// allow overriding EntityTraits by setting in root via: EntityTraits = EntityTraitsType(.medium);
const root = @import("root");
pub const Entity = if (@hasDecl(root, "Entity")) root.Entity else @import("entity.zig").DefaultEntity;

// setup the Handles type based on the type set in EntityTraits
pub const EntityHandles = Handles(Entity);

const BasicView = @import("views.zig").BasicView;
const MultiView = @import("views.zig").MultiView;
const BasicGroup = @import("groups.zig").BasicGroup;
const OwningGroup = @import("groups.zig").OwningGroup;

/// Stores an ArrayList of components. The max amount that can be stored is based on the type below
pub fn Storage(_Registry: type, Component: type) type {
    return ComponentStorage(_Registry, Component, Entity);
}

/// the registry is the main gateway to all ecs functionality. It assumes all internal allocations will succeed and returns
/// no errors to keep the API clean and because if a component array cant be allocated you've got bigger problems.
pub fn Registry(AllComponents: anytype) type {
    return struct {
        const Self = @This();
        handles: EntityHandles,
        components: ComponentsTuple,
        contexts: [AllComponents.len]?*anyopaque,
        groups: std.ArrayListUnmanaged(GroupMeta),
        type_store: TypeStore(@This()),
        allocator: std.mem.Allocator,

        pub const ComponentId = std.math.IntFittingRange(0, AllComponents.len);
        pub const Components = AllComponents;
        const ComponentsTuple = @Tuple(storages: {
            var storages: []const type = &[_]type{};
            for (AllComponents) |Component| {
                storages = storages ++ .{Storage(@This(), Component)};
            }
            break :storages storages;
        });

        pub fn extend(_Components: anytype) type {
            return Registry(AllComponents ++ _Components);
        }

        pub inline fn typeId(Component: type) ComponentId {
            comptime for (AllComponents, 0..) |candidate, index| {
                if (Component == candidate) {
                    return @intCast(index);
                }
            };
            @compileError("Expected component type, found " ++ @typeName(Component));
        }

        pub const GroupMeta = struct {
            owned: []ComponentId,
            includes: []ComponentId,
            excludes: []ComponentId,
            hash: u64,
            pointer: *anyopaque,
            destroyFn: *const fn (*anyopaque, std.mem.Allocator) void,
            size: u8,
        };
        /// internal, persistant data structure to manage the entities in a group
        pub fn GroupData(comptime owned: anytype, comptime includes: anytype, comptime excludes: anytype) type {
            return struct {
                comptime owned: [owned.len]ComponentId = owned: {
                    var _owned: [owned.len]ComponentId = undefined;
                    for (owned, 0..) |t, i| {
                        _owned[i] = typeId(t);
                    }
                    break :owned _owned;
                },
                comptime includes: [includes.len]ComponentId = include: {
                    var _includes: [includes.len]ComponentId = undefined;
                    for (includes, 0..) |t, i| {
                        _includes[i] = typeId(t);
                    }
                    break :include _includes;
                },
                comptime excludes: [excludes.len]ComponentId = exclude: {
                    var _excludes: [excludes.len]ComponentId = undefined;
                    for (excludes, 0..) |t, i| {
                        _excludes[i] = typeId(t);
                    }
                    break :exclude _excludes;
                },
                data: GroupMeta,
                /// optional. there will be an entity_set for non-owning groups and current for owning
                entity_set: SparseSet(Entity) = undefined,
                current: usize,

                pub fn create(allocator: std.mem.Allocator, hash: u64) *@This() {
                    var self = allocator.create(@This()) catch unreachable;
                    self.data = .{
                        .hash = hash,
                        .owned = allocator.dupe(ComponentId, &comptime self.owned) catch unreachable,
                        .includes = allocator.dupe(ComponentId, &comptime self.includes) catch unreachable,
                        .excludes = allocator.dupe(ComponentId, &comptime self.excludes) catch unreachable,
                        .size = @intCast(owned.len + includes.len + excludes.len),
                        .destroyFn = @ptrCast(@alignCast(&@This().destroy)),
                        .pointer = @ptrCast(@alignCast(self)),
                    };
                    if (owned.len == 0) {
                        self.entity_set = .init(allocator);
                    }
                    self.current = 0;

                    return self;
                }

                pub fn destroy(self: *@This(), allocator: std.mem.Allocator) void {
                    // only deinit th SparseSet for non-owning groups
                    if (owned.len == 0) {
                        self.entity_set.deinit();
                    }
                    allocator.free(self.data.excludes);
                    allocator.free(self.data.includes);
                    allocator.free(self.data.owned);
                    allocator.destroy(self);
                }

                /// On entity component update, adds the entity to our lists if it is valid
                pub fn maybeValidIf(self: *@This(), registry: *Self, entity: Entity) void {
                    const isValid: bool = blk: {
                        inline for (owned) |Component| {
                            const storage = registry.assure(Component);
                            if (!storage.contains(entity))
                                break :blk false;
                        }

                        inline for (includes) |Component| {
                            const storage = registry.assure(Component);

                            if (!storage.contains(entity))
                                break :blk false;
                        }

                        inline for (excludes) |Component| {
                            const storage = registry.assure(Component);

                            if (storage.contains(entity))
                                break :blk false;
                        }
                        break :blk true;
                    };

                    if (!isValid) return;

                    // If this is not an owning group, just add the entity to our set of tracked entities
                    if (owned.len == 0) {
                        if (!self.entity_set.contains(entity)) self.entity_set.add(entity);
                        return;
                    }

                    const first_owned = registry.assure(owned[0]);
                    if (first_owned.set.index(entity) < self.current) return;

                    inline for (owned) |owned_type| {
                        // store.swap hides a safe version that types it correctly
                        var storage = registry.assure(owned_type);
                        storage.swap(storage.data()[self.current], entity);
                    }
                    std.debug.assert(owned.len >= 0);
                    self.current += 1;
                }

                pub fn discardIf(self: *@This(), registry: *Self, entity: Entity) void {
                    if (owned.len == 0) {
                        if (self.entity_set.contains(entity)) self.entity_set.remove(entity);
                        return;
                    }

                    const storage = registry.assure(owned[0]);
                    if (storage.contains(entity) and storage.set.index(entity) < self.current) {
                        self.current -= 1;
                        inline for (owned) |Component| {
                            const storage_to_swap = registry.assure(Component);
                            storage_to_swap.swap(storage_to_swap.data()[self.current], entity);
                        }
                    }
                }

                /// finds the insertion point for this group by finding anything in the group family (overlapping owned)
                /// and finds the least specialized (based on size). This allows the least specialized to update first
                /// which ensures more specialized (ie less matches) will always be swapping inside the bounds of
                /// the less specialized groups.
                fn findInsertionIndex(self: @This(), groups: []GroupMeta) ?usize {
                    for (groups, 0..) |_group, i| {
                        var overlapping: u8 = 0;
                        for (_group.owned) |_group_owned| {
                            if (std.mem.indexOfScalar(ComponentId, &comptime self.owned, _group_owned)) |_| overlapping += 1;
                        }

                        if (overlapping > 0 and self.data.size <= _group.size) return i;
                    }

                    return null;
                }

                // TODO: is this the right logic? Should this return just the previous item in the family or be more specific about
                // the group size for the index it returns?
                /// for discards, the most specialized group in the family needs to do its discard and swap first. This will ensure
                /// as each more specialized group does their discards the entity will always remain outside of the "current" index
                /// for all groups in the family.
                fn findPreviousIndex(self: @This(), groups: []GroupMeta, index: ?usize) ?usize {
                    if (groups.len == 0) return null;

                    // we iterate backwards and either index or groups.len is one tick passed where we want to start
                    var i = if (index) |ind| ind else groups.len;
                    if (i > 0) i -= 1;

                    while (i >= 0) : (i -= 1) {
                        var overlapping: u8 = 0;
                        for (groups[i].owned) |_group_owned| {
                            if (std.mem.indexOfScalar(ComponentId, &comptime self.owned, _group_owned)) |_| overlapping += 1;
                        }

                        if (overlapping > 0) return i;
                        if (i == 0) return null;
                    }

                    return null;
                }
            };
        }

        pub fn init(allocator: std.mem.Allocator) @This() {
            return .{
                .handles = .init(allocator),
                .components = components: {
                    var components: ComponentsTuple = undefined;
                    inline for (0..AllComponents.len) |index| {
                        components[index] = .init(allocator);
                    }
                    break :components components;
                },
                .contexts = @splat(null),
                .groups = .empty,
                .type_store = .init,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *@This()) void {
            inline for (&self.components) |*storage| {
                storage.deinit();
            }

            for (self.groups.items) |_group| {
                _group.destroyFn(_group.pointer, self.allocator);
            }

            self.groups.deinit(self.allocator);
            self.handles.deinit();
        }

        pub fn assure(self: *@This(), comptime T: type) *Storage(@This(), T) {
            if (@typeInfo(@TypeOf(T)) == .pointer) {
                @compileError("assure must receive a value, not a pointer. Received: " ++ @typeName(T));
            }
            return &self.components[comptime typeId(T)];
        }

        /// Returns the number of existing components of the given type
        pub fn len(self: *@This(), comptime T: type) usize {
            return self.assure(T).len();
        }

        /// Increases the capacity of the registry or of the pools for the given component
        pub fn reserve(self: *@This(), comptime T: type, cap: usize) void {
            self.assure(T).reserve(cap);
        }

        /// Direct access to the list of components of a given pool
        pub fn raw(self: *@This(), comptime T: type) []T {
            return self.assure(T).raw();
        }

        /// Direct access to the list of entities of a given pool
        pub fn data(self: *@This(), comptime T: type) []Entity {
            return self.assure(T).dataPtr().*;
        }

        pub fn valid(self: *@This(), entity: Entity) bool {
            return self.handles.alive(entity);
        }

        /// Creates a new entity and returns it
        pub fn create(self: *@This()) Entity {
            return self.handles.create() catch unreachable;
        }

        /// Destroys an entity.
        /// The entity handle is invalidated before component removal so that
        /// destruction-signal handlers see `valid(entity) == false`, preventing
        /// reentrant crashes when a handler calls `destroy` on the same entity.
        pub fn destroy(self: *@This(), entity: Entity) void {
            assert(self.valid(entity));
            self.removeAll(entity);
            self.handles.remove(entity) catch unreachable;
        }

        /// returns an interator that iterates all live entities
        pub fn entities(self: @This()) EntityHandles.Iterator {
            return self.handles.iterator();
        }

        pub fn add(self: *@This(), entity: Entity, value: anytype) void {
            assert(self.valid(entity));
            self.assure(@TypeOf(value)).add(entity, value);
        }

        /// shortcut for adding raw comptime_int/float without having to @as cast
        pub fn addTyped(self: *@This(), comptime T: type, entity: Entity, value: T) void {
            self.add(entity, value);
        }

        /// adds all the component types passed in as zero-initialized values
        pub fn addTypes(self: *@This(), entity: Entity, comptime types: anytype) void {
            inline for (types) |t| {
                self.assure(t).add(entity, std.mem.zeroes(t));
            }
        }

        /// Replaces the given component for an entity
        pub fn replace(self: *@This(), entity: Entity, value: anytype) void {
            assert(self.valid(entity));

            self.assure(@TypeOf(value)).replace(entity, value);
        }

        /// shortcut for replacing raw comptime_int/float without having to @as cast
        pub fn replaceTyped(self: *@This(), comptime T: type, entity: Entity, value: T) void {
            if (@typeInfo(@TypeOf(value)) == .pointer) {
                @compileError("replaceTyped must receive a value, not a pointer. Received: " ++ @typeName(@TypeOf(value)));
            }
            self.replace(entity, value);
        }

        pub fn addOrReplace(self: *@This(), entity: Entity, value: anytype) void {
            assert(self.valid(entity));
            if (@typeInfo(@TypeOf(value)) == .pointer) {
                @compileError("addOrReplace must receive a value, not a pointer. Received: " ++ @typeName(@TypeOf(value)));
            }

            const store = self.assure(@TypeOf(value));

            const is_empty_struct = @sizeOf(@TypeOf(value)) == 0;
            if (is_empty_struct) {
                if (!self.assure(@TypeOf(value)).contains(entity)) {
                    store.add(entity, value);
                    store.update.publish(.{ self, entity });
                }
                return;
            }

            if (store.tryGet(entity)) |found| {
                found.* = value;
                store.update.publish(.{ self, entity });
            } else {
                store.add(entity, value);
            }
        }

        /// emits a signal for the onUpdate sink
        pub fn notifyUpdated(self: *@This(), comptime T: type, entity: Entity) void {
            assert(self.valid(entity));

            const store = self.assure(T);
            if (store.contains(entity)) {
                store.update.publish(.{ self, entity });
            }
        }

        /// same as addOrReplace but it returns the previous value (if any)
        pub fn fetchReplace(self: *@This(), entity: Entity, value: anytype) ?@TypeOf(value) {
            assert(self.valid(entity));

            const store = self.assure(@TypeOf(value));

            const is_empty_struct = @sizeOf(@TypeOf(value)) == 0;
            if (is_empty_struct) {
                if (!self.assure(@TypeOf(value)).contains(entity)) {
                    store.add(entity, value);
                    store.update.publish(.{ self, entity });
                    return null;
                }
                return value;
            }

            if (store.tryGet(entity)) |found| {
                const old = found.*;
                found.* = value;
                store.update.publish(.{ self, entity });
                return old;
            } else {
                store.add(entity, value);
                return null;
            }
        }

        /// same as remove but it returns the previous value (if any)
        pub fn fetchRemove(self: *@This(), comptime T: type, entity: Entity) ?T {
            assert(self.valid(entity));

            const store = self.assure(T);

            const is_empty_struct = @sizeOf(T) == 0;
            if (is_empty_struct) {
                if (self.assure(T).contains(entity)) {
                    store.remove(entity);
                    store.update.publish(.{ self, entity });
                    return T{};
                }
                return null;
            }
            if (store.tryGet(entity)) |found| {
                const old = found.*;
                store.remove(entity);
                return old;
            } else {
                return null;
            }
        }

        /// shortcut for add-or-replace raw comptime_int/float without having to @as cast
        pub fn addOrReplaceTyped(self: *@This(), comptime T: type, entity: Entity, value: T) void {
            self.addOrReplace(entity, value);
        }

        /// Removes the given component from an entity
        pub fn remove(self: *@This(), comptime T: type, entity: Entity) void {
            assert(self.valid(entity));
            self.assure(T).remove(entity);
        }

        pub fn removeIfExists(self: *@This(), comptime T: type, entity: Entity) void {
            assert(self.valid(entity));
            var store = self.assure(T);
            if (store.contains(entity)) {
                store.remove(entity);
            }
        }

        /// Removes all the components from an entity and makes it orphaned
        pub fn removeAll(self: *@This(), entity: Entity) void {
            assert(self.valid(entity));

            inline for (&self.components) |*storage| {
                storage.removeIfContains(entity);
            }
        }

        pub fn has(self: *@This(), comptime T: type, entity: Entity) bool {
            assert(self.valid(entity));
            return self.assure(T).set.contains(entity);
        }

        pub fn get(self: *@This(), comptime T: type, entity: Entity) *T {
            assert(self.valid(entity));
            return self.assure(T).get(entity);
        }

        pub fn getConst(self: *@This(), comptime T: type, entity: Entity) T {
            assert(self.valid(entity));
            return self.assure(T).getConst(entity);
        }

        /// Returns a reference to the given component for an entity creating it if necessary
        pub fn getOrAdd(self: *@This(), comptime T: type, entity: Entity) *T {
            if (!self.has(T, entity)) {
                self.addTyped(T, entity, .{});
            }
            return self.get(T, entity);
        }

        pub fn tryGet(self: *@This(), comptime T: type, entity: Entity) ?*T {
            return self.assure(T).tryGet(entity);
        }

        /// same as tryGet but it stores the result on the stack, this option tends to be preferrable when dealing
        /// with complex logic that may create CPU cache misses
        pub fn tryGetConst(self: *@This(), comptime T: type, entity: Entity) ?T {
            return self.assure(T).tryGetConst(entity);
        }

        /// Returns a Sink object for the given component to add/remove listeners with
        pub fn onConstruct(self: *@This(), comptime T: type) Sink(.{ *@This(), Entity }) {
            const storage = self.assure(T);
            if (storage.registry == null) {
                storage.registry = self;
            }
            return storage.onConstruct();
        }

        /// Returns a Sink object for the given component to add/remove listeners with
        pub fn onUpdate(self: *@This(), comptime T: type) Sink(.{ *@This(), Entity }) {
            const storage = self.assure(T);
            if (storage.registry == null) {
                storage.registry = self;
            }
            return storage.onUpdate();
        }

        /// Returns a Sink object for the given component to add/remove listeners with
        pub fn onDestruct(self: *@This(), comptime T: type) Sink(.{ *@This(), Entity }) {
            const storage = self.assure(T);
            if (storage.registry == null) {
                storage.registry = self;
            }
            return storage.onDestruct();
        }

        /// Binds an object to the context of the registry
        pub fn setContext(self: *@This(), context: anytype) void {
            std.debug.assert(@typeInfo(@TypeOf(context)) == .pointer);

            const type_id = comptime typeId(@typeInfo(@TypeOf(context)).pointer.child);
            self.contexts[type_id] = @ptrCast(context);
        }

        /// Unsets a context variable if it exists
        pub fn unsetContext(self: *@This(), comptime T: type) void {
            std.debug.assert(@typeInfo(T) != .pointer);
            self.contexts[comptime typeId(T)] = null;
        }

        /// Returns a pointer to an object in the context of the registry
        pub fn getContext(self: *@This(), comptime T: type) ?*T {
            std.debug.assert(@typeInfo(T) != .pointer);

            return @ptrCast(@alignCast(self.contexts[typeId(T)]));
        }

        /// provides access to a TypeStore letting you add singleton components to the registry
        pub fn singletons(self: *@This()) *TypeStore(@This()) {
            return &self.type_store;
        }

        pub fn sort(self: *@This(), comptime T: type, comptime lessThan: *const fn (void, T, T) bool) void {
            const comp = self.assure(T);
            std.debug.assert(comp.super == 0);
            comp.sort(T, comp.len(), {}, lessThan);
        }

        /// Checks whether the given component belongs to any group. If so, it is not sortable directly.
        pub fn sortable(self: *@This(), comptime T: type) bool {
            return self.assure(T).super == 0;
        }

        pub fn view(self: *@This(), comptime includes: anytype, comptime excludes: anytype) ViewType(includes, excludes) {
            if (comptime @typeInfo(@TypeOf(includes)) != .@"struct") @compileError("'includes' argument must be a tuple");
            if (comptime @typeInfo(@TypeOf(excludes)) != .@"struct") @compileError("'excludes' argument must be a tuple");
            if (comptime includes.len < 1) @compileError("'includes' must have at least one element");

            // just one include so use the optimized BasicView
            if (includes.len == 1 and excludes.len == 0)
                return BasicView(@This(), includes[0]).init(self.assure(includes[0]));

            return MultiView(@This(), includes, excludes).init(self);
        }

        pub fn basicView(self: *@This(), comptime Component: anytype) BasicView(@This(), Component) {
            // just one include so use the optimized BasicView
            return BasicView(@This(), Component).init(self.assure(Component));
        }

        pub fn entityIterator(self: *@This(), comptime Component: anytype) utils.ReverseSliceIterator(Entity) {
            // just one include so use the optimized BasicView
            return BasicView(@This(), Component).init(self.assure(Component)).entityIterator();
        }

        /// returns the Type that a view will be based on the includes and excludes
        fn ViewType(comptime includes: anytype, comptime excludes: anytype) type {
            if (includes.len == 1 and excludes.len == 0) return BasicView(@This(), includes[0]);
            return MultiView(@This(), includes, excludes);
        }

        /// creates an optimized group for iterating components
        pub fn group(self: *@This(), comptime owned: anytype, comptime includes: anytype, comptime excludes: anytype) (if (owned.len == 0) BasicGroup(@This(), includes, excludes) else OwningGroup(@This(), owned, includes, excludes)) {
            std.debug.assert(@typeInfo(@TypeOf(owned)) == .@"struct");
            std.debug.assert(@typeInfo(@TypeOf(includes)) == .@"struct");
            std.debug.assert(@typeInfo(@TypeOf(excludes)) == .@"struct");
            std.debug.assert(owned.len + includes.len > 0);
            std.debug.assert(owned.len + includes.len + excludes.len >= 1);

            // create a unique hash to identify the group so that we can look it up
            const hash = comptime hashGroupTypes(owned, includes, excludes);

            for (self.groups.items) |_group| {
                if (_group.hash == hash) {
                    if (owned.len == 0) {
                        return BasicGroup(@This(), includes, excludes).init(self, @ptrCast(@alignCast(_group.pointer)));
                    }
                    var first_owned = self.assure(owned[0]);
                    return OwningGroup(@This(), owned, includes, excludes).init(self, @ptrCast(@alignCast(_group.pointer)), &first_owned.super);
                }
            }

            const _GroupData = GroupData(owned, includes, excludes);

            // we need to create a new GroupData
            var new_group_data = _GroupData.create(self.allocator, hash);

            // before adding the group we need to do some checks to make sure there arent other owning groups with the same types
            if (builtin.mode == .debug and owned.len > 0) {
                for (self.groups.items) |_group| {
                    if (_group.owned.len == 0) continue;

                    var overlapping: u8 = 0;
                    for (_group.owned) |_group_owned| {
                        if (std.mem.indexOfScalar(ComponentId, &comptime new_group_data.owned, _group_owned)) |_| overlapping += 1;
                    }

                    var sz: u8 = overlapping;
                    for (_group.includes) |_group_include| {
                        if (std.mem.indexOfScalar(ComponentId, &comptime new_group_data.includes, _group_include)) |_| sz += 1;
                    }
                    for (_group.excludes) |_group_exclude| {
                        if (std.mem.indexOfScalar(ComponentId, &comptime new_group_data.excludes, _group_exclude)) |_| sz += 1;
                    }

                    const check = overlapping == 0 or ((sz == new_group_data.data.size) or (sz == _group.size));
                    std.debug.assert(check);
                }
            }

            var maybe_valid_if: ?GroupMeta = null;
            var discard_if: ?GroupMeta = null;

            if (owned.len == 0) {
                self.groups.append(self.allocator, new_group_data.data) catch unreachable;
            } else {
                // if this is a group in a family, we may need to do an insert so get the insertion index first
                const maybe_index = new_group_data.findInsertionIndex(self.groups.items);

                // if there is a previous group in this family, we use it for inserting our discardIf calls
                if (new_group_data.findPreviousIndex(self.groups.items, maybe_index)) |prev| {
                    discard_if = self.groups.items[prev];
                }

                if (maybe_index) |index| {
                    maybe_valid_if = self.groups.items[index];
                    self.groups.insert(self.allocator, index, new_group_data.data) catch unreachable;
                } else {
                    self.groups.append(self.allocator, new_group_data.data) catch unreachable;
                }

                // update super on all owned Storages to be the max of size and their current super value
                inline for (owned) |t| {
                    var storage = self.assure(t);
                    storage.super = @max(storage.super, new_group_data.data.size);
                }
            }

            // wire up our listeners
            inline for (owned) |t| self.onConstruct(t).beforeBound(maybe_valid_if).connectBound(new_group_data, _GroupData.maybeValidIf);
            inline for (includes) |t| self.onConstruct(t).beforeBound(maybe_valid_if).connectBound(new_group_data, _GroupData.maybeValidIf);
            inline for (excludes) |t| self.onDestruct(t).beforeBound(maybe_valid_if).connectBound(new_group_data, _GroupData.maybeValidIf);

            inline for (owned) |t| self.onDestruct(t).beforeBound(discard_if).connectBound(new_group_data, _GroupData.discardIf);
            inline for (includes) |t| self.onDestruct(t).beforeBound(discard_if).connectBound(new_group_data, _GroupData.discardIf);
            inline for (excludes) |t| self.onConstruct(t).beforeBound(discard_if).connectBound(new_group_data, _GroupData.discardIf);

            // pre-fill the GroupData with any existing entitites that match
            if (owned.len == 0) {
                var view_instance = self.view(owned ++ includes, excludes);
                var view_iter = view_instance.entityIterator();
                while (view_iter.next()) |entity| {
                    new_group_data.entity_set.add(entity);
                }
            } else {
                // we cannot iterate backwards because we want to leave behind valid entities in case of owned types
                // ??? why not?
                var first_owned_storage = self.assure(owned[0]);
                for (first_owned_storage.data()) |entity| {
                    new_group_data.maybeValidIf(self, entity);
                }
                // for(auto *first = std::get<0>(cpools).data(), *last = first + std::get<0>(cpools).size(); first != last; ++first) {
                //     handler->template maybe_valid_if<std::tuple_element_t<0, std::tuple<std::decay_t<Owned>...>>>(*this, *first);
                // }
            }

            if (owned.len == 0) {
                return BasicGroup(@This(), includes, excludes).init(self, new_group_data);
            } else {
                var first_owned_storage = self.assure(owned[0]);
                return OwningGroup(@This(), owned, includes, excludes).init(self, new_group_data, &first_owned_storage.super);
            }
        }

        /// given the 3 group Types arrays, generates a (mostly) unique u64 hash. Simultaneously ensures there are no duped types between
        /// the 3 groups.
        inline fn hashGroupTypes(comptime owned: anytype, comptime includes: anytype, comptime excludes: anytype) u64 {
            comptime {
                for (owned) |t1| {
                    for (includes) |t2| {
                        std.debug.assert(t1 != t2);

                        for (excludes) |t3| {
                            std.debug.assert(t1 != t3);
                            std.debug.assert(t2 != t3);
                        }
                    }
                }

                const owned_str = concatTypes(owned);
                const includes_str = concatTypes(includes);
                const excludes_str = concatTypes(excludes);

                return utils.hashStringFnv(u64, owned_str ++ includes_str ++ excludes_str);
            }
        }

        /// expects a tuple of types. Convertes them to type names, sorts them then concatenates and returns the string.
        inline fn concatTypes(comptime types: anytype) []const u8 {
            comptime {
                if (types.len == 0) return "_";

                const impl = struct {
                    fn asc(_: void, lhs: []const u8, rhs: []const u8) bool {
                        return std.mem.lessThan(u8, lhs, rhs);
                    }
                };

                var names: [types.len][]const u8 = undefined;
                for (&names, 0..) |*name, i| {
                    name.* = @typeName(types[i]);
                }

                std.sort.pdq([]const u8, &names, {}, impl.asc);

                var res: []const u8 = "";
                for (names) |name| res = res ++ name;
                return res;
            }
        }
    };
}
