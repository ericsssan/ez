//! Loop guard for walks over type declarations that can lead back to themselves.
//!
//! A walk enters the node it is about to expand: an alias body, a constraint,
//! an interface or class. The answer for that node has to depend on the node
//! alone for the length of one walk. Meeting it again while it is being
//! expanded would repeat the same steps forever, so the caller gets
//! `circular` instead. A node that already has an answer is not expanded again,
//! which keeps walks over heavily shared declarations linear.

const std = @import("std");
const NodeIndex = @import("es_parser").ast.NodeIndex;

pub fn Guard(comptime T: type) type {
    return KeyedGuard(NodeIndex, T);
}

/// For a walk whose answer depends on more than the node, such as its depth.
pub fn KeyedGuard(comptime Key: type, comptime T: type) type {
    return struct {
        /// The answer for each node entered, null while it is being expanded.
        nodes: std.AutoHashMapUnmanaged(Key, ?T) = .empty,
        /// Nodes being expanded. The answers are dropped when it returns to 0.
        depth: u32 = 0,

        const Self = @This();

        /// Returns null when the caller should expand `node` and pass the
        /// answer to `leave`; otherwise the answer to use instead.
        pub fn enter(self: *Self, gpa: std.mem.Allocator, node: Key, circular: T) ?T {
            const entry = self.nodes.getOrPut(gpa, node) catch return circular;
            if (entry.found_existing) return entry.value_ptr.* orelse circular;
            entry.value_ptr.* = null;
            self.depth += 1;
            return null;
        }

        pub fn leave(self: *Self, gpa: std.mem.Allocator, node: Key, answer: T) T {
            self.depth -= 1;
            if (self.depth == 0) {
                self.nodes.clearAndFree(gpa);
            } else {
                self.nodes.getPtr(node).?.* = answer;
            }
            return answer;
        }
    };
}
