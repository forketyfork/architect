const std = @import("std");
const log = std.log.scoped(.markdown_parser);

pub const BlockKind = enum {
    heading,
    paragraph,
    list_item,
    blockquote,
    prompt_separator,
    table_row,
    code,
    horizontal_rule,
    blank,
    story_diff_header,
    story_diff_line,
    story_code_line,
};

pub const InlineStyle = enum {
    normal,
    bold,
    italic,
    strikethrough,
    code,
    link,
};

pub const StyledSpan = struct {
    text: []u8,
    style: InlineStyle,
    href: ?[]u8 = null,
    anchor_number: ?u8 = null,
};

pub const TaskState = enum {
    none,
    unchecked,
    checked,
};

pub const CodeLineKind = enum { context, add, remove };

pub const CodeBlockMeta = struct {
    file: ?[]const u8 = null,
    commit: ?[]const u8 = null,
    change_type: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

pub const ParseOptions = struct {
    story_mode: bool = false,
    document_mode: bool = false,
};

pub const SourceRange = struct { first: usize, last: usize };

pub const DisplayBlock = struct {
    source: ?SourceRange = null,
    kind: BlockKind,
    level: u8 = 0,
    ordered_index: ?usize = null,
    task_state: TaskState = .none,
    code_language: ?[]u8 = null,
    spans: []StyledSpan = &.{},
    code_line_kind: CodeLineKind = .context,
};

pub fn parse(allocator: std.mem.Allocator, input: []const u8) !std.ArrayList(DisplayBlock) {
    return parseWithOptions(allocator, input, .{});
}

pub fn parseStory(allocator: std.mem.Allocator, input: []const u8) !std.ArrayList(DisplayBlock) {
    return parseWithOptions(allocator, input, .{ .story_mode = true });
}

/// Parses a file for review. Each rendered block retains its inclusive, one-based
/// source range, independent of wrapping, repeated text or terminal heuristics.
pub fn parseDocument(allocator: std.mem.Allocator, input: []const u8) !std.ArrayList(DisplayBlock) {
    return parseWithOptions(allocator, input, .{ .document_mode = true });
}

fn parseWithOptions(allocator: std.mem.Allocator, input: []const u8, options: ParseOptions) !std.ArrayList(DisplayBlock) {
    var blocks = std.ArrayList(DisplayBlock).empty;
    errdefer freeBlocks(allocator, &blocks);
    if (input.len == 0) return blocks;

    var paragraph_lines = std.ArrayList([]const u8).empty;
    defer paragraph_lines.deinit(allocator);

    var in_code = false;
    var code_language: ?[]u8 = null;
    var is_story_diff = false;
    var story_diff_first_line = true;

    var line_number: usize = 0;
    var paragraph_start: usize = 1;
    var line_start: usize = 0;
    while (line_start < input.len) {
        line_number += 1;
        const first_new = blocks.items.len;
        defer if (options.document_mode) {
            for (blocks.items[first_new..]) |*block| {
                if (block.source == null) block.source = .{ .first = line_number, .last = line_number };
            }
        };
        const line_info = readLine(input, line_start);
        const line = trimRightSpaces(line_info.line);
        const next_start = line_info.next_start orelse input.len;

        if (in_code) {
            if (isFenceLine(line)) {
                in_code = false;
                if (code_language) |lang| allocator.free(lang);
                code_language = null;
                if (is_story_diff or (options.story_mode and !is_story_diff)) {
                    try blocks.append(allocator, .{ .kind = .blank });
                }
                is_story_diff = false;
            } else if (is_story_diff) {
                try appendStoryDiffLine(allocator, &blocks, line, &story_diff_first_line);
            } else if (options.story_mode) {
                try appendStoryCodeLine(allocator, &blocks, line);
            } else {
                var block = DisplayBlock{ .kind = .code };
                if (code_language) |lang| {
                    block.code_language = try allocator.dupe(u8, lang);
                }
                block.spans = try buildSingleSpan(allocator, line, .code);
                try blocks.append(allocator, block);
            }
            line_start = next_start;
            continue;
        }

        if (isFenceLine(line)) {
            try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
            in_code = true;
            const lang = parseFenceLanguage(line);
            if (options.story_mode and std.mem.eql(u8, lang, "story-diff")) {
                is_story_diff = true;
                story_diff_first_line = true;
                try blocks.append(allocator, .{ .kind = .blank });
            } else {
                if (options.story_mode) {
                    try blocks.append(allocator, .{ .kind = .blank });
                }
                if (lang.len > 0) {
                    code_language = try allocator.dupe(u8, lang);
                }
            }
            line_start = next_start;
            continue;
        }

        if (line.len == 0) {
            try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
            try blocks.append(allocator, .{ .kind = .blank });
            line_start = next_start;
            continue;
        }

        if (!options.story_mode and !options.document_mode) {
            if (std.mem.eql(u8, line, prompt_marker_line)) {
                try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
                try blocks.append(allocator, .{ .kind = .prompt_separator });
                line_start = next_start;
                continue;
            }

            const has_recent_prompt_separator = blocks.items.len > 0 and
                blocks.items[blocks.items.len - 1].kind == .prompt_separator;
            if (isPromptHeuristicLine(line) and !has_recent_prompt_separator) {
                try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
                try blocks.append(allocator, .{ .kind = .prompt_separator });
            }
        }

        if (isTableRowCandidate(line) and line_info.next_start != null) {
            const sep_info = readLine(input, line_info.next_start.?);
            if (isTableSeparatorLine(sep_info.line)) {
                try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);

                var table_lines = std.ArrayList([]const u8).empty;
                errdefer table_lines.deinit(allocator);
                try table_lines.append(allocator, line);

                var scan_start = sep_info.next_start orelse input.len;
                while (scan_start < input.len) {
                    const row_info = readLine(input, scan_start);
                    const row_line = trimRightSpaces(row_info.line);
                    if (row_line.len == 0 or !isTableRowCandidate(row_line) or isFenceLine(row_line)) break;
                    try table_lines.append(allocator, row_line);
                    scan_start = row_info.next_start orelse input.len;
                }

                const table_start = blocks.items.len;
                try appendTableBlocks(allocator, &blocks, table_lines.items);
                // The separator occupies a source line and a display block too.
                for (blocks.items[table_start..], line_number..) |*row, number| {
                    if (options.document_mode) row.source = .{ .first = number, .last = number };
                }
                line_number += table_lines.items.len;
                table_lines.deinit(allocator);
                line_start = scan_start;
                continue;
            }
        }

        if (parseHeading(line)) |heading| {
            try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
            var block = DisplayBlock{ .kind = .heading, .level = heading.level };
            block.spans = try parseInlineSpans(allocator, heading.text);
            try blocks.append(allocator, block);
            line_start = next_start;
            continue;
        }

        if (parseListItem(line)) |item| {
            try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
            var block = DisplayBlock{
                .kind = .list_item,
                .level = item.indent,
                .ordered_index = item.ordered_index,
                .task_state = item.task_state,
            };
            block.spans = try parseInlineSpans(allocator, item.text);
            try blocks.append(allocator, block);
            line_start = next_start;
            continue;
        }

        if (parseBlockquote(line)) |quote| {
            try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
            var block = DisplayBlock{ .kind = .blockquote, .level = quote.depth };
            block.spans = try parseInlineSpans(allocator, quote.text);
            try blocks.append(allocator, block);
            line_start = next_start;
            continue;
        }

        if (isHorizontalRule(line)) {
            try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
            try blocks.append(allocator, .{ .kind = .horizontal_rule });
            line_start = next_start;
            continue;
        }

        if (paragraph_lines.items.len == 0) paragraph_start = line_number;
        try paragraph_lines.append(allocator, line);
        if (!options.story_mode and !options.document_mode) {
            try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
        }
        line_start = next_start;
    }

    if (in_code and code_language != null) {
        allocator.free(code_language.?);
    }

    try flushParagraph(allocator, &blocks, &paragraph_lines, options, paragraph_start);
    return blocks;
}

pub fn freeBlocks(allocator: std.mem.Allocator, blocks: *std.ArrayList(DisplayBlock)) void {
    for (blocks.items) |block| {
        if (block.code_language) |lang| allocator.free(lang);
        freeStyledSpans(allocator, block.spans);
    }
    blocks.deinit(allocator);
    blocks.* = .empty;
}

pub fn freeStyledSpans(allocator: std.mem.Allocator, spans: []StyledSpan) void {
    for (spans) |span| {
        allocator.free(span.text);
        if (span.href) |href| allocator.free(href);
    }
    if (spans.len > 0) allocator.free(spans);
}

fn trimRightSpaces(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, " \t");
}

const LineInfo = struct {
    line: []const u8,
    next_start: ?usize,
};

fn readLine(input: []const u8, start: usize) LineInfo {
    const line_end = std.mem.indexOfScalarPos(u8, input, start, '\n') orelse input.len;
    const raw_line = std.mem.trimEnd(u8, input[start..line_end], "\r");
    const next_start: ?usize = if (line_end < input.len) line_end + 1 else null;
    return .{
        .line = raw_line,
        .next_start = next_start,
    };
}

fn isFenceLine(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    return std.mem.startsWith(u8, trimmed, "```");
}

fn parseFenceLanguage(line: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, "```")) return "";
    return std.mem.trim(u8, trimmed[3..], " \t");
}

fn isHorizontalRule(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len < 3) return false;

    const marker = trimmed[0];
    if (marker != '-' and marker != '*' and marker != '_') return false;

    for (trimmed) |ch| {
        if (ch != marker) return false;
    }
    return true;
}

const Heading = struct {
    level: u8,
    text: []const u8,
};

fn parseHeading(line: []const u8) ?Heading {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0 or trimmed[0] != '#') return null;

    var level: usize = 0;
    while (level < trimmed.len and trimmed[level] == '#') : (level += 1) {}
    if (level == 0 or level > 6) return null;
    if (level >= trimmed.len or trimmed[level] != ' ') return null;

    return .{
        .level = @intCast(level),
        .text = std.mem.trim(u8, trimmed[level + 1 ..], " \t"),
    };
}

const ListItem = struct {
    indent: u8,
    ordered_index: ?usize,
    task_state: TaskState,
    text: []const u8,
};

fn parseListItem(line: []const u8) ?ListItem {
    const leading = countLeadingSpaces(line);
    const indent_level: u8 = @intCast(@min(leading / 2, max_indent_level));
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len < 2) return null;

    if ((trimmed[0] == '-' or trimmed[0] == '*' or trimmed[0] == '+') and trimmed[1] == ' ') {
        const task = parseTaskState(std.mem.trim(u8, trimmed[2..], " \t"));
        return .{
            .indent = indent_level,
            .ordered_index = null,
            .task_state = task.state,
            .text = task.text,
        };
    }

    var pos: usize = 0;
    while (pos < trimmed.len and std.ascii.isDigit(trimmed[pos])) : (pos += 1) {}
    if (pos == 0 or pos + 1 >= trimmed.len) return null;

    const delimiter = trimmed[pos];
    if (delimiter != '.' and delimiter != ')') return null;
    if (trimmed[pos + 1] != ' ') return null;

    const idx = std.fmt.parseInt(usize, trimmed[0..pos], 10) catch return null;
    const task = parseTaskState(std.mem.trim(u8, trimmed[pos + 2 ..], " \t"));
    return .{
        .indent = indent_level,
        .ordered_index = idx,
        .task_state = task.state,
        .text = task.text,
    };
}

const ParsedTask = struct {
    state: TaskState,
    text: []const u8,
};

fn parseTaskState(text: []const u8) ParsedTask {
    if (text.len >= 4 and text[0] == '[' and (text[1] == ' ' or text[1] == 'x' or text[1] == 'X') and text[2] == ']' and text[3] == ' ') {
        return .{
            .state = if (text[1] == ' ') .unchecked else .checked,
            .text = std.mem.trim(u8, text[4..], " \t"),
        };
    }
    return .{ .state = .none, .text = text };
}

const BlockquoteLine = struct {
    depth: u8,
    text: []const u8,
};

fn parseBlockquote(line: []const u8) ?BlockquoteLine {
    var trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0 or trimmed[0] != '>') return null;

    var depth: usize = 0;
    while (trimmed.len > 0 and trimmed[0] == '>') {
        depth += 1;
        trimmed = trimmed[1..];
        trimmed = std.mem.trimStart(u8, trimmed, " \t");
    }

    return .{
        .depth = @intCast(@min(depth, 8)),
        .text = std.mem.trim(u8, trimmed, " \t"),
    };
}

fn countLeadingSpaces(line: []const u8) usize {
    var count: usize = 0;
    for (line) |ch| {
        if (ch == ' ') {
            count += 1;
        } else if (ch == '\t') {
            count += 4;
        } else {
            break;
        }
    }
    return count;
}

fn isTableRowCandidate(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    return trimmed.len > 0 and std.mem.indexOfScalar(u8, trimmed, '|') != null;
}

fn isPromptHeuristicLine(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len < 3) return false;

    if (std.mem.startsWith(u8, trimmed, "#") or
        std.mem.startsWith(u8, trimmed, "- ") or
        std.mem.startsWith(u8, trimmed, "* ") or
        std.mem.startsWith(u8, trimmed, ">") or
        std.mem.startsWith(u8, trimmed, "```") or
        std.mem.indexOfScalar(u8, trimmed, '|') != null)
    {
        return false;
    }

    if (std.mem.indexOf(u8, trimmed, "➭") != null) return true;

    const last = trimmed[trimmed.len - 1];
    if (last != '$' and last != '%' and last != '#') return false;

    return std.mem.indexOfScalar(u8, trimmed, '~') != null or
        std.mem.indexOfScalar(u8, trimmed, '/') != null or
        std.mem.indexOfScalar(u8, trimmed, '@') != null;
}

pub const max_table_columns: usize = 32;
pub const max_indent_level: u8 = 12;
const prompt_marker_line = "@@ARCH_PROMPT@@";

fn splitTableCellsFixed(line: []const u8, cells: *[max_table_columns][]const u8) usize {
    var inner = std.mem.trim(u8, line, " \t");
    if (inner.len == 0) return 0;
    if (inner[0] == '|') inner = inner[1..];
    if (inner.len > 0 and inner[inner.len - 1] == '|') inner = inner[0 .. inner.len - 1];
    if (inner.len == 0) {
        cells[0] = "";
        return 1;
    }

    var count: usize = 0;
    var start: usize = 0;
    while (start <= inner.len and count < max_table_columns) {
        const end = std.mem.indexOfScalarPos(u8, inner, start, '|') orelse inner.len;
        cells[count] = std.mem.trim(u8, inner[start..end], " \t");
        count += 1;
        if (end == inner.len) break;
        start = end + 1;
    }
    return count;
}

fn isTableSeparatorCell(cell: []const u8) bool {
    if (cell.len == 0) return false;

    var dash_count: usize = 0;
    for (cell) |ch| {
        switch (ch) {
            '-' => dash_count += 1,
            ':' => {},
            else => return false,
        }
    }
    return dash_count >= 3;
}

fn isTableSeparatorLine(line: []const u8) bool {
    if (!isTableRowCandidate(line)) return false;

    var cells: [max_table_columns][]const u8 = undefined;
    const cell_count = splitTableCellsFixed(line, &cells);
    if (cell_count == 0) return false;

    for (cells[0..cell_count]) |cell| {
        if (!isTableSeparatorCell(cell)) return false;
    }
    return true;
}

fn ensureColumnWidths(widths: *std.ArrayList(usize), allocator: std.mem.Allocator, target: usize) !void {
    while (widths.items.len < target) {
        try widths.append(allocator, 0);
    }
}

fn formatTableRowAlloc(allocator: std.mem.Allocator, cells: []const []const u8, widths: []const usize) ![]u8 {
    var total: usize = 1;
    for (widths) |width| total += 3 + width;

    const out = try allocator.alloc(u8, total);
    var pos: usize = 0;
    out[pos] = '|';
    pos += 1;

    for (widths, 0..) |width, idx| {
        const cell = if (idx < cells.len) cells[idx] else "";
        const pad = if (width > cell.len) width - cell.len else 0;

        out[pos] = ' ';
        pos += 1;
        if (cell.len > 0) {
            @memcpy(out[pos .. pos + cell.len], cell);
            pos += cell.len;
        }
        if (pad > 0) {
            @memset(out[pos .. pos + pad], ' ');
            pos += pad;
        }
        out[pos] = ' ';
        out[pos + 1] = '|';
        pos += 2;
    }

    return out;
}

fn formatTableSeparatorAlloc(allocator: std.mem.Allocator, widths: []const usize) ![]u8 {
    var total: usize = 1;
    for (widths) |width| total += 3 + @max(@as(usize, 3), width);

    const out = try allocator.alloc(u8, total);
    var pos: usize = 0;
    out[pos] = '|';
    pos += 1;

    for (widths) |width| {
        const dash_count = @max(@as(usize, 3), width);
        out[pos] = ' ';
        pos += 1;
        @memset(out[pos .. pos + dash_count], '-');
        pos += dash_count;
        out[pos] = ' ';
        out[pos + 1] = '|';
        pos += 2;
    }

    return out;
}

fn appendTableBlocks(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(DisplayBlock),
    rows: []const []const u8,
) !void {
    if (rows.len == 0) return;

    var widths = std.ArrayList(usize).empty;
    defer widths.deinit(allocator);

    var cells: [max_table_columns][]const u8 = undefined;

    for (rows) |row| {
        const cell_count = splitTableCellsFixed(row, &cells);
        try ensureColumnWidths(&widths, allocator, cell_count);
        for (cells[0..cell_count], 0..) |cell, idx| {
            widths.items[idx] = @max(widths.items[idx], cell.len);
        }
    }

    var row_idx: usize = 0;
    while (row_idx < rows.len) : (row_idx += 1) {
        const cell_count = splitTableCellsFixed(rows[row_idx], &cells);
        const formatted = try formatTableRowAlloc(allocator, cells[0..cell_count], widths.items);
        errdefer allocator.free(formatted);
        var row_block = DisplayBlock{ .kind = .table_row };
        row_block.spans = try buildSingleSpan(allocator, formatted, .normal);
        allocator.free(formatted);
        try blocks.append(allocator, row_block);

        if (row_idx == 0) {
            const separator = try formatTableSeparatorAlloc(allocator, widths.items);
            errdefer allocator.free(separator);
            var separator_block = DisplayBlock{ .kind = .table_row };
            separator_block.spans = try buildSingleSpan(allocator, separator, .normal);
            allocator.free(separator);
            try blocks.append(allocator, separator_block);
        }
    }
}

fn flushParagraph(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(DisplayBlock),
    paragraph_lines: *std.ArrayList([]const u8),
    options: ParseOptions,
    paragraph_start: usize,
) !void {
    if (paragraph_lines.items.len == 0) return;

    if (options.story_mode) {
        for (paragraph_lines.items) |para_line| {
            var block = DisplayBlock{ .kind = .paragraph };
            block.spans = try parseStoryInlineSpans(allocator, para_line);
            try blocks.append(allocator, block);
        }
    } else {
        var joined = std.ArrayList(u8).empty;
        defer joined.deinit(allocator);

        for (paragraph_lines.items, 0..) |para_line, idx| {
            if (idx > 0) {
                try joined.append(allocator, ' ');
            }
            try joined.appendSlice(allocator, para_line);
        }

        var block = DisplayBlock{ .kind = .paragraph };
        if (options.document_mode) block.source = .{ .first = paragraph_start, .last = paragraph_start + paragraph_lines.items.len - 1 };
        block.spans = try parseInlineSpans(allocator, joined.items);
        try blocks.append(allocator, block);
    }
    paragraph_lines.clearRetainingCapacity();
}

fn buildSingleSpan(allocator: std.mem.Allocator, text: []const u8, style: InlineStyle) ![]StyledSpan {
    var spans = std.ArrayList(StyledSpan).empty;
    errdefer {
        for (spans.items) |span| allocator.free(span.text);
        spans.deinit(allocator);
    }

    try appendSpan(&spans, allocator, text, style);
    return spans.toOwnedSlice(allocator);
}

pub fn parseInlineSpans(allocator: std.mem.Allocator, text: []const u8) ![]StyledSpan {
    var spans = std.ArrayList(StyledSpan).empty;
    errdefer {
        for (spans.items) |span| {
            allocator.free(span.text);
            if (span.href) |href| allocator.free(href);
        }
        spans.deinit(allocator);
    }

    var i: usize = 0;
    while (i < text.len) {
        if (parseMarkdownLinkAt(text, i)) |link| {
            try appendSpanWithHref(&spans, allocator, link.label, .link, link.href);
            i = link.next_index;
            continue;
        }

        if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            if (std.mem.indexOfPos(u8, text, i + 2, "~~")) |end| {
                try appendSpan(&spans, allocator, text[i + 2 .. end], .strikethrough);
                i = end + 2;
                continue;
            }
        }

        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                try appendSpan(&spans, allocator, text[i + 2 .. end], .bold);
                i = end + 2;
                continue;
            }
        }

        if (text[i] == '*') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '*')) |end| {
                try appendSpan(&spans, allocator, text[i + 1 .. end], .italic);
                i = end + 1;
                continue;
            }
        }

        if (text[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                try appendSpan(&spans, allocator, text[i + 1 .. end], .code);
                i = end + 1;
                continue;
            }
        }

        const next_special = findNextInlineMarker(text, i + 1) orelse text.len;
        try appendSpan(&spans, allocator, text[i..next_special], .normal);
        i = next_special;
    }

    if (spans.items.len == 0) {
        try appendSpan(&spans, allocator, "", .normal);
    }

    return spans.toOwnedSlice(allocator);
}

fn findNextInlineMarker(text: []const u8, from: usize) ?usize {
    var i = from;
    while (i < text.len) : (i += 1) {
        if (text[i] == '*' or text[i] == '`' or text[i] == '~' or text[i] == '[') return i;
    }
    return null;
}

fn appendSpan(spans: *std.ArrayList(StyledSpan), allocator: std.mem.Allocator, text: []const u8, style: InlineStyle) !void {
    if (text.len == 0) return;
    try spans.append(allocator, .{
        .text = try allocator.dupe(u8, text),
        .style = style,
        .href = null,
    });
}

fn appendSpanWithHref(
    spans: *std.ArrayList(StyledSpan),
    allocator: std.mem.Allocator,
    text: []const u8,
    style: InlineStyle,
    href: []const u8,
) !void {
    if (text.len == 0 or href.len == 0) return;

    const text_dupe = try allocator.dupe(u8, text);
    errdefer allocator.free(text_dupe);
    const href_dupe = try allocator.dupe(u8, href);
    errdefer allocator.free(href_dupe);

    try spans.append(allocator, .{
        .text = text_dupe,
        .style = style,
        .href = href_dupe,
    });
}

const ParsedLink = struct {
    label: []const u8,
    href: []const u8,
    next_index: usize,
};

fn parseMarkdownLinkAt(text: []const u8, start: usize) ?ParsedLink {
    if (start >= text.len or text[start] != '[') return null;

    const close_label = std.mem.indexOfScalarPos(u8, text, start + 1, ']') orelse return null;
    if (close_label + 1 >= text.len or text[close_label + 1] != '(') return null;
    const close_href = std.mem.indexOfScalarPos(u8, text, close_label + 2, ')') orelse return null;

    const label = text[start + 1 .. close_label];
    const href = std.mem.trim(u8, text[close_label + 2 .. close_href], " \t");
    if (label.len == 0 or href.len == 0) return null;

    return .{
        .label = label,
        .href = href,
        .next_index = close_href + 1,
    };
}

// === Story-specific parsing helpers ===

fn parseStoryInlineSpans(allocator: std.mem.Allocator, text: []const u8) ![]StyledSpan {
    var spans = std.ArrayList(StyledSpan).empty;
    errdefer {
        for (spans.items) |span| {
            allocator.free(span.text);
            if (span.href) |href| allocator.free(href);
        }
        spans.deinit(allocator);
    }

    var pos: usize = 0;
    while (pos < text.len) {
        const next_anchor = findNextProseAnchor(text, pos);
        if (next_anchor) |anc| {
            if (anc.start > pos) {
                const segment_spans = try parseInlineSpans(allocator, text[pos..anc.start]);
                defer allocator.free(segment_spans);
                for (segment_spans) |span| try spans.append(allocator, span);
            }
            const anchor_text = try formatAnchorText(allocator, anc.number);
            try spans.append(allocator, .{
                .text = anchor_text,
                .style = .bold,
                .anchor_number = anc.number,
            });
            pos = anc.end;
        } else {
            if (pos < text.len) {
                const rest_spans = try parseInlineSpans(allocator, text[pos..]);
                defer allocator.free(rest_spans);
                for (rest_spans) |span| try spans.append(allocator, span);
            }
            break;
        }
    }

    return spans.toOwnedSlice(allocator);
}

const ProseAnchorMatch = struct {
    start: usize,
    end: usize,
    number: u8,
};

fn findNextProseAnchor(text: []const u8, from: usize) ?ProseAnchorMatch {
    var i = from;
    while (i + 5 <= text.len) : (i += 1) {
        if (std.mem.eql(u8, text[i..][0..3], "**[")) {
            const num_start = i + 3;
            var num_end = num_start;
            while (num_end < text.len and text[num_end] >= '0' and text[num_end] <= '9') : (num_end += 1) {}
            if (num_end > num_start and num_end + 3 <= text.len and std.mem.eql(u8, text[num_end..][0..3], "]**")) {
                const number = std.fmt.parseInt(u8, text[num_start..num_end], 10) catch |err| {
                    log.debug("skipping invalid anchor number: {}", .{err});
                    continue;
                };
                return .{ .start = i, .end = num_end + 3, .number = number };
            }
        }
    }
    return null;
}

fn formatAnchorText(allocator: std.mem.Allocator, number: u8) ![]u8 {
    var buf: [8]u8 = undefined;
    var pos: usize = 0;
    buf[pos] = ' ';
    pos += 1;
    if (number >= 100) {
        buf[pos] = '0' + number / 100;
        pos += 1;
    }
    if (number >= 10) {
        buf[pos] = '0' + (number / 10) % 10;
        pos += 1;
    }
    buf[pos] = '0' + number % 10;
    pos += 1;
    buf[pos] = ' ';
    pos += 1;
    return allocator.dupe(u8, buf[0..pos]);
}

fn appendStoryDiffLine(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(DisplayBlock),
    line: []const u8,
    first_line: *bool,
) !void {
    if (first_line.*) {
        first_line.* = false;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "<!--") and std.mem.endsWith(u8, trimmed, "-->")) {
            const json_start: usize = 4;
            const json_end = trimmed.len - 3;
            if (json_start < json_end) {
                const json_str = std.mem.trim(u8, trimmed[json_start..json_end], " ");
                const meta = parseMetaJson(json_str);
                try appendDiffHeaderBlock(allocator, blocks, meta);
            }
            return;
        }
    }

    const kind: CodeLineKind = if (line.len > 0 and line[0] == '+')
        .add
    else if (line.len > 0 and line[0] == '-')
        .remove
    else
        .context;

    const ref_result = stripCodeRef(line);
    var block = DisplayBlock{ .kind = .story_diff_line, .code_line_kind = kind };
    block.spans = try buildCodeSpansWithAnchor(allocator, ref_result.text, ref_result.ref_number);
    try blocks.append(allocator, block);
}

fn appendStoryCodeLine(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(DisplayBlock),
    line: []const u8,
) !void {
    const ref_result = stripCodeRef(line);
    var block = DisplayBlock{ .kind = .story_code_line };
    block.spans = try buildCodeSpansWithAnchor(allocator, ref_result.text, ref_result.ref_number);
    try blocks.append(allocator, block);
}

fn buildCodeSpansWithAnchor(allocator: std.mem.Allocator, text: []const u8, ref_number: ?u8) ![]StyledSpan {
    var spans = std.ArrayList(StyledSpan).empty;
    errdefer {
        for (spans.items) |span| allocator.free(span.text);
        spans.deinit(allocator);
    }

    try appendSpan(&spans, allocator, text, .code);

    if (ref_number) |num| {
        try appendSpan(&spans, allocator, " ", .code);
        const anchor_text = try formatAnchorText(allocator, num);
        try spans.append(allocator, .{
            .text = anchor_text,
            .style = .bold,
            .anchor_number = num,
        });
    }

    return spans.toOwnedSlice(allocator);
}

fn appendDiffHeaderBlock(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(DisplayBlock),
    meta: CodeBlockMeta,
) !void {
    if (meta.file == null and meta.description == null) return;

    var buf: [512]u8 = undefined;
    var buf_pos: usize = 0;

    if (meta.file) |file| {
        const copy_len = @min(file.len, buf.len - buf_pos);
        @memcpy(buf[buf_pos..][0..copy_len], file[0..copy_len]);
        buf_pos += copy_len;
    }

    if (meta.file != null and meta.description != null) {
        const sep = " \xe2\x80\x94 "; // " — " UTF-8
        const sep_len = @min(sep.len, buf.len - buf_pos);
        @memcpy(buf[buf_pos..][0..sep_len], sep[0..sep_len]);
        buf_pos += sep_len;
    }

    if (meta.description) |desc| {
        const copy_len = @min(desc.len, buf.len - buf_pos);
        @memcpy(buf[buf_pos..][0..copy_len], desc[0..copy_len]);
        buf_pos += copy_len;
    }

    if (buf_pos == 0) return;

    var block = DisplayBlock{ .kind = .story_diff_header };
    block.spans = try buildSingleSpan(allocator, buf[0..buf_pos], .bold);
    try blocks.append(allocator, block);
}

const CodeRefResult = struct {
    text: []const u8,
    ref_number: ?u8,
};

fn stripCodeRef(line: []const u8) CodeRefResult {
    const trimmed = std.mem.trimEnd(u8, line, " \t\r");

    if (trimmed.len >= 13) { // minimum: <!--ref:N-->
        if (std.mem.endsWith(u8, trimmed, "-->")) {
            const marker = "<!--ref:";
            const search_start = if (trimmed.len > 30) trimmed.len - 30 else 0;
            if (std.mem.lastIndexOf(u8, trimmed[search_start..], marker)) |rel_pos| {
                const abs_pos = search_start + rel_pos;
                const num_start = abs_pos + marker.len;
                const num_end = trimmed.len - 3; // before -->
                if (num_end > num_start) {
                    const num = std.fmt.parseInt(u8, trimmed[num_start..num_end], 10) catch {
                        return .{ .text = line, .ref_number = null };
                    };
                    const stripped = std.mem.trimEnd(u8, trimmed[0..abs_pos], " \t");
                    return .{ .text = stripped, .ref_number = num };
                }
            }
        }
    }

    return .{ .text = line, .ref_number = null };
}

fn parseMetaJson(json_str: []const u8) CodeBlockMeta {
    var meta = CodeBlockMeta{};
    meta.file = extractJsonString(json_str, "file");
    meta.commit = extractJsonString(json_str, "commit");
    meta.change_type = extractJsonString(json_str, "type");
    meta.description = extractJsonString(json_str, "description");
    return meta;
}

fn extractJsonString(json: []const u8, key: []const u8) ?[]const u8 {
    var needle_buf: [128]u8 = undefined;
    if (key.len + 3 > needle_buf.len) return null;
    needle_buf[0] = '"';
    @memcpy(needle_buf[1..][0..key.len], key);
    needle_buf[1 + key.len] = '"';
    const needle = needle_buf[0 .. key.len + 2];

    const key_pos = std.mem.indexOf(u8, json, needle) orelse return null;
    var pos = key_pos + needle.len;

    while (pos < json.len and (json[pos] == ' ' or json[pos] == ':')) : (pos += 1) {}

    if (pos >= json.len or json[pos] != '"') return null;
    pos += 1;

    const value_start = pos;
    while (pos < json.len) {
        if (json[pos] == '\\' and pos + 1 < json.len) {
            pos += 2;
            continue;
        }
        if (json[pos] == '"') break;
        pos += 1;
    }

    if (pos >= json.len) return null;
    return json[value_start..pos];
}

test "parser handles headings and inline styles" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "# Heading\n\nParagraph with **bold** and *italic* and ~~strike~~ and `code`.\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 3), blocks.items.len);
    try std.testing.expectEqual(BlockKind.heading, blocks.items[0].kind);
    try std.testing.expectEqual(@as(u8, 1), blocks.items[0].level);

    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[2].kind);
    var saw_bold = false;
    var saw_italic = false;
    var saw_strike = false;
    var saw_code = false;
    for (blocks.items[2].spans) |span| {
        if (span.style == .bold) saw_bold = true;
        if (span.style == .italic) saw_italic = true;
        if (span.style == .strikethrough) saw_strike = true;
        if (span.style == .code) saw_code = true;
    }
    try std.testing.expect(saw_bold);
    try std.testing.expect(saw_italic);
    try std.testing.expect(saw_strike);
    try std.testing.expect(saw_code);
}

test "parser handles fenced code blocks" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "```zig\nconst x = 1;\nconst y = 2;\n```\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 2), blocks.items.len);
    try std.testing.expectEqual(BlockKind.code, blocks.items[0].kind);
    try std.testing.expectEqualStrings("zig", blocks.items[0].code_language.?);
    try std.testing.expectEqualStrings("const x = 1;", blocks.items[0].spans[0].text);
}

test "parser handles lists and blockquotes" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "- one\n  - two\n1. first\n> quote\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 4), blocks.items.len);
    try std.testing.expectEqual(BlockKind.list_item, blocks.items[0].kind);
    try std.testing.expectEqual(@as(u8, 0), blocks.items[0].level);
    try std.testing.expectEqual(@as(?usize, null), blocks.items[0].ordered_index);
    try std.testing.expectEqual(TaskState.none, blocks.items[0].task_state);

    try std.testing.expectEqual(BlockKind.list_item, blocks.items[1].kind);
    try std.testing.expectEqual(@as(u8, 1), blocks.items[1].level);

    try std.testing.expectEqual(BlockKind.list_item, blocks.items[2].kind);
    try std.testing.expectEqual(@as(?usize, 1), blocks.items[2].ordered_index);

    try std.testing.expectEqual(BlockKind.blockquote, blocks.items[3].kind);
}

test "parser handles task checkboxes and markdown links" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "- [ ] unchecked task\n- [x] checked task\n\n[Architect](https://example.com)\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 4), blocks.items.len);
    try std.testing.expectEqual(BlockKind.list_item, blocks.items[0].kind);
    try std.testing.expectEqual(TaskState.unchecked, blocks.items[0].task_state);
    try std.testing.expectEqualStrings("unchecked task", blocks.items[0].spans[0].text);

    try std.testing.expectEqual(BlockKind.list_item, blocks.items[1].kind);
    try std.testing.expectEqual(TaskState.checked, blocks.items[1].task_state);
    try std.testing.expectEqualStrings("checked task", blocks.items[1].spans[0].text);

    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[3].kind);
    try std.testing.expectEqual(@as(usize, 1), blocks.items[3].spans.len);
    try std.testing.expectEqual(InlineStyle.link, blocks.items[3].spans[0].style);
    try std.testing.expectEqualStrings("Architect", blocks.items[3].spans[0].text);
    try std.testing.expectEqualStrings("https://example.com", blocks.items[3].spans[0].href.?);
}

test "parser handles horizontal rule and plain text" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "plain text\n---\nmore text\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 3), blocks.items.len);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[0].kind);
    try std.testing.expectEqual(BlockKind.horizontal_rule, blocks.items[1].kind);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[2].kind);
}

test "parser handles markdown tables" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "| Name | Value |\n| --- | --- |\n| alpha | beta |\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 3), blocks.items.len);
    try std.testing.expectEqual(BlockKind.table_row, blocks.items[0].kind);
    try std.testing.expectEqual(BlockKind.table_row, blocks.items[1].kind);
    try std.testing.expectEqual(BlockKind.table_row, blocks.items[2].kind);
    try std.testing.expect(std.mem.startsWith(u8, blocks.items[0].spans[0].text, "| Name"));
    try std.testing.expect(std.mem.indexOf(u8, blocks.items[2].spans[0].text, "alpha") != null);
}

test "parser handles empty input" {
    const allocator = std.testing.allocator;

    var blocks = try parse(allocator, "");
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 0), blocks.items.len);
}

test "parser preserves hard line breaks and emits prompt separators" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "{13:36}~/dev/github/forketyfork ➭\n{13:52}~/dev/github/forketyfork ➭\n{13:52}~/dev/github/forketyfork ➭\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 6), blocks.items.len);
    try std.testing.expectEqual(BlockKind.prompt_separator, blocks.items[0].kind);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[1].kind);
    try std.testing.expectEqual(BlockKind.prompt_separator, blocks.items[2].kind);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[3].kind);
    try std.testing.expectEqual(BlockKind.prompt_separator, blocks.items[4].kind);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[5].kind);
    try std.testing.expect(std.mem.indexOf(u8, blocks.items[1].spans[0].text, "{13:36}") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocks.items[3].spans[0].text, "{13:52}") != null);
}

test "parser emits single prompt separator for OSC marker plus prompt line" {
    const allocator = std.testing.allocator;

    var blocks = try parse(
        allocator,
        "hello\n@@ARCH_PROMPT@@\n{14:28}~/dev/github/forketyfork ➭ echo hi\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 3), blocks.items.len);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[0].kind);
    try std.testing.expectEqual(BlockKind.prompt_separator, blocks.items[1].kind);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[2].kind);
}

test "story mode parses story-diff blocks with metadata" {
    const allocator = std.testing.allocator;

    var blocks = try parseStory(
        allocator,
        "# Title\n\nSome prose.\n\n```story-diff\n<!-- {\"file\": \"main.zig\", \"description\": \"add feature\"} -->\n+new line\n-old line\n context\n```\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(BlockKind.heading, blocks.items[0].kind);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[2].kind);

    var found_header = false;
    var add_count: usize = 0;
    var remove_count: usize = 0;
    var context_count: usize = 0;
    for (blocks.items) |block| {
        switch (block.kind) {
            .story_diff_header => {
                found_header = true;
                try std.testing.expect(std.mem.indexOf(u8, block.spans[0].text, "main.zig") != null);
            },
            .story_diff_line => {
                switch (block.code_line_kind) {
                    .add => add_count += 1,
                    .remove => remove_count += 1,
                    .context => context_count += 1,
                }
            },
            else => {},
        }
    }
    try std.testing.expect(found_header);
    try std.testing.expectEqual(@as(usize, 1), add_count);
    try std.testing.expectEqual(@as(usize, 1), remove_count);
    try std.testing.expectEqual(@as(usize, 1), context_count);
}

test "story mode parses prose anchors as inline spans" {
    const allocator = std.testing.allocator;

    var blocks = try parseStory(
        allocator,
        "The function **[1]** is important.\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 1), blocks.items.len);
    try std.testing.expectEqual(BlockKind.paragraph, blocks.items[0].kind);
    var found_anchor = false;
    for (blocks.items[0].spans) |span| {
        if (span.anchor_number) |num| {
            found_anchor = true;
            try std.testing.expectEqual(@as(u8, 1), num);
            try std.testing.expectEqualStrings(" 1 ", span.text);
        }
    }
    try std.testing.expect(found_anchor);
}

test "story mode parses code ref annotations as inline spans" {
    const allocator = std.testing.allocator;

    var blocks = try parseStory(
        allocator,
        "```story-diff\n+const x = 1; <!--ref:1-->\n```\n",
    );
    defer freeBlocks(allocator, &blocks);

    var found_diff_line = false;
    for (blocks.items) |block| {
        if (block.kind == .story_diff_line) {
            found_diff_line = true;
            try std.testing.expect(std.mem.indexOf(u8, block.spans[0].text, "ref") == null);
            var found_anchor = false;
            for (block.spans) |span| {
                if (span.anchor_number) |num| {
                    found_anchor = true;
                    try std.testing.expectEqual(@as(u8, 1), num);
                    try std.testing.expectEqualStrings(" 1 ", span.text);
                }
            }
            try std.testing.expect(found_anchor);
        }
    }
    try std.testing.expect(found_diff_line);
}

test "story mode parses regular code blocks as story_code_line" {
    const allocator = std.testing.allocator;

    var blocks = try parseStory(
        allocator,
        "```zig\nconst x = 1;\n```\n",
    );
    defer freeBlocks(allocator, &blocks);

    var found_code = false;
    for (blocks.items) |block| {
        if (block.kind == .story_code_line) {
            found_code = true;
            try std.testing.expectEqualStrings("const x = 1;", block.spans[0].text);
        }
    }
    try std.testing.expect(found_code);
}

test "story mode skips prompt separators" {
    const allocator = std.testing.allocator;

    var blocks = try parseStory(
        allocator,
        "@@ARCH_PROMPT@@\nsome text\n",
    );
    defer freeBlocks(allocator, &blocks);

    for (blocks.items) |block| {
        try std.testing.expect(block.kind != .prompt_separator);
    }
}

test "story mode handles inline markdown in prose" {
    const allocator = std.testing.allocator;

    var blocks = try parseStory(
        allocator,
        "Text with **bold** and [link](https://example.com).\n",
    );
    defer freeBlocks(allocator, &blocks);

    try std.testing.expectEqual(@as(usize, 1), blocks.items.len);
    var saw_bold = false;
    var saw_link = false;
    for (blocks.items[0].spans) |span| {
        if (span.style == .bold) saw_bold = true;
        if (span.style == .link) saw_link = true;
    }
    try std.testing.expect(saw_bold);
    try std.testing.expect(saw_link);
}
