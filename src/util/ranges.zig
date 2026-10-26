//! Grouping of index lists into consecutive ranges
//! (port of `bubblesub/util.py:make_ranges`).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A run of consecutive indexes: `start` and the number of items `count`.
pub const Range = struct { start: usize, count: usize };

const Pair = struct { index: usize, value: usize };

/// Groups indexes together into a list of consecutive ranges.
///
/// This is a faithful port of the Python generator, including its handling of
/// duplicate indexes (which can produce overlapping runs):
///
/// ```python
/// items = list(enumerate(sorted(indexes)))
/// if reverse: items.reverse()
/// for _, group in itertools.groupby(items, lambda item: item[1] - item[0]):
///     elems = list(group)
///     if reverse: elems.reverse()
///     start_idx = elems[0][1]
///     end_idx = elems[-1][1]
///     yield (start_idx, end_idx + 1 - start_idx)
/// ```
pub fn makeRanges(gpa: Allocator, indexes: []const usize, reverse: bool) Allocator.Error![]Range {
    if (indexes.len == 0) return &.{};

    const sorted = try gpa.dupe(usize, indexes);
    defer gpa.free(sorted);
    std.mem.sort(usize, sorted, {}, std.sort.asc(usize));

    const items = try gpa.alloc(Pair, sorted.len);
    defer gpa.free(items);
    for (sorted, 0..) |value, index| items[index] = .{ .index = index, .value = value };
    if (reverse) std.mem.reverse(Pair, items);

    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(gpa);

    var run_start: usize = 0;
    while (run_start < items.len) {
        const key = keyOf(items[run_start]);
        var run_end = run_start + 1;
        while (run_end < items.len and keyOf(items[run_end]) == key) run_end += 1;
        const group = items[run_start..run_end];
        if (reverse) std.mem.reverse(Pair, group);
        const start_idx = group[0].value;
        const end_idx = group[group.len - 1].value;
        try out.append(gpa, .{ .start = start_idx, .count = end_idx + 1 - start_idx });
        run_start = run_end;
    }

    return out.toOwnedSlice(gpa);
}

/// The grouping key `item[1] - item[0]`; Python computes it in arbitrary
/// precision integers, so it can be negative (hence the signed type).
fn keyOf(pair: Pair) i64 {
    return @as(i64, @intCast(pair.value)) - @as(i64, @intCast(pair.index));
}

const testing = std.testing;

const Case = struct {
    indexes: []const usize,
    reverse: bool,
    expected: []const Range,
};

test "makeRanges matches the Python test cases" {
    const cases = [_]Case{
        .{ .indexes = &.{1}, .reverse = false, .expected = &.{.{ .start = 1, .count = 1 }} },
        .{ .indexes = &.{ 1, 2 }, .reverse = false, .expected = &.{.{ .start = 1, .count = 2 }} },
        .{ .indexes = &.{ 1, 2, 3 }, .reverse = false, .expected = &.{.{ .start = 1, .count = 3 }} },
        .{ .indexes = &.{ 1, 3 }, .reverse = false, .expected = &.{ .{ .start = 1, .count = 1 }, .{ .start = 3, .count = 1 } } },
        .{ .indexes = &.{ 1, 2, 3, 5 }, .reverse = false, .expected = &.{ .{ .start = 1, .count = 3 }, .{ .start = 5, .count = 1 } } },
        .{ .indexes = &.{ 1, 2, 3, 5, 6 }, .reverse = false, .expected = &.{ .{ .start = 1, .count = 3 }, .{ .start = 5, .count = 2 } } },
        .{ .indexes = &.{ 1, 2, 3, 5, 6, 8 }, .reverse = false, .expected = &.{ .{ .start = 1, .count = 3 }, .{ .start = 5, .count = 2 }, .{ .start = 8, .count = 1 } } },
        .{ .indexes = &.{ 5, 6, 8, 1, 2, 3 }, .reverse = false, .expected = &.{ .{ .start = 1, .count = 3 }, .{ .start = 5, .count = 2 }, .{ .start = 8, .count = 1 } } },
        .{ .indexes = &.{1}, .reverse = true, .expected = &.{.{ .start = 1, .count = 1 }} },
        .{ .indexes = &.{ 1, 2 }, .reverse = true, .expected = &.{.{ .start = 1, .count = 2 }} },
        .{ .indexes = &.{ 1, 2, 3 }, .reverse = true, .expected = &.{.{ .start = 1, .count = 3 }} },
        .{ .indexes = &.{ 1, 3 }, .reverse = true, .expected = &.{ .{ .start = 3, .count = 1 }, .{ .start = 1, .count = 1 } } },
        .{ .indexes = &.{ 1, 2, 3, 5 }, .reverse = true, .expected = &.{ .{ .start = 5, .count = 1 }, .{ .start = 1, .count = 3 } } },
        .{ .indexes = &.{ 1, 2, 3, 5, 6 }, .reverse = true, .expected = &.{ .{ .start = 5, .count = 2 }, .{ .start = 1, .count = 3 } } },
        .{ .indexes = &.{ 1, 2, 3, 5, 6, 8 }, .reverse = true, .expected = &.{ .{ .start = 8, .count = 1 }, .{ .start = 5, .count = 2 }, .{ .start = 1, .count = 3 } } },
        .{ .indexes = &.{ 5, 6, 8, 1, 2, 3 }, .reverse = true, .expected = &.{ .{ .start = 8, .count = 1 }, .{ .start = 5, .count = 2 }, .{ .start = 1, .count = 3 } } },
    };
    for (cases) |case| {
        const actual = try makeRanges(testing.allocator, case.indexes, case.reverse);
        defer testing.allocator.free(actual);
        try testing.expectEqualSlices(Range, case.expected, actual);
    }
}

test "makeRanges replicates Python's duplicate handling" {
    const cases = [_]Case{
        .{ .indexes = &.{ 1, 1 }, .reverse = false, .expected = &.{ .{ .start = 1, .count = 1 }, .{ .start = 1, .count = 1 } } },
        .{ .indexes = &.{ 1, 1, 2 }, .reverse = false, .expected = &.{ .{ .start = 1, .count = 1 }, .{ .start = 1, .count = 2 } } },
        .{ .indexes = &.{ 0, 0, 1 }, .reverse = true, .expected = &.{ .{ .start = 0, .count = 2 }, .{ .start = 0, .count = 1 } } },
        .{ .indexes = &.{ 0, 1, 1 }, .reverse = true, .expected = &.{ .{ .start = 1, .count = 1 }, .{ .start = 0, .count = 2 } } },
    };
    for (cases) |case| {
        const actual = try makeRanges(testing.allocator, case.indexes, case.reverse);
        defer testing.allocator.free(actual);
        try testing.expectEqualSlices(Range, case.expected, actual);
    }
}

test "makeRanges on an empty list yields nothing" {
    const actual = try makeRanges(testing.allocator, &.{}, false);
    defer testing.allocator.free(actual);
    try testing.expectEqual(@as(usize, 0), actual.len);
}

test "makeRanges does not mutate its input" {
    var indexes = [_]usize{ 5, 1, 3 };
    const actual = try makeRanges(testing.allocator, &indexes, false);
    defer testing.allocator.free(actual);
    try testing.expectEqualSlices(usize, &.{ 5, 1, 3 }, &indexes);
    try testing.expectEqualSlices(Range, &.{ .{ .start = 1, .count = 1 }, .{ .start = 3, .count = 1 }, .{ .start = 5, .count = 1 } }, actual);
}
