//! ASS subtitle format support: a faithful port of the `ass_parser` library
//! that bubblesub depends on, plus the helpers the editor uses on top of it.
//!
//! Layout mirrors the Python package:
//!
//! | Zig file | Python module |
//! |---|---|
//! | `color.zig` | `ass_color.py` |
//! | `event.zig` | `ass_event.py`, `ass_sections/ass_event_list.py` |
//! | `style.zig` | `ass_style.py`, `ass_sections/ass_style_list.py` |
//! | `key_value.zig` | `ass_sections/ass_key_value_mapping.py`, `ass_script_info.py`, `observable_mapping_mixin.py` |
//! | `string_table.zig` | `ass_sections/ass_string_table.py` |
//! | `list.zig` | `observable_sequence_mixin.py`, `observable_object_mixin.py`, `ass_sections/ass_base_tabular_section.py` |
//! | `tabular.zig` | `ass_sections/ass_base_tabular_section.py`, `ass_sections/const.py` |
//! | `file.zig` | `ass_file.py`, `reader.py`, `writer.py` |
//! | `util.zig` | `util.py` |
//! | `errors.zig` | `errors.py` |
//!
//! ## Deviations from the Python original
//!
//! * Python's observable mixins are replaced by [`util.Signal`](util.Signal)
//!   fields. Item lists broadcast the affected range (`Range{index, count}`)
//!   instead of the affected items, so listeners that want the items must read
//!   them from the list before the removal completes (the "about to be
//!   removed" signal still fires first).
//! * `AssEvent.index` is a plain field: it is 0 for detached events instead of
//!   raising `ValueError`. [`list.ItemList.getIndex`] tells whether an item
//!   belongs to a list.
//! * Python raises `KeyError` for missing table columns; missing columns are
//!   reported as a corrupt file here ("missing field \"Name\""), which matches
//!   how the reader already treats every other row problem.
//! * `AssFile` keeps its sections on the heap so that items can hold a stable
//!   parent pointer; use [`AssFile.init`] / [`AssFile.deinit`], never copy a
//!   populated `AssFile` by value.

const std = @import("std");

pub const errors = @import("errors.zig");
pub const util = @import("util.zig");
pub const tabular = @import("tabular.zig");
pub const list = @import("list.zig");

pub const Color = @import("color.zig").Color;
pub const Event = @import("event.zig").Event;
pub const EventList = @import("event.zig").EventList;
pub const Style = @import("style.zig").Style;
pub const StyleList = @import("style.zig").StyleList;
pub const KeyValueList = @import("key_value.zig").KeyValueList;
pub const script_info_name = @import("key_value.zig").script_info_name;
pub const StringTable = @import("string_table.zig").StringTable;
pub const StringTableRow = @import("string_table.zig").RowItem;

pub const file = @import("file.zig");
pub const AssFile = file.AssFile;
pub const ExtraSection = file.ExtraSection;
pub const ScriptInfo = file.ScriptInfo;

/// A range of items affected by an insertion or removal.
pub const Range = list.Range;
pub const EventHooks = @import("event.zig").EventHooks;

/// Explanation of the last parse failure.
pub const Diagnostic = errors.Diagnostic;
/// The parse error.
pub const Error = errors.Error;

pub const assTimestampToMs = util.assTimestampToMs;
pub const msToAssTimestamp = util.msToAssTimestamp;
pub const escapeAssTag = util.escapeAssTag;
pub const unescapeAssTag = util.unescapeAssTag;
pub const smartFloat = util.smartFloat;

/// The default `Format:` line of the events section.
pub const events_header_line = @import("event.zig").header_line;
/// The default `Format:` line of the styles section.
pub const styles_header_line = @import("style.zig").header_line;

pub fn read(gpa: std.mem.Allocator, text: []const u8, diag: ?*Diagnostic) AssFile.Error!AssFile {
    return AssFile.parse(gpa, text, diag);
}

pub fn write(ass_file: *const AssFile, w: *std.Io.Writer) std.Io.Writer.Error!void {
    return ass_file.write(w);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("color.zig");
    _ = @import("errors.zig");
    _ = @import("util.zig");
    _ = @import("tabular.zig");
    _ = @import("list.zig");
    _ = @import("event.zig");
    _ = @import("style.zig");
    _ = @import("key_value.zig");
    _ = @import("string_table.zig");
    _ = @import("file.zig");
    _ = @import("differential_test.zig");
}
