//! A link for host tests: frames go into and come out of two queues.

const std = @import("std");
const eth = @import("eth.zig");

pub const FakeLink = struct {
    pub const capacity = 32;

    const Queue = struct {
        bufs: [capacity][eth.max_frame]u8 = undefined,
        lens: [capacity]usize = @splat(0),
        head: usize = 0,
        count: usize = 0,

        fn push(self: *Queue, frame: []const u8) bool {
            if (self.count == capacity or frame.len > eth.max_frame) return false;
            const slot = (self.head + self.count) % capacity;
            @memcpy(self.bufs[slot][0..frame.len], frame);
            self.lens[slot] = frame.len;
            self.count += 1;
            return true;
        }

        fn front(self: *Queue) ?[]u8 {
            if (self.count == 0) return null;
            return self.bufs[self.head][0..self.lens[self.head]];
        }

        fn pop(self: *Queue) void {
            if (self.count == 0) return;
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
        }
    };

    in: Queue = .{},
    out: Queue = .{},

    pub fn send(self: *FakeLink, frame: []const u8) bool {
        return self.out.push(frame);
    }

    pub fn recv(self: *FakeLink) ?[]u8 {
        return self.in.front();
    }

    pub fn release(self: *FakeLink) void {
        self.in.pop();
    }

    /// Puts a frame in the receive queue.
    pub fn deliver(self: *FakeLink, frame: []const u8) bool {
        return self.in.push(frame);
    }

    /// The oldest sent frame. The slice stays good until `capacity` more frames are sent.
    pub fn take(self: *FakeLink) ?[]u8 {
        const frame = self.out.front() orelse return null;
        self.out.pop();
        return frame;
    }

    pub fn sentCount(self: *const FakeLink) usize {
        return self.out.count;
    }
};

test "frames come out in the order they go in" {
    var link: FakeLink = .{};
    try std.testing.expect(link.deliver("one"));
    try std.testing.expect(link.deliver("two"));
    try std.testing.expectEqualStrings("one", link.recv().?);
    try std.testing.expectEqualStrings("one", link.recv().?);
    link.release();
    try std.testing.expectEqualStrings("two", link.recv().?);
    link.release();
    try std.testing.expectEqual(null, link.recv());
}
