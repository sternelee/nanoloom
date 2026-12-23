//! nanoloom's state: the library, the recording open in the editor and
//! its playhead, an export under way, and the recorder; with what the views
//! call (open, play, export, record). Work is driven by input, by the
//! recorder's and exporter's callbacks, and by frames while video plays.
const std = @import("std");
const nanoui = @import("nanoui");
const library = @import("library.zig");
const rec = @import("recording.zig");
const capture = @import("capture.zig");
const canvas = @import("canvas.zig");
const Project = @import("project.zig").Project;
const Player = @import("player.zig").Player;
const Export = @import("export.zig").Export;
const bar = @import("view_bar.zig");
const s3_mod = @import("s3.zig");
const subtitles = @import("subtitles.zig");
const transcribe = @import("transcribe.zig");
const audio = @import("audio.zig");
const snap = @import("snap.zig");
const visual = @import("visual.zig");
const ui = nanoui.ui;

extern "c" fn time(t: ?*i64) i64;

pub const Screen = enum { home, editor };
pub const Panel = enum { design, motion, subtitles };

/// A drag on the timeline: the playhead, a clip's edge, or a zoom's.
pub const Drag = union(enum) {
    none,
    playhead,
    clip_edge: struct { index: usize, start: bool },
    zoom_edge: struct { index: usize, start: bool },
    /// A new zoom being drawn on the zoom track, in output time.
    new_zoom: struct { from: f64, to: f64 },
};

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    library_dir: []const u8,
    arena: std.heap.ArenaAllocator,
    entries: []library.Entry = &.{},
    screen: Screen = .home,
    project: ?*Project = null,
    player: ?Player = null,
    art: canvas.Art,
    panel: Panel = .design,
    /// The inspector's background tab.
    bg_tab: enum { wallpaper, gradient, color, image } = .wallpaper,
    /// The top bar's Presets menu is open.
    presets_open: bool = false,
    presets_anchor: ?nanoui.ui.Rect = null,
    drag: Drag = .none,
    /// A slider's drag under way: its changes are one undo.
    gesture: bool = false,
    /// The wallpapers' small pictures, decoded when the inspector shows.
    wall_thumbs: [@import("style.zig").wallpapers.len]?@import("art.zig").Picture = @splat(null),
    wall_tried: [@import("style.zig").wallpapers.len]bool = @splat(false),
    exporting: ?*Export = null,
    /// The last export's file, or why it failed.
    exported: ?[]const u8 = null,
    export_failed: ?[]const u8 = null,
    /// S3-compatible storage settings, and the upload of the export.
    s3: s3_mod.Config = undefined,
    s3_open: bool = false,
    s3_message: ?[]const u8 = null,
    s3_endpoint: ui.TextBuffer = .{},
    s3_region: ui.TextBuffer = .{},
    s3_bucket: ui.TextBuffer = .{},
    s3_access: ui.TextBuffer = .{},
    s3_secret: ui.TextBuffer = .{},
    s3_prefix: ui.TextBuffer = .{},
    uploading: bool = false,
    uploaded: bool = false,
    upload_status: ?[]const u8 = null,
    upload_ok: bool = false,
    /// Subtitles: a transcription under way, its job's project, and edits.
    transcribing: bool = false,
    transcribe_seq: u64 = 0,
    transcribe_for: ?*Project = null,
    sub_status: ?[]const u8 = null,
    cue_text: ui.TextBuffer = .{},
    cue_edit_for: ?usize = null,
    recorder: capture.Recorder,
    displays: [8]capture.Display = undefined,
    display_count: usize = 0,
    display: usize = 0,
    screen_access: bool = false,
    accessibility_access: bool = false,
    nanoapp: ?*nanoui.App = null,
    window: ?*nanoui.Window = null,
    /// The capture bar's window, and what it records.
    bar: ?*nanoui.Window = null,
    bar_mode: enum { display, region, window } = .display,
    bar_window: ?u32 = null,
    /// What the region picker chose, and the transparent overlay picking it.
    region: ?capture.Region = null,
    region_window: ?*nanoui.Window = null,
    /// A thin border over the chosen region while it records, so the area
    /// stays visible after the picker leaves.
    region_guide: ?*nanoui.Window = null,
    region_pick_display: usize = 0,
    region_dragging: bool = false,
    region_moved: bool = false,
    region_from: [2]f32 = .{ 0, 0 },
    region_to: [2]f32 = .{ 0, 0 },
    /// Smart snapping: the frozen window list, the hovered window's
    /// candidate rectangles (innermost control first, window last), the
    /// active tier, and the last query point for caching.
    region_snap: snap.Snapshot,
    region_candidates: std.ArrayList(snap.Candidate) = .empty,
    region_snap_index: usize = 0,
    region_snap_window: u32 = 0,
    region_snap_manual: bool = false,
    region_snap_last: [2]f32 = .{ -1e9, -1e9 },
    /// Frozen screenshot of the chosen display for pixel-level visual
    /// candidate detection (null when screen capture is unavailable).
    region_bitmap: ?visual.Bitmap = null,
    /// When recording started (host time), for the bar's clock.
    rec_started: f64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, home: []const u8) !App {
        var buf: [1024]u8 = undefined;
        var a: App = .{
            .gpa = gpa,
            .io = io,
            .home = home,
            .library_dir = try gpa.dupe(u8, rec.libraryDir(&buf, home)),
            .arena = .init(gpa),
            .art = .{ .gpa = gpa },
            .recorder = .{ .gpa = gpa, .io = io },
            .region_snap = .{ .gpa = gpa },
        };
        a.s3 = s3_mod.Config.load(gpa, io, home) catch try s3_mod.Config.init(gpa);
        a.reload();
        return a;
    }

    pub fn deinit(a: *App) void {
        a.closeProject();
        if (a.exporting) |e| e.deinit();
        if (a.exported) |p| a.gpa.free(p);
        if (a.upload_status) |p| a.gpa.free(p);
        if (a.s3_message) |p| a.gpa.free(p);
        if (a.sub_status) |p| a.gpa.free(p);
        a.cue_text.deinit();
        a.s3_endpoint.deinit();
        a.s3_region.deinit();
        a.s3_bucket.deinit();
        a.s3_access.deinit();
        a.s3_secret.deinit();
        a.s3_prefix.deinit();
        a.s3.deinit(a.gpa);
        a.freeThumbs();
        for (a.wall_thumbs) |w| if (w) |pic| a.gpa.free(pic.bgra);
        a.recorder.deinit();
        if (a.region_bitmap) |*b| b.deinit();
        a.region_snap.deinit();
        a.region_candidates.deinit(a.gpa);
        a.art.deinit();
        a.arena.deinit();
        a.gpa.free(a.library_dir);
    }

    fn freeThumbs(a: *App) void {
        for (a.entries) |e| if (e.thumb) |t| a.gpa.free(t.bgra);
    }

    /// The library read again, and the displays and screen access.
    pub fn reload(a: *App) void {
        a.freeThumbs();
        _ = a.arena.reset(.retain_capacity);
        a.entries = library.load(a.arena.allocator(), a.io, a.library_dir) catch &.{};
        a.display_count = capture.displays(&a.displays).len;
        a.display = @min(a.display, a.display_count -| 1);
        a.screen_access = capture.screenAccess();
        a.accessibility_access = capture.accessibilityAccess();
    }

    pub fn redraw(a: *App) void {
        if (a.window) |w| w.redraw();
    }

    pub fn open(a: *App, dir: []const u8) void {
        a.closeProject();
        const p = Project.open(a.gpa, a.io, dir) catch return;
        a.project = p;
        a.player = .{ .path = p.video, .camera_path = p.webcam_path, .camera_offset = p.webcam_offset };
        a.screen = .editor;
        a.panel = .design;
        a.bg_tab = switch (@import("style.zig").fillOf(p.style)) {
            .wallpaper => .wallpaper,
            .gradient => .gradient,
            .color => .color,
            .image => .image,
        };
    }

    /// Back to the library, the edits saved.
    pub fn closeProject(a: *App) void {
        a.transcribe_seq += 1;
        a.transcribing = false;
        a.transcribe_for = null;
        a.cue_edit_for = null;
        if (a.project) |p| {
            if (p.dirty) p.save() catch {};
            p.deinit();
        }
        if (a.player) |*pl| pl.deinit();
        a.project = null;
        a.player = null;
        a.screen = .home;
    }

    pub fn startExport(a: *App) void {
        const p = a.project orelse return;
        if (a.exporting != null) return;
        if (p.dirty) p.save() catch {};
        const out = std.fs.path.join(a.gpa, &.{ p.dir, "export.mp4" }) catch return;
        defer a.gpa.free(out);
        a.export_failed = null;
        a.uploaded = false;
        a.setUploadStatus("", .{});
        a.exporting = Export.start(a.gpa, p, out, 1080) catch {
            a.export_failed = "The export could not start.";
            return;
        };
        nanoui.App.after(0, a, exportStep);
    }

    fn exportStep(ctx: ?*anyopaque) callconv(.c) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        const e = a.exporting orelse return;
        if (!e.step(6)) {
            a.redraw();
            return nanoui.App.after(0, a, exportStep);
        }
        if (e.failed) |why| a.export_failed = why else {
            if (a.exported) |old| a.gpa.free(old);
            a.exported = a.gpa.dupe(u8, e.out) catch null;
            if (a.project) |pr| {
                if (pr.subtitle_style.burn_in and pr.subtitles.items.len > 0) {
                    a.setSubStatus("Subtitles merged into export.mp4.", .{});
                }
            }
        }
        e.deinit();
        a.exporting = null;
        a.redraw();
    }

    /// An open panel for a background picture, after this frame (a modal
    /// panel can't run inside one).
    pub fn chooseBackground(a: *App) void {
        nanoui.App.after(0, a, chooseNow);
    }

    fn chooseNow(ctx: ?*anyopaque) callconv(.c) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        const p = a.project orelse return;
        const paths = (nanoui.dialog.open(a.gpa, .{ .title = "Background Picture", .button = "Choose", .extensions = &.{ "png", "jpg", "jpeg", "heic", "webp", "tiff" } }) catch null) orelse return;
        defer nanoui.dialog.freePaths(a.gpa, paths);
        if (paths.len == 0) return;
        // Kept as long as the recording is open (its arena).
        const path = p.arena.allocator().dupe(u8, paths[0]) catch return;
        p.edit();
        p.style.background_image = path;
        p.changed();
        a.redraw();
    }

    /// Applies preset `i`'s look, keeping the recording's zooms.
    pub fn applyPreset(a: *App, i: usize) void {
        const p = a.project orelse return;
        p.edit();
        p.style = @import("style.zig").presets[i].style;
        for (p.zooms.items) |*z| z.scale = p.style.zoom;
        p.changed();
        a.presets_open = false;
    }

    fn setSubStatus(a: *App, comptime fmt: []const u8, args: anytype) void {
        if (a.sub_status) |old| a.gpa.free(old);
        a.sub_status = if (fmt.len == 0) null else std.fmt.allocPrint(a.gpa, fmt, args) catch null;
    }

    /// Asks for speech permission and transcribes the edited timeline.
    pub fn startTranscribe(a: *App) void {
        const p = a.project orelse return;
        if (a.transcribing) return;
        a.transcribe_for = p;
        switch (transcribe.authStatus()) {
            .authorized => a.beginTranscribe(),
            .not_determined => {
                a.setSubStatus("Allow speech recognition…", .{});
                transcribe.requestAuth(@ptrCast(a), authDone);
                a.redraw();
            },
            .denied, .restricted => {
                a.setSubStatus("Speech recognition is not allowed. Enable it in System Settings, Privacy & Security.", .{});
                a.redraw();
            },
        }
    }

    fn authDone(ctx: *anyopaque, status: transcribe.AuthStatus) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        if (a.project == null or a.transcribe_for != a.project) return;
        if (status == .authorized) a.beginTranscribe() else {
            a.setSubStatus("Speech recognition is not allowed. Enable it in System Settings, Privacy & Security.", .{});
            a.redraw();
        }
    }

    fn beginTranscribe(a: *App) void {
        const p = a.project orelse return;
        const comp = audio.composition(p.video, p.timeline.slices.items) orelse {
            a.setSubStatus("This recording has no audio to transcribe.", .{});
            a.redraw();
            return;
        };
        a.transcribe_seq += 1;
        a.transcribing = true;
        a.transcribe_for = p;
        a.setSubStatus("Transcribing audio…", .{});
        transcribe.start(comp, p.subtitle_language, a.transcribe_seq, @ptrCast(a), transcribeDone);
        a.redraw();
    }

    fn transcribeDone(ctx: *anyopaque, seq: u64, cues: []const subtitles.Cue, err: ?[]const u8) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        if (a.transcribe_seq != seq) return;
        a.transcribing = false;
        const p = a.project orelse return;
        if (a.transcribe_for != p) return;
        a.transcribe_for = null;
        if (err) |why| {
            a.setSubStatus("Transcription failed: {s}", .{why});
        } else if (cues.len == 0) {
            a.setSubStatus("No speech was found.", .{});
        } else {
            p.setSubtitles(cues);
            a.setSubStatus("Generated {d} subtitle cues.", .{cues.len});
            a.panel = .subtitles;
            a.cue_edit_for = null;
        }
        a.redraw();
    }

    pub fn cancelTranscribe(a: *App) void {
        if (!a.transcribing) return;
        a.transcribe_seq += 1;
        a.transcribing = false;
        a.transcribe_for = null;
        a.setSubStatus("Transcription cancelled.", .{});
        a.redraw();
    }

    pub fn clearSubtitles(a: *App) void {
        const p = a.project orelse return;
        p.clearSubtitles();
        a.cue_edit_for = null;
        a.setSubStatus("", .{});
        a.redraw();
    }

    /// Exports the video with the cues burned in, enabling burn-in if needed.
    pub fn mergeSubtitlesIntoVideo(a: *App) void {
        const p = a.project orelse return;
        if (a.exporting != null) return;
        if (p.subtitles.items.len == 0) {
            a.setSubStatus("No subtitles to merge.", .{});
            a.redraw();
            return;
        }
        if (!p.subtitle_style.burn_in or !p.subtitle_style.visible) {
            p.edit();
            p.subtitle_style.burn_in = true;
            p.subtitle_style.visible = true;
            p.changed();
        }
        a.startExport();
        a.redraw();
    }

    /// Writes the cues as export.srt beside the recording.
    pub fn exportSrt(a: *App) void {
        const p = a.project orelse return;
        if (p.subtitles.items.len == 0) {
            a.setSubStatus("No subtitles to export.", .{});
            a.redraw();
            return;
        }
        const srt = subtitles.toSrt(a.gpa, p.subtitles.items) catch return;
        defer a.gpa.free(srt);
        const vtt = subtitles.toVtt(a.gpa, p.subtitles.items) catch return;
        defer a.gpa.free(vtt);
        const srt_path = std.fs.path.join(a.gpa, &.{ p.dir, "export.srt" }) catch return;
        defer a.gpa.free(srt_path);
        const vtt_path = std.fs.path.join(a.gpa, &.{ p.dir, "export.vtt" }) catch return;
        defer a.gpa.free(vtt_path);
        std.Io.Dir.cwd().writeFile(a.io, .{ .sub_path = srt_path, .data = srt }) catch {
            a.setSubStatus("Could not write export.srt.", .{});
            a.redraw();
            return;
        };
        std.Io.Dir.cwd().writeFile(a.io, .{ .sub_path = vtt_path, .data = vtt }) catch {
            a.setSubStatus("Could not write export.vtt.", .{});
            a.redraw();
            return;
        };
        a.setSubStatus("Saved export.srt and export.vtt.", .{});
        a.redraw();
    }

    /// Opens the S3 settings dialog with the saved values.
    pub fn openS3Settings(a: *App) void {
        a.s3_endpoint.set(a.s3.endpoint);
        a.s3_region.set(a.s3.region);
        a.s3_bucket.set(a.s3.bucket);
        a.s3_access.set(a.s3.access_key);
        a.s3_secret.set(a.s3.secret_key);
        a.s3_prefix.set(a.s3.prefix);
        a.setS3Message("", .{});
        a.s3_open = true;
        a.redraw();
    }

    fn setS3Message(a: *App, comptime fmt: []const u8, args: anytype) void {
        if (a.s3_message) |old| a.gpa.free(old);
        a.s3_message = if (fmt.len == 0) null else std.fmt.allocPrint(a.gpa, fmt, args) catch null;
    }

    fn setUploadStatus(a: *App, comptime fmt: []const u8, args: anytype) void {
        if (a.upload_status) |old| a.gpa.free(old);
        a.upload_status = if (fmt.len == 0) null else std.fmt.allocPrint(a.gpa, fmt, args) catch null;
    }

    /// Saves the dialog's fields. Blank clears the configuration; a partial
    /// one is refused and the dialog stays open.
    pub fn saveS3Settings(a: *App) bool {
        const ep = std.mem.trim(u8, a.s3_endpoint.text(), " \t\r\n");
        const region = std.mem.trim(u8, a.s3_region.text(), " \t\r\n");
        const bucket = std.mem.trim(u8, a.s3_bucket.text(), " \t\r\n");
        const access = std.mem.trim(u8, a.s3_access.text(), " \t\r\n");
        const secret = std.mem.trim(u8, a.s3_secret.text(), " \t\r\n");
        const prefix = std.mem.trim(u8, a.s3_prefix.text(), " \t\r\n");
        const all_blank = ep.len == 0 and bucket.len == 0 and access.len == 0 and secret.len == 0;
        const complete = ep.len > 0 and bucket.len > 0 and access.len > 0 and secret.len > 0;
        if (!all_blank and !complete) {
            a.setS3Message("Fill in the endpoint, bucket, access key and secret key (or clear them all).", .{});
            a.redraw();
            return false;
        }
        var next = s3_mod.Config.fromText(a.gpa, ep, region, bucket, access, secret, prefix) catch return false;
        next.save(a.gpa, a.io, a.home) catch |err| {
            next.deinit(a.gpa);
            a.setS3Message("The settings could not be saved: {s}", .{@errorName(err)});
            a.redraw();
            return false;
        };
        a.s3.deinit(a.gpa);
        a.s3 = next;
        a.setS3Message("", .{});
        a.uploaded = false;
        a.setUploadStatus("", .{});
        a.s3_open = false;
        a.redraw();
        return true;
    }

    /// Uploads the last export to S3 under the recording's name.
    pub fn startUpload(a: *App) void {
        if (a.uploading) return;
        if (!a.s3.configured()) {
            a.openS3Settings();
            return;
        }
        const p = a.project orelse return;
        const path = a.exported orelse return;
        const data = std.Io.Dir.cwd().readFileAlloc(a.io, path, a.gpa, .limited(2 << 30)) catch {
            a.upload_ok = false;
            a.setUploadStatus("Could not read the export.", .{});
            a.redraw();
            return;
        };
        defer a.gpa.free(data);
        const base = std.fs.path.basename(p.dir);
        const file_name = std.fmt.allocPrint(a.gpa, "{s}.mp4", .{base}) catch return;
        defer a.gpa.free(file_name);
        const key = s3_mod.objectKey(a.gpa, a.s3.prefix, file_name) catch return;
        defer a.gpa.free(key);
        var prepared = s3_mod.prepare(a.gpa, &a.s3, key, data, time(null)) catch {
            a.upload_ok = false;
            a.setUploadStatus("Could not sign the upload.", .{});
            a.redraw();
            return;
        };
        defer prepared.deinit();
        a.uploading = true;
        a.uploaded = false;
        a.upload_ok = false;
        a.setUploadStatus("Uploading to S3…", .{});
        nanoui.http.fetch(a.gpa, prepared.req, a, uploadDone);
        a.redraw();
    }

    fn uploadDone(a: *App, r: nanoui.http.Response) void {
        a.uploading = false;
        if (r.status >= 200 and r.status < 300) {
            a.uploaded = true;
            a.upload_ok = true;
            a.setUploadStatus("Uploaded to S3", .{});
        } else if (r.status == 0) {
            a.upload_ok = false;
            a.setUploadStatus("Upload failed: {s}", .{if (r.err.len > 0) r.err else "no answer"});
        } else {
            a.upload_ok = false;
            a.setUploadStatus("Upload failed (HTTP {d})", .{r.status});
        }
        a.redraw();
    }

    pub fn showExport(a: *App) void {
        const path = a.exported orelse return;
        nanoui.shell.showInFolder(path);
    }

    /// Opens the transparent region picker over the chosen display. The bar
    /// steps aside until a rectangle is dragged (or Escape cancels).
    pub fn openRegionPicker(a: *App) void {
        if (a.display_count == 0) return;
        const app = a.nanoapp orelse return;
        a.accessibility_access = capture.accessibilityAccess();
        a.hideRegionGuide();
        if (a.bar) |b| b.hide();
        const idx = @min(a.display, a.display_count - 1);
        a.region_pick_display = idx;
        a.region_dragging = false;
        a.region_moved = false;
        a.region_snap.deinit();
        a.region_snap = snap.capture(a.gpa);
        a.region_candidates.clearRetainingCapacity();
        a.region_snap_index = 0;
        a.region_snap_window = 0;
        a.region_snap_manual = false;
        a.region_snap_last = .{ -1e9, -1e9 };
        const d = a.displays[idx];
        if (a.region_bitmap) |*b| b.deinit();
        a.region_bitmap = visual.captureDisplay(a.gpa, d.id);
        if (a.region_window == null) {
            a.region_window = app.newWindow(.{
                .title = "Select a region",
                .width = d.width,
                .height = d.height,
                .min_width = 1,
                .min_height = 1,
                .resizable = false,
                .title_bar = .hidden,
                .decorations = false,
                .transparent = true,
                .always_on_top = true,
                .level = .screen_saver,
                .skip_taskbar = true,
                .visible = false,
                .theme = @import("theme.zig").ui(),
                .content = .{ .view = .init(a, @import("view_region.zig").view) },
            }) catch return;
            // nanoui's macOS window leaves `transparent` to the view: make
            // the NSWindow and its surface see-through so the dimmed screen
            // and the clear selection show the real display behind.
            if (a.region_window) |rw| {
                const objc = nanoui.objc;
                if (rw.surface) |s| s.setTransparent(true);
                objc.msg(void, rw.nswindow, "setOpaque:", .{objc.NO});
                objc.msg(void, rw.nswindow, "setBackgroundColor:", .{objc.msg(objc.Object, objc.class("NSColor"), "clearColor", .{})});
                objc.msg(void, rw.nswindow, "setHasShadow:", .{objc.NO});
            }
        }
        const w = a.region_window orelse return;
        w.setFrame(.{ .x = d.x, .y = d.y, .width = d.width, .height = d.height });
        w.focus();
        w.redraw();
        a.redraw();
    }

    /// Appends a deduplicated region candidate (global coordinates).
    fn addRegionCandidate(a: *App, rect: snap.Rect, kind: snap.Kind) void {
        if (rect.area() < 64) return;
        for (a.region_candidates.items) |c| {
            if (c.rect.same(rect, 2) or snapRectIou(c.rect, rect) > 0.86) return;
        }
        a.region_candidates.append(a.gpa, .{ .rect = rect, .kind = kind }) catch {};
    }

    fn snapRectIou(a: snap.Rect, b: snap.Rect) f64 {
        const inter = a.intersection(b) orelse return 0;
        const ia = inter.area();
        const ua = a.area() + b.area() - ia;
        return if (ua > 0) ia / ua else 0;
    }

    /// Adds pixel-detected closed rectangles and long panels around the
    /// cursor (MSnip's VisualDetector/VisualPanelDetector fallback).
    fn addVisualCandidates(a: *App, d: capture.Display, x: f32, y: f32, win: ?snap.Window, include_rects: bool) void {
        const bmp = if (a.region_bitmap) |*b| b else return;
        if (bmp.width <= 0 or d.width <= 0) return;
        const scale = @as(f64, @floatFromInt(bmp.width)) / d.width;
        if (scale <= 0) return;
        const display_local: snap.Rect = .{ .x = 0, .y = 0, .w = d.width, .h = d.height };
        var limit = display_local;
        if (win) |w| {
            const x0 = @max(w.rect.x - d.x, 0);
            const y0 = @max(w.rect.y - d.y, 0);
            const x1 = @min(w.rect.x + w.rect.w - d.x, d.width);
            const y1 = @min(w.rect.y + w.rect.h - d.y, d.height);
            if (x1 - x0 >= 24 and y1 - y0 >= 24) {
                limit = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
            }
        }
        const pt = [2]f64{ x, y };
        if (include_rects) {
            const vis = visual.detectVisualRects(a.gpa, pt, limit, bmp, scale) catch &.{};
            defer if (vis.len > 0) a.gpa.free(vis);
            for (vis) |r| {
                if (r.w >= limit.w - 2 and r.h >= limit.h - 2) continue;
                a.addRegionCandidate(.{ .x = d.x + r.x, .y = d.y + r.y, .w = r.w, .h = r.h }, .control);
            }
        }
        // Panel/drawer frames are kept even when AX found a leaf, so the
        // wheel can step from a button out to its enclosing sidebar/dialog.
        const panels = visual.enclosingPanels(a.gpa, pt, limit, bmp, scale, &.{}) catch &.{};
        defer if (panels.len > 0) a.gpa.free(panels);
        for (panels) |r| {
            if (r.w >= limit.w - 2 and r.h >= limit.h - 2) continue;
            a.addRegionCandidate(.{ .x = d.x + r.x, .y = d.y + r.y, .w = r.w, .h = r.h }, .control);
        }
    }

    /// Refreshes the snap candidates for the cursor at picker-local `x`, `y`.
    pub fn refreshRegionSnap(a: *App, x: f32, y: f32) void {
        if (a.region_pick_display >= a.display_count) return;
        const d = a.displays[a.region_pick_display];
        const gx = d.x + x;
        const gy = d.y + y;
        const display_rect: snap.Rect = .{ .x = d.x, .y = d.y, .w = d.width, .h = d.height };
        const win = a.region_snap.windowAt(gx, gy, display_rect);
        const win_id: u32 = if (win) |w| w.id else 0;
        const same_window = a.region_snap_window == win_id;
        const moved = @abs(a.region_snap_last[0] - x) > 2 or @abs(a.region_snap_last[1] - y) > 2;
        // Once the user scrolled to a tier, keep that tier while the cursor
        // stays near the same spot (MSnip's manual tier anchor).
        if (same_window and a.region_snap_manual and a.region_candidates.items.len > 0 and
            @abs(a.region_snap_last[0] - x) <= 14 and @abs(a.region_snap_last[1] - y) <= 14) return;
        const stale = !same_window or moved;
        if (!stale) return;
        if (!same_window or @abs(a.region_snap_last[0] - x) > 14 or @abs(a.region_snap_last[1] - y) > 14) {
            a.region_snap_manual = false;
        }
        a.region_snap_window = win_id;
        a.region_snap_last = .{ x, y };
        a.region_candidates.clearRetainingCapacity();

        var has_controls = false;
        if (win) |w| {
            const bounds = w.rect.intersection(display_rect) orelse w.rect;
            const controls = snap.controlRects(a.gpa, w.pid, .{ gx, gy }, bounds) catch &.{};
            defer if (controls.len > 0) a.gpa.free(controls);
            for (controls) |r| {
                const clipped = r.intersection(display_rect) orelse continue;
                if (clipped.area() < 64) continue;
                const before = a.region_candidates.items.len;
                a.addRegionCandidate(clipped, .control);
                if (a.region_candidates.items.len > before) has_controls = true;
            }
        }
        // Pixel detection fills in where AX has no compact leaf: cards,
        // images, custom-drawn UI, or the desktop itself.
        a.addVisualCandidates(d, x, y, win, !has_controls);
        if (win) |w| {
            const window_rect = w.rect.intersection(display_rect) orelse return;
            a.addRegionCandidate(window_rect, .window);
        }
        if (!a.region_snap_manual) a.region_snap_index = 0;
    }

    pub fn clearRegionSnap(a: *App) void {
        a.region_candidates.clearRetainingCapacity();
        a.region_snap_window = 0;
        a.region_snap_manual = false;
        a.region_snap_index = 0;
        a.region_snap_last = .{ -1e9, -1e9 };
    }

    /// The highlighted candidate, in picker-local coordinates.
    pub fn currentRegionSnap(a: *const App) ?snap.Rect {
        if (a.region_candidates.items.len == 0 or a.region_pick_display >= a.display_count) return null;
        const idx = @min(a.region_snap_index, a.region_candidates.items.len - 1);
        const r = a.region_candidates.items[idx].rect;
        const d = a.displays[a.region_pick_display];
        return .{ .x = r.x - d.x, .y = r.y - d.y, .w = r.w, .h = r.h };
    }

    /// Steps through the candidate tiers: scroll or arrow keys move from a
    /// control to its enclosing control and finally the whole window.
    pub fn stepRegionSnap(a: *App, delta: i32) void {
        const n = a.region_candidates.items.len;
        if (n == 0) return;
        const i: i32 = @intCast(a.region_snap_index);
        a.region_snap_index = @intCast(@mod(i + delta, @as(i32, @intCast(n))));
        a.region_snap_manual = true;
        a.redraw();
    }

    /// Takes the highlighted candidate as the recording region.
    pub fn acceptRegionSnap(a: *App) bool {
        const r = a.currentRegionSnap() orelse return false;
        a.finishRegion(r.x, r.y, r.w, r.h);
        return true;
    }

    /// A valid drag finished: keep the region, show the bar in Region mode.
    pub fn finishRegion(a: *App, x_local: f64, y_local: f64, w: f64, h: f64) void {
        if (a.region_pick_display >= a.display_count) {
            a.cancelRegionPicker();
            return;
        }
        const d = a.displays[a.region_pick_display];
        a.region = .{ .display = d, .x = d.x + x_local, .y = d.y + y_local, .w = w, .h = h };
        a.bar_mode = .region;
        a.region_dragging = false;
        a.region_moved = false;
        a.clearRegionSnap();
        if (a.region_bitmap) |*b| b.deinit();
        a.region_bitmap = null;
        if (a.region_window) |rw| rw.hide();
        if (a.bar) |b| b.focus();
        a.redrawAll();
    }

    pub fn cancelRegionPicker(a: *App) void {
        a.region_dragging = false;
        a.region_moved = false;
        a.clearRegionSnap();
        if (a.region_bitmap) |*b| b.deinit();
        a.region_bitmap = null;
        if (a.region_window) |w| w.hide();
        a.hideRegionGuide();
        if (a.bar) |b| b.focus();
        a.redrawAll();
    }

    /// Shows a click-through border over the recording region while capturing.
    fn showRegionGuide(a: *App) void {
        const rg = a.region orelse return;
        const app = a.nanoapp orelse return;
        if (a.region_guide == null) {
            a.region_guide = app.newWindow(.{
                .title = "nanoloom region",
                .width = rg.w + 2,
                .height = rg.h + 2,
                .min_width = 1,
                .min_height = 1,
                .resizable = false,
                .title_bar = .hidden,
                .decorations = false,
                .transparent = true,
                .always_on_top = true,
                .level = .screen_saver,
                .skip_taskbar = true,
                .ignores_mouse = true,
                .visible = false,
                .theme = @import("theme.zig").ui(),
                .content = .{ .view = .init(a, @import("view_region.zig").guide) },
            }) catch return;
            if (a.region_guide) |gw| {
                const objc = nanoui.objc;
                if (gw.surface) |s| s.setTransparent(true);
                objc.msg(void, gw.nswindow, "setOpaque:", .{objc.NO});
                objc.msg(void, gw.nswindow, "setBackgroundColor:", .{objc.msg(objc.Object, objc.class("NSColor"), "clearColor", .{})});
                objc.msg(void, gw.nswindow, "setHasShadow:", .{objc.NO});
            }
        }
        if (a.region_guide) |gw| {
            gw.setFrame(.{ .x = rg.x - 1, .y = rg.y - 1, .width = rg.w + 2, .height = rg.h + 2 });
            gw.show();
            gw.redraw();
        }
    }

    pub fn hideRegionGuide(a: *App) void {
        // Close, not just hide: after a take the guide must leave the
        // window server completely, not linger as a hidden window.
        if (a.region_guide) |w| {
            w.close();
            a.region_guide = null;
        }
    }

    /// Stops the recording; the region guide goes as capturing ends.
    pub fn stopRecording(a: *App) void {
        a.hideRegionGuide();
        a.recorder.stop();
        a.redrawAll();
    }

    /// Shows the capture bar (the main window steps aside), as Screen
    /// Studio's: Display, Region or Window, then Record.
    pub fn openBar(a: *App) void {
        a.recorder.changed = .{ .ctx = a, .func = recorderChanged };
        if (a.bar == null) {
            const app = a.nanoapp orelse return;
            a.bar = app.newWindow(.{
                .title = "nanoloom capture",
                .width = bar.width,
                .height = bar.height,
                .min_width = bar.width,
                .min_height = bar.height,
                .resizable = false,
                .title_bar = .hidden,
                .always_on_top = true,
                .theme = @import("theme.zig").ui(),
                .content = .{ .view = .init(a, bar.view) },
            }) catch return;
            // No traffic lights on the bar; it moves by its background.
            const objc = nanoui.objc;
            for (0..3) |k| if (objc.msg(?objc.Object, a.bar.?.nswindow, "standardWindowButton:", .{@as(objc.NSInteger, @intCast(k))})) |b| objc.msg(void, b, "setHidden:", .{true});
            objc.msg(void, a.bar.?.nswindow, "setMovableByWindowBackground:", .{true});
        }
        a.sizeBar();
        if (a.bar) |b| b.focus();
        if (a.window) |w| w.hide();
        if (a.bar_mode == .window) a.recorder.listWindows();
    }

    /// Puts the bar away; the main window comes back.
    pub fn closeBar(a: *App) void {
        if (a.recorder.state == .recording or a.recorder.state == .saving) return;
        a.hideRegionGuide();
        if (a.bar) |b| b.hide();
        if (a.window) |w| w.focus();
    }

    fn sizeBar(a: *App) void {
        const b = a.bar orelse return;
        const h = if (a.bar_mode == .window and a.recorder.state != .recording) bar.height + bar.list_height else bar.height;
        b.setSize(bar.width, h);
        // Near the top of the main screen, centered.
        if (a.display_count > 0) {
            const d = a.displays[0];
            b.setPosition((d.width - bar.width) / 2, 72);
        }
    }

    pub fn setBarMode(a: *App, mode: @TypeOf(a.bar_mode)) void {
        if (mode == .region) {
            a.openRegionPicker();
            return;
        }
        a.hideRegionGuide();
        a.bar_mode = mode;
        if (mode == .window) a.recorder.listWindows();
        a.sizeBar();
        a.redraw();
    }

    /// The window chosen in the bar, if it's still listed.
    pub fn barWindow(a: *App) ?capture.WindowInfo {
        const id = a.bar_window orelse return null;
        for (a.recorder.windows.items) |w| if (w.id == id) return w;
        return null;
    }

    /// Starts recording what the bar chose into a new folder of the library.
    pub fn record(a: *App) void {
        const source: capture.Source = switch (a.bar_mode) {
            .display => if (a.display_count > 0) .{ .display = a.displays[a.display] } else return,
            .region => if (a.region) |rg| .{ .region = rg } else return,
            .window => if (a.barWindow()) |w| .{ .window = w.id } else return,
        };
        var buf: [1100]u8 = undefined;
        const now = time(null);
        const dir = std.fmt.bufPrint(&buf, "{s}/recording-{d}", .{ a.library_dir, now }) catch return;
        std.Io.Dir.cwd().createDirPath(a.io, dir) catch return;
        a.recorder.changed = .{ .ctx = a, .func = recorderChanged };
        a.recorder.start(dir, source);
        a.redrawAll();
    }

    fn redrawAll(a: *App) void {
        a.redraw();
        if (a.bar) |b| b.redraw();
    }

    fn recorderChanged(ctx: *anyopaque) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        switch (a.recorder.state) {
            .recording => {
                // Recording is the proof: the preflight's answer can be stale.
                a.screen_access = true;
                a.rec_started = @import("av.zig").CACurrentMediaTime();
                a.sizeBar();
                if (a.bar_mode == .region and a.region != null) a.showRegionGuide();
                nanoui.App.after(1000, a, tick);
            },
            .idle => if (a.recorder.pending == .start) {
                // Saved: the bar goes, the take opens in the editor.
                a.hideRegionGuide();
                if (a.bar) |b| b.hide();
                a.reload();
                if (a.window) |w| w.focus();
                a.open(a.recorder.dir);
            },
            .failed => a.hideRegionGuide(),
            else => {},
        }
        a.redrawAll();
    }

    /// The bar's clock, a second at a time while recording.
    fn tick(ctx: ?*anyopaque) callconv(.c) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        if (a.recorder.state != .recording) return;
        if (a.bar) |b| b.redraw();
        nanoui.App.after(1000, a, tick);
    }

    /// Quits and opens nanoloom again (macOS applies a Screen Recording
    /// permission only to a fresh launch). From a bundle; else it just quits.
    pub fn relaunch(a: *App) void {
        const objc = nanoui.objc;
        const pool = objc.Pool.push();
        defer pool.pop();
        const bundle = objc.fromNSString(objc.msg(?objc.Object, objc.msg(objc.Object, objc.class("NSBundle"), "mainBundle", .{}), "bundlePath", .{}));
        if (std.mem.endsWith(u8, bundle, ".app")) {
            // A shell outlives us by a second, then opens the app anew.
            var buf: [1200]u8 = undefined;
            const script = std.fmt.bufPrint(&buf, "sleep 1; /usr/bin/open -n \"$0\"", .{}) catch return;
            const args = [_]objc.Object{ objc.nsString("-c"), objc.nsString(script), objc.nsString(bundle) };
            const list = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObjects:count:", .{ @as(*const anyopaque, @ptrCast(&args)), @as(objc.NSUInteger, args.len) });
            _ = objc.msg(?objc.Object, objc.class("NSTask"), "launchedTaskWithLaunchPath:arguments:", .{ objc.nsString("/bin/sh"), list });
        }
        if (a.nanoapp) |app| app.quit();
    }

    pub fn requestAccess(a: *App) void {
        a.screen_access = capture.requestScreenAccess();
        a.redraw();
    }

    pub fn requestAccessibility(a: *App) void {
        a.accessibility_access = capture.requestAccessibility();
        a.redraw();
    }

    pub fn openScreenRecordingSettings(a: *App) void {
        _ = nanoui.shell.openUrl("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture");
        _ = a;
    }

    pub fn openAccessibilitySettings(a: *App) void {
        _ = nanoui.shell.openUrl("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility");
        _ = a;
    }
};
