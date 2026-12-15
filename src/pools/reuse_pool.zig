const std = @import("std");
const Allocator = std.mem.Allocator;

/// A pool of objects that keep their allocations between uses: `release` resets an object
/// instead of destroying it. `Ops` provides `init(Allocator) T`, `reset(*T)` and
/// `deinit(*T)`. Not thread-safe.
pub fn ReusePool(comptime T: type, comptime Ops: type) type {
    return struct {
        allocator: Allocator,
        free: ?*Node = null,
        free_count: usize = 0,
        /// Every node, so `deinit` also frees objects still in use and `prune` can unlink one.
        all: std.DoublyLinkedList = .{},
        in_use: usize = 0,
        /// The most objects in use at once since the last `prune`.
        peak: usize = 0,

        const Self = @This();

        const Node = struct {
            value: T,
            next_free: ?*Node,
            all_node: std.DoublyLinkedList.Node,
        };

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn initPreheated(allocator: Allocator, count: usize) Allocator.Error!Self {
            var pool = init(allocator);
            errdefer pool.deinit();
            for (0..count) |_| {
                const node = try pool.newNode();
                node.next_free = pool.free;
                pool.free = node;
                pool.free_count += 1;
            }
            return pool;
        }

        pub fn deinit(self: *Self) void {
            while (self.all.popFirst()) |link| {
                const node: *Node = @fieldParentPtr("all_node", link);
                Ops.deinit(&node.value);
                self.allocator.destroy(node);
            }
            self.* = undefined;
        }

        pub fn acquire(self: *Self) Allocator.Error!*T {
            const node = if (self.free) |node| blk: {
                self.free = node.next_free;
                self.free_count -= 1;
                break :blk node;
            } else try self.newNode();
            self.in_use += 1;
            self.peak = @max(self.peak, self.in_use);
            return &node.value;
        }

        pub fn release(self: *Self, value: *T) void {
            Ops.reset(value);
            const node: *Node = @fieldParentPtr("value", value);
            node.next_free = self.free;
            self.free = node;
            self.free_count += 1;
            self.in_use -= 1;
        }

        /// Destroys the free objects beyond what the busiest moment since the last call needed,
        /// keeping at least `floor` objects in all, and starts a new window. Returns how many were
        /// destroyed. The most recently released survive: they are the likeliest to be in cache.
        pub fn prune(self: *Self, floor: usize) usize {
            const keep_free = @max(floor, self.peak) -| self.in_use;
            self.peak = self.in_use;
            if (self.free_count <= keep_free) return 0;

            var link: *?*Node = &self.free;
            for (0..keep_free) |_| link = &link.*.?.next_free;
            var it = link.*;
            link.* = null;

            const destroyed = self.free_count - keep_free;
            self.free_count = keep_free;
            while (it) |node| {
                it = node.next_free;
                self.all.remove(&node.all_node);
                Ops.deinit(&node.value);
                self.allocator.destroy(node);
            }
            return destroyed;
        }

        fn newNode(self: *Self) Allocator.Error!*Node {
            const node = try self.allocator.create(Node);
            node.* = .{ .value = Ops.init(self.allocator), .next_free = null, .all_node = .{} };
            self.all.prepend(&node.all_node);
            return node;
        }
    };
}

/// `Ops` for objects the pool only allocates: they own nothing, and come back holding whatever
/// their last user left.
pub fn Plain(comptime T: type) type {
    return struct {
        pub fn init(_: Allocator) T {
            return undefined;
        }
        pub fn reset(_: *T) void {}
        pub fn deinit(_: *T) void {}
    };
}

const testing = std.testing;

const Item = struct {
    list: std.ArrayList(u8) = .empty,
    allocator: Allocator,

    fn init(allocator: Allocator) @This() {
        return .{ .allocator = allocator };
    }
    fn reset(item: *@This()) void {
        item.list.clearRetainingCapacity();
    }
    fn deinit(item: *@This()) void {
        item.list.deinit(item.allocator);
    }
};

test "released objects are reset and handed out again" {
    var pool = try ReusePool(Item, Item).initPreheated(testing.allocator, 1);
    defer pool.deinit();

    const first = try pool.acquire();
    try first.list.appendSlice(first.allocator, "hello");
    const capacity = first.list.capacity;
    pool.release(first);

    const again = try pool.acquire();
    try testing.expectEqual(first, again);
    try testing.expectEqual(@as(usize, 0), again.list.items.len);
    try testing.expectEqual(capacity, again.list.capacity);

    // Not released: deinit frees it anyway.
    _ = try pool.acquire();
}

test "prune keeps what the busiest moment of the window needed" {
    var pool = try ReusePool(Item, Item).initPreheated(testing.allocator, 2);
    defer pool.deinit();

    var items: [10]*Item = undefined;
    for (&items) |*item| item.* = try pool.acquire();
    for (items[6..]) |item| {
        try item.list.appendSlice(item.allocator, "x");
        pool.release(item);
    }

    // In use: 6, free: 4, peak: 10. Nothing goes in the window that saw the peak.
    try testing.expectEqual(@as(usize, 0), pool.prune(2));
    try testing.expectEqual(@as(usize, 4), pool.free_count);

    // The next window peaked at 6: the 4 free objects are no longer needed.
    try testing.expectEqual(@as(usize, 4), pool.prune(2));
    try testing.expectEqual(@as(usize, 0), pool.free_count);
    try testing.expectEqual(@as(usize, 6), pool.all.len());

    for (items[0..6]) |item| pool.release(item);
    // This window still had all 6 in use; the next one had none, but the floor stays.
    try testing.expectEqual(@as(usize, 0), pool.prune(2));
    try testing.expectEqual(@as(usize, 4), pool.prune(2));
    try testing.expectEqual(@as(usize, 2), pool.free_count);
    try testing.expectEqual(@as(usize, 2), pool.all.len());
}

test "prune keeps the most recently released" {
    var pool = ReusePool(Item, Item).init(testing.allocator);
    defer pool.deinit();

    const a = try pool.acquire();
    const b = try pool.acquire();
    const c = try pool.acquire();
    pool.release(a);
    pool.release(b);
    pool.release(c);
    _ = pool.prune(0);

    try testing.expectEqual(@as(usize, 1), pool.prune(2));
    try testing.expectEqual(@as(usize, 2), pool.all.len());
    try testing.expectEqual(c, try pool.acquire());
    try testing.expectEqual(b, try pool.acquire());
}

test "plain objects are only allocated" {
    var pool = try ReusePool(u64, Plain(u64)).initPreheated(testing.allocator, 1);
    defer pool.deinit();

    const n = try pool.acquire();
    n.* = 42;
    pool.release(n);
    try testing.expectEqual(n, try pool.acquire());
}
