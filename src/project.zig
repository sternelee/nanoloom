//! A recording open in the editor: what was recorded (recording.json, the
//! video's size and rate), and what is being made of it (the timeline's
//! clips, the zooms, the style), with undo and redo, saved back to
//! recording.json. The camera's motion is built again when they change.
const std = @import("std");
const rec = @import("recording.zig");
const timeline = @import("timeline.zig");
const motion_mod = @import("motion.zig");
const reader = @import("reader.zig");
const Style = @import("style.zig").Style;
const subtitles = @import("subtitles.zig");

pub const Selection = union(enum) { none, clip: usize, zoom: usize, subtitle: usize };

const Snapshot = struct {
    slices: []timeline.Slice,
    zooms: []rec.ZoomSegment,
    style: Style,
    subtitles: []subtitles.Cue,
    subtitle_style: subtitles.Style,
};

pub const Project = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    dir: []const u8,
    video: []const u8,
    rec: rec.Recording,
    info: reader.Info,
    clicks: []rec.Click,
    timeline: timeline.Timeline = .{},
    zooms: std.ArrayList(rec.ZoomSegment) = .empty,
    style: Style,
    subtitles: std.ArrayList(subtitles.Cue) = .empty,
    subtitle_style: subtitles.Style = .{},
    subtitle_language: []const u8 = "",
    /// A recorded webcam (`camera.mp4`) and its offset from source time 0.
    webcam_path: ?[]const u8 = null,
    webcam_offset: f64 = 0,
    selection: Selection = .none,
    motion: ?motion_mod.Motion = null,
    undos: std.ArrayList(Snapshot) = .empty,
    redos: std.ArrayList(Snapshot) = .empty,
    /// Changed since it was saved.
    dirty: bool = false,

    /// Opens the recording in `dir`.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !*Project {
        const p = try gpa.create(Project);
        errdefer gpa.destroy(p);
        p.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .dir = undefined, .video = undefined, .rec = undefined, .info = undefined, .clicks = &.{}, .style = .{} };
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        p.dir = try a.dupe(u8, dir);
        p.video = try std.fs.path.join(a, &.{ dir, "screen.mp4" });
        p.rec = try rec.load(a, io, dir);
        p.info = reader.info(p.video) catch .{ .width = p.rec.width, .height = p.rec.height, .fps = @floatFromInt(p.rec.fps), .duration = p.rec.duration };
        p.clicks = try rec.clicks(a, p.rec.cursor);
        p.style = p.rec.style orelse .{};
        if (p.rec.subtitles) |cues| {
            for (cues) |c| try p.subtitles.append(gpa, .{ .start = c.start, .end = c.end, .text = try a.dupe(u8, c.text) });
        }
        p.subtitle_style = p.rec.subtitle_style orelse .{};
        p.subtitle_language = try a.dupe(u8, p.rec.subtitle_language);
        if (p.rec.webcam) |wb| {
            const file = if (wb.file.len > 0) wb.file else "camera.mp4";
            p.webcam_path = try std.fs.path.join(a, &.{ p.dir, file });
            p.webcam_offset = wb.offset;
        }
        if (p.rec.timeline) |tl| {
            try p.timeline.slices.appendSlice(gpa, tl.slices);
        } else {
            // A fresh recording: cut the reach for the stop button.
            const end = rec.stopReach(p.rec.cursor, p.rec.duration) orelse p.rec.duration;
            try p.timeline.slices.append(gpa, .{ .start = 0, .end = end });
        }
        if (p.rec.zooms) |z| {
            try p.zooms.appendSlice(gpa, z);
        } else if (p.style.auto_zoom) {
            const auto = try rec.autoZooms(gpa, p.rec.cursor, p.timeline, p.rec.duration, p.style.zoom);
            defer gpa.free(auto);
            try p.zooms.appendSlice(gpa, auto);
        }
        return p;
    }

    pub fn deinit(p: *Project) void {
        const gpa = p.gpa;
        for (p.undos.items) |s| freeSnapshot(gpa, s);
        for (p.redos.items) |s| freeSnapshot(gpa, s);
        p.undos.deinit(gpa);
        p.redos.deinit(gpa);
        if (p.motion) |*m| m.deinit(gpa);
        p.timeline.deinit(gpa);
        p.zooms.deinit(gpa);
        p.subtitles.deinit(gpa);
        p.arena.deinit();
        gpa.destroy(p);
    }

    fn freeSnapshot(gpa: std.mem.Allocator, s: Snapshot) void {
        gpa.free(s.slices);
        gpa.free(s.zooms);
        gpa.free(s.subtitles);
    }

    fn snapshot(p: *Project) !Snapshot {
        return .{
            .slices = try p.gpa.dupe(timeline.Slice, p.timeline.slices.items),
            .zooms = try p.gpa.dupe(rec.ZoomSegment, p.zooms.items),
            .style = p.style,
            .subtitles = try p.gpa.dupe(subtitles.Cue, p.subtitles.items),
            .subtitle_style = p.subtitle_style,
        };
    }

    fn restore(p: *Project, s: Snapshot) void {
        p.timeline.slices.clearRetainingCapacity();
        p.timeline.slices.appendSlice(p.gpa, s.slices) catch {};
        p.zooms.clearRetainingCapacity();
        p.zooms.appendSlice(p.gpa, s.zooms) catch {};
        p.style = s.style;
        p.subtitles.clearRetainingCapacity();
        p.subtitles.appendSlice(p.gpa, s.subtitles) catch {};
        p.subtitle_style = s.subtitle_style;
        p.selection = .none;
        p.changed();
    }

    /// Call before changing the timeline, zooms or style: undo comes back here.
    pub fn edit(p: *Project) void {
        const s = p.snapshot() catch return;
        p.undos.append(p.gpa, s) catch return freeSnapshot(p.gpa, s);
        for (p.redos.items) |r| freeSnapshot(p.gpa, r);
        p.redos.clearRetainingCapacity();
    }

    /// Something changed: the motion follows, and it needs saving.
    pub fn changed(p: *Project) void {
        if (p.motion) |*m| m.deinit(p.gpa);
        p.motion = null;
        p.dirty = true;
    }

    pub fn undo(p: *Project) void {
        const s = p.undos.pop() orelse return;
        const now = p.snapshot() catch return;
        p.redos.append(p.gpa, now) catch freeSnapshot(p.gpa, now);
        p.restore(s);
        freeSnapshot(p.gpa, s);
    }

    pub fn redo(p: *Project) void {
        const s = p.redos.pop() orelse return;
        const now = p.snapshot() catch return;
        p.undos.append(p.gpa, now) catch freeSnapshot(p.gpa, now);
        p.restore(s);
        freeSnapshot(p.gpa, s);
    }

    /// The camera and cursor, built when needed.
    pub fn motionNow(p: *Project) *const motion_mod.Motion {
        if (p.motion == null) {
            p.motion = motion_mod.Motion.build(p.gpa, p.rec.cursor, p.zooms.items, p.rec.duration, p.timeline.sourceEnd(p.rec.duration), p.style) catch .{ .frames = &.{} };
        }
        return &p.motion.?;
    }

    /// The final video's length.
    pub fn duration(p: *const Project) f64 {
        return p.timeline.duration();
    }

    /// Zooms made again from the clicks, at the style's zoom.
    pub fn autoZoom(p: *Project) void {
        p.edit();
        const auto = rec.autoZooms(p.gpa, p.rec.cursor, p.timeline, p.rec.duration, p.style.zoom) catch return;
        defer p.gpa.free(auto);
        p.zooms.clearRetainingCapacity();
        p.zooms.appendSlice(p.gpa, auto) catch {};
        p.selection = .none;
        p.changed();
    }

    /// A zoom at source time `src`, two seconds long.
    pub fn addZoom(p: *Project, src: f64) void {
        p.edit();
        const start = @max(0, src - 0.3);
        const z: rec.ZoomSegment = .{ .start = start, .end = @min(p.rec.duration, start + 2), .scale = p.style.zoom };
        var i: usize = 0;
        while (i < p.zooms.items.len and p.zooms.items[i].start < z.start) i += 1;
        p.zooms.insert(p.gpa, i, z) catch return;
        p.selection = .{ .zoom = i };
        p.changed();
    }

    /// Replaces the subtitle cues, copying their text into the project's arena.
    pub fn setSubtitles(p: *Project, cues: []const subtitles.Cue) void {
        p.edit();
        const a = p.arena.allocator();
        p.subtitles.clearRetainingCapacity();
        for (cues) |c| {
            const text = a.dupe(u8, c.text) catch continue;
            p.subtitles.append(p.gpa, .{ .start = c.start, .end = c.end, .text = text }) catch {};
        }
        p.selection = .none;
        p.changed();
    }

    pub fn clearSubtitles(p: *Project) void {
        p.edit();
        p.subtitles.clearRetainingCapacity();
        p.selection = .none;
        p.changed();
    }

    pub fn setCueText(p: *Project, i: usize, text: []const u8) void {
        if (i >= p.subtitles.items.len) return;
        const copy = p.arena.allocator().dupe(u8, text) catch return;
        p.subtitles.items[i].text = copy;
    }

    /// After a timeline edit (split, trim, speed, remove): map each cue
    /// through the previous snapshot's timeline into the new output time.
    pub fn retimeSubtitlesFromUndo(p: *Project) void {
        if (p.subtitles.items.len == 0 or p.undos.items.len == 0) return;
        const snap = p.undos.items[p.undos.items.len - 1];
        var old: timeline.Timeline = .{};
        old.slices.appendSlice(p.gpa, snap.slices) catch return;
        defer old.deinit(p.gpa);
        var i: usize = 0;
        while (i < p.subtitles.items.len) {
            const c = &p.subtitles.items[i];
            const src_start = old.toSource(c.start);
            const src_end = old.toSource(c.end);
            const start = p.timeline.toOutput(src_start);
            const end = p.timeline.toOutput(src_end);
            if (end - start < 0.05) {
                _ = p.subtitles.orderedRemove(i);
                continue;
            }
            c.start = start;
            c.end = end;
            i += 1;
        }
    }

    pub fn setSubtitleLanguage(p: *Project, lang: []const u8) void {
        p.subtitle_language = p.arena.allocator().dupe(u8, lang) catch return;
        p.dirty = true;
    }

    /// Writes what was made back to recording.json.
    pub fn save(p: *Project) !void {
        var r = p.rec;
        r.style = p.style;
        r.zooms = p.zooms.items;
        r.timeline = .{ .slices = p.timeline.slices.items };
        r.subtitles = if (p.subtitles.items.len > 0) p.subtitles.items else null;
        r.subtitle_style = p.subtitle_style;
        r.subtitle_language = p.subtitle_language;
        try rec.save(p.gpa, p.io, p.dir, r);
        p.dirty = false;
    }
};
