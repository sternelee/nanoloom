//! Subtitles: timed cues in output time, their look, wrapping and the SRT
//! format. Speech segments are grouped into readable cues; the canvas draws
//! the cue under the playhead, so preview and export match.
const std = @import("std");

pub const Cue = struct {
    start: f64,
    end: f64,
    text: []const u8,
};

pub const Position = enum {
    bottom,
    center,
    top,

    pub const all = [_]Position{ .bottom, .center, .top };

    pub fn label(p: Position) []const u8 {
        return switch (p) {
            .bottom => "Bottom",
            .center => "Center",
            .top => "Top",
        };
    }
};

pub const Font = enum {
    system,
    rounded,
    serif,
    mono,

    pub const all = [_]Font{ .system, .rounded, .serif, .mono };

    pub fn label(f: Font) []const u8 {
        return switch (f) {
            .system => "System",
            .rounded => "Rounded",
            .serif => "Serif",
            .mono => "Mono",
        };
    }
};

/// Preset subtitle text colors, and background colors.
pub const text_colors = [_]u24{ 0xffffff, 0x16140f, 0xf4d35e, 0xe8a33d, 0x7fd8ff, 0xff9aa2, 0x9be7a3, 0xd9c7ff };
pub const background_colors = [_]u24{ 0x000000, 0x16140f, 0x2a261e, 0x3b6fb0, 0xd2674f, 0xe8a33d, 0xffffff, 0xfaf8f3 };

pub const Style = struct {
    visible: bool = true,
    /// Burn the cues into the exported video (preview still shows them).
    burn_in: bool = true,
    font: Font = .system,
    font_size: f32 = 44,
    position: Position = .bottom,
    margin_bottom: f32 = 0.08,
    max_width: f32 = 0.82,
    color: u24 = 0xffffff,
    background: bool = true,
    background_color: u24 = 0x000000,
    background_opacity: f32 = 0.65,
    outline: bool = true,
    outline_color: u24 = 0x000000,
    bold: bool = true,
};

/// A raw speech segment (start, duration, text).
pub const SpeechSegment = struct {
    start: f64,
    duration: f64,
    text: []const u8,
};

pub fn hasCjk(s: []const u8) bool {
    var it = (std.unicode.Utf8View.init(s) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x2E80) return true;
    }
    return false;
}

fn isSentenceEnd(cp: u21) bool {
    return cp == '.' or cp == '!' or cp == '?' or cp == 0x3002 or cp == 0xFF01 or cp == 0xFF1F or cp == 0x2026;
}

fn isPunctuation(cp: u21) bool {
    return isSentenceEnd(cp) or cp == ',' or cp == ';' or cp == ':' or cp == 0xFF0C or cp == 0x3001 or cp == 0xFF1B or cp == 0xFF1A;
}

fn codeCount(s: []const u8) usize {
    var it = (std.unicode.Utf8View.init(s) catch return s.len).iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |_| n += 1;
    return n;
}

fn appendJoined(gpa: std.mem.Allocator, dst: *std.ArrayList(u8), next: []const u8) !void {
    if (next.len == 0) return;
    if (dst.items.len == 0) {
        try dst.appendSlice(gpa, next);
        return;
    }
    const last = dst.items[dst.items.len - 1];
    const first_cp = blk: {
        var it = (std.unicode.Utf8View.init(next) catch break :blk @as(u21, 0)).iterator();
        break :blk it.nextCodepoint() orelse 0;
    };
    const need_space = last < 0x80 and last != ' ' and last != '\n' and first_cp < 0x2E80 and !isPunctuation(first_cp) and !(last == '(' or last == '[' or last == '"' or last == '\'');
    if (need_space) try dst.append(gpa, ' ');
    try dst.appendSlice(gpa, next);
}

/// Breaks `text` into at most two readable lines: wider for Latin, shorter
/// for CJK. Newlines already in the text are kept.
pub fn wrap(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return gpa.dupe(u8, "");
    const cjk = hasCjk(trimmed);
    const limit: usize = if (cjk) 20 else 42;
    if (codeCount(trimmed) <= limit) return gpa.dupe(u8, trimmed);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var line_count: usize = 0;
    var line_cps: usize = 0;
    var last_space: ?usize = null;
    var it = (std.unicode.Utf8View.init(trimmed) catch return gpa.dupe(u8, trimmed)).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '\n') {
            line_count += 1;
            line_cps = 0;
            last_space = null;
            try out.appendSlice(gpa, "\n");
            continue;
        }
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch 0;
        if (line_cps >= limit and line_count < 1) {
            var broke = false;
            if (!cjk) {
                if (last_space) |sp| {
                    const tail = try gpa.dupe(u8, out.items[sp + 1 ..]);
                    defer gpa.free(tail);
                    out.shrinkRetainingCapacity(sp);
                    try out.appendSlice(gpa, "\n");
                    try out.appendSlice(gpa, tail);
                    line_cps = codeCount(tail);
                    line_count += 1;
                    last_space = null;
                    broke = true;
                }
            }
            if (!broke) {
                try out.appendSlice(gpa, "\n");
                line_count += 1;
                line_cps = 0;
                last_space = null;
            }
        }
        try out.appendSlice(gpa, enc[0..n]);
        if (cp == ' ') last_space = out.items.len - 1;
        line_cps += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Groups speech segments into cues of at most ~5 seconds / two lines.
pub fn groupSegments(gpa: std.mem.Allocator, segs: []const SpeechSegment) ![]Cue {
    var out: std.ArrayList(Cue) = .empty;
    errdefer {
        for (out.items) |c| gpa.free(c.text);
        out.deinit(gpa);
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var start: f64 = 0;
    var end: f64 = 0;
    var active = false;
    var last_end: f64 = 0;

    for (segs) |s| {
        const text = std.mem.trim(u8, s.text, " \t\r\n");
        if (text.len == 0) continue;
        const s_start = @max(0, s.start);
        const s_end = s_start + @max(0, s.duration);
        const gap = if (active) s_start - last_end else 0;
        const too_long = active and (s_end - start > 5.0 or codeCount(buf.items) >= @as(usize, if (hasCjk(buf.items)) 38 else 78));
        const ends_sentence = blk: {
            if (buf.items.len == 0) break :blk false;
            var it = (std.unicode.Utf8View.init(buf.items) catch break :blk false).iterator();
            var last: u21 = 0;
            while (it.nextCodepoint()) |cp| last = cp;
            break :blk isSentenceEnd(last);
        };
        if (active and (gap > 0.8 or too_long or ends_sentence)) {
            const wrapped = try wrap(gpa, buf.items);
            try out.append(gpa, .{ .start = start, .end = @max(end, start + 0.1), .text = wrapped });
            buf.clearRetainingCapacity();
            active = false;
        }
        if (!active) {
            start = s_start;
            end = s_end;
            active = true;
        } else end = @max(end, s_end);
        try appendJoined(gpa, &buf, text);
        last_end = s_end;
    }
    if (active and buf.items.len > 0) {
        const wrapped = try wrap(gpa, buf.items);
        try out.append(gpa, .{ .start = start, .end = @max(end, start + 0.1), .text = wrapped });
    }
    return out.toOwnedSlice(gpa);
}

pub fn cueAt(cues: []const Cue, t: f64) ?Cue {
    // Usually few cues; a linear scan is fine and handles unsorted edits.
    for (cues) |c| if (t >= c.start and t < c.end) return c;
    return null;
}

fn formatTime(buf: []u8, t: f64, comma: bool) []const u8 {
    const ms: u64 = @intFromFloat(@round(@max(0, t) * 1000));
    const h = ms / 3_600_000;
    const m = (ms / 60_000) % 60;
    const s = (ms / 1000) % 60;
    const rem = ms % 1000;
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}{s}{d:0>3}", .{ h, m, s, if (comma) "," else ".", rem }) catch "";
}

/// The cues as SRT.
pub fn toSrt(gpa: std.mem.Allocator, cues: []const Cue) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var b0: [32]u8 = undefined;
    var b1: [32]u8 = undefined;
    for (cues, 0..) |c, i| {
        if (c.text.len == 0) continue;
        const start = formatTime(&b0, c.start, true);
        const end = formatTime(&b1, c.end, true);
        const line = try std.fmt.allocPrint(gpa, "{d}\n{s} --> {s}\n{s}\n\n", .{ i + 1, start, end, c.text });
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}

/// The cues as WebVTT.
pub fn toVtt(gpa: std.mem.Allocator, cues: []const Cue) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "WEBVTT\n\n");
    var b0: [32]u8 = undefined;
    var b1: [32]u8 = undefined;
    for (cues) |c| {
        if (c.text.len == 0) continue;
        const start = formatTime(&b0, c.start, false);
        const end = formatTime(&b1, c.end, false);
        const line = try std.fmt.allocPrint(gpa, "{s} --> {s}\n{s}\n\n", .{ start, end, c.text });
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}

test "speech segments group into cues and SRT" {
    const gpa = std.testing.allocator;
    const segs = [_]SpeechSegment{
        .{ .start = 0.0, .duration = 0.4, .text = "Hello" },
        .{ .start = 0.45, .duration = 0.5, .text = "world." },
        .{ .start = 1.6, .duration = 0.4, .text = "Second" },
        .{ .start = 2.1, .duration = 0.5, .text = "line." },
    };
    const cues = try groupSegments(gpa, &segs);
    defer {
        for (cues) |c| gpa.free(c.text);
        gpa.free(cues);
    }
    try std.testing.expectEqual(@as(usize, 2), cues.len);
    try std.testing.expectEqualStrings("Hello world.", cues[0].text);
    try std.testing.expect(cues[0].end > 0.9 and cues[0].end < 1.0);
    try std.testing.expectEqualStrings("Second line.", cues[1].text);

    const srt = try toSrt(gpa, cues);
    defer gpa.free(srt);
    try std.testing.expect(std.mem.indexOf(u8, srt, "00:00:00,000 --> 00:00:00,950") != null);
    try std.testing.expect(std.mem.indexOf(u8, srt, "Hello world.") != null);
}

test "long CJK text wraps at a readable width" {
    const gpa = std.testing.allocator;
    const t = "这是一段非常非常长的中文字幕用来测试自动换行是否能够正确地把文字分成两行显示";
    const w = try wrap(gpa, t);
    defer gpa.free(w);
    try std.testing.expect(std.mem.indexOfScalar(u8, w, '\n') != null);
}
