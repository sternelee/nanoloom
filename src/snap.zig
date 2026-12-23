//! Smart region snapping for the region picker: a frozen snapshot of the
//! on-screen windows (Quartz top-left coordinates) and, when Accessibility
//! is trusted, the control hierarchy under the cursor. Mirrors MSnip's
//! window/control auto-snap idea: hover highlights a candidate, click takes
//! it, the wheel steps toward the whole window, dragging still draws a free
//! region.
const std = @import("std");
const av = @import("av.zig");
const objc = av.objc;

pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn contains(r: Rect, x: f64, y: f64) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
    pub fn intersects(a: Rect, b: Rect) bool {
        return a.x < b.x + b.w and a.x + a.w > b.x and a.y < b.y + b.h and a.y + a.h > b.y;
    }
    pub fn intersection(a: Rect, b: Rect) ?Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        if (x1 - x0 < 1 or y1 - y0 < 1) return null;
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
    pub fn area(r: Rect) f64 {
        return @max(0, r.w) * @max(0, r.h);
    }
    pub fn same(a: Rect, b: Rect, tol: f64) bool {
        return @abs(a.x - b.x) <= tol and @abs(a.y - b.y) <= tol and @abs(a.w - b.w) <= tol and @abs(a.h - b.h) <= tol;
    }
};

pub const Kind = enum { control, window };

pub const Candidate = struct { rect: Rect, kind: Kind };

pub const Window = struct {
    id: u32,
    pid: i32,
    layer: i32,
    rect: Rect,
    owner: []const u8 = "",
};

pub const Snapshot = struct {
    gpa: std.mem.Allocator,
    windows: []Window = &.{},

    pub fn deinit(s: *Snapshot) void {
        for (s.windows) |w| s.gpa.free(w.owner);
        s.gpa.free(s.windows);
        s.* = .{ .gpa = s.gpa };
    }

    /// The frontmost window containing the global point and intersecting
    /// the display rectangle.
    pub fn windowAt(s: *const Snapshot, x: f64, y: f64, display: Rect) ?Window {
        for (s.windows) |w| {
            if (w.rect.contains(x, y) and w.rect.intersects(display)) return w;
        }
        return null;
    }
};

extern "c" fn CGWindowListCopyWindowInfo(option: u32, relative_to: u32) ?*anyopaque;
extern "c" fn getpid() c_int;

const on_screen_only: u32 = 1;
const exclude_desktop_elements: u32 = 16;

fn dictNumber(d: av.Object, key: [:0]const u8) ?f64 {
    const v = objc.msg(?av.Object, d, "objectForKey:", .{objc.nsString(key)}) orelse return null;
    return objc.msg(f64, v, "doubleValue", .{});
}

fn dictString(d: av.Object, key: [:0]const u8) []const u8 {
    const v = objc.msg(?av.Object, d, "objectForKey:", .{objc.nsString(key)}) orelse return "";
    return objc.fromNSString(v);
}

/// A frozen snapshot of the windows on screen, front to back, leaving out
/// nanoloom's own windows (the picker itself) and desktop chrome.
pub fn capture(gpa: std.mem.Allocator) Snapshot {
    var out: Snapshot = .{ .gpa = gpa };
    const pool = objc.Pool.push();
    defer pool.pop();
    const raw = CGWindowListCopyWindowInfo(on_screen_only | exclude_desktop_elements, 0) orelse return out;
    defer av.CFRelease(raw);
    const list: av.Object = @ptrCast(raw);
    const n = objc.msg(objc.NSUInteger, list, "count", .{});
    var buf: std.ArrayList(Window) = .empty;
    errdefer {
        for (buf.items) |w| gpa.free(w.owner);
        buf.deinit(gpa);
    }
    const me = getpid();
    for (0..n) |i| {
        const d = objc.msg(av.Object, list, "objectAtIndex:", .{@as(objc.NSUInteger, i)});
        const pid: i32 = @intFromFloat(dictNumber(d, "kCGWindowOwnerPID") orelse continue);
        if (pid == me) continue;
        const alpha = dictNumber(d, "kCGWindowAlpha") orelse 1;
        if (alpha <= 0.05) continue;
        const layer_f = dictNumber(d, "kCGWindowLayer") orelse 0;
        const layer: i32 = @intFromFloat(layer_f);
        if (layer < 0 or layer >= 500) continue;
        const bounds = objc.msg(?av.Object, d, "objectForKey:", .{objc.nsString("kCGWindowBounds")}) orelse continue;
        const x = dictNumber(bounds, "X") orelse continue;
        const y = dictNumber(bounds, "Y") orelse continue;
        const w = dictNumber(bounds, "Width") orelse continue;
        const h = dictNumber(bounds, "Height") orelse continue;
        if (w < 20 or h < 20) continue;
        const owner = dictString(d, "kCGWindowOwnerName");
        if (std.mem.eql(u8, owner, "Window Server")) continue;
        const id_f = dictNumber(d, "kCGWindowNumber") orelse continue;
        const owner_copy = gpa.dupe(u8, owner) catch continue;
        buf.append(gpa, .{
            .id = @intFromFloat(id_f),
            .pid = pid,
            .layer = layer,
            .rect = .{ .x = x, .y = y, .w = w, .h = h },
            .owner = owner_copy,
        }) catch {
            gpa.free(owner_copy);
            break;
        };
    }
    out.windows = buf.toOwnedSlice(gpa) catch &.{};
    return out;
}

// Accessibility (ApplicationServices): controls inside the window under
// the pointer. If permission is not granted the window itself is the only
// candidate, which still gives quick full-window selection.
extern "c" fn AXIsProcessTrusted() bool;
extern "c" fn AXUIElementCreateApplication(pid: i32) ?*anyopaque;
extern "c" fn AXUIElementCopyElementAtPosition(app: *anyopaque, x: f32, y: f32, out: *?*anyopaque) i32;
extern "c" fn AXUIElementCopyAttributeValue(el: *anyopaque, attr: *const anyopaque, out: *?*anyopaque) i32;
extern "c" fn AXValueGetValue(val: *anyopaque, typ: u32, out: *anyopaque) bool;
extern "c" fn AXUIElementSetMessagingTimeout(el: *anyopaque, timeout_seconds: f32) i32;

const ax_point_type: u32 = 1;
const ax_size_type: u32 = 2;

fn ignoredRole(role: []const u8) bool {
    const ignored = [_][]const u8{
        "AXStaticText",    "AXInlineText",        "AXLink",     "AXHeading",          "AXParagraph",
        "AXScrollBar",     "AXValueIndicator",    "AXSplitter", "AXMenuItemMarkChar", "AXMenuBar",
        "AXListMarker",    "AXTextMarkerRange",   "AXRuler",    "AXRulerMarker",      "AXGrowArea",
        "AXBusyIndicator", "AXProgressIndicator", "AXWindow",   "AXApplication",      "AXGroup",
        "AXScrollArea",    "AXList",              "AXOutline",  "AXTable",            "AXRow",
    };
    for (ignored) |r| if (std.mem.eql(u8, role, r)) return true;
    return false;
}

fn leafRole(role: []const u8) bool {
    const leaves = [_][]const u8{
        "AXButton",      "AXDockItem",   "AXMenuBarItem",      "AXCheckBox",           "AXRadioButton",
        "AXPopUpButton", "AXTextField",  "AXSearchField",      "AXTextArea",           "AXTab",
        "AXTabButton",   "AXMenuItem",   "AXCell",             "AXDisclosureTriangle", "AXColorWell",
        "AXSlider",      "AXMenuButton", "AXSegmentedControl", "AXIncrementor",        "AXComboBox",
        "AXImage",
    };
    for (leaves) |r| if (std.mem.eql(u8, role, r)) return true;
    return false;
}

fn acceptable(r: Rect, leaf: bool) bool {
    const min_w: f64 = if (leaf) 16 else 32;
    const min_h: f64 = if (leaf) 16 else 24;
    if (r.w < min_w or r.h < min_h) return false;
    const max_aspect_h: f64 = if (leaf) 24 else 20;
    const max_aspect_v: f64 = if (leaf) 14 else 12;
    return r.w <= r.h * max_aspect_h and r.h <= r.w * max_aspect_v;
}

fn readRect(el: *anyopaque) ?Rect {
    const pos_attr = objc.nsString("AXPosition");
    const size_attr = objc.nsString("AXSize");
    var pos_val: ?*anyopaque = null;
    var size_val: ?*anyopaque = null;
    defer if (pos_val) |v| av.CFRelease(v);
    defer if (size_val) |v| av.CFRelease(v);
    if (AXUIElementCopyAttributeValue(el, @ptrCast(pos_attr), &pos_val) != 0) return null;
    if (AXUIElementCopyAttributeValue(el, @ptrCast(size_attr), &size_val) != 0) return null;
    var p: av.CGPoint = undefined;
    var s: av.CGSize = undefined;
    if (!AXValueGetValue(pos_val.?, ax_point_type, &p)) return null;
    if (!AXValueGetValue(size_val.?, ax_size_type, &s)) return null;
    return .{ .x = p.x, .y = p.y, .w = s.width, .h = s.height };
}

fn readRole(el: *anyopaque, buf: *[64]u8) []const u8 {
    const attr = objc.nsString("AXRole");
    var v: ?*anyopaque = null;
    if (AXUIElementCopyAttributeValue(el, @ptrCast(attr), &v) != 0) return "";
    defer av.CFRelease(v.?);
    const obj: av.Object = @ptrCast(v.?);
    const s = objc.fromNSString(obj);
    const n = @min(s.len, buf.len);
    @memcpy(buf[0..n], s[0..n]);
    return buf[0..n];
}

/// The control hierarchy under `pt` inside the window's app, innermost
/// first, clamped to the display. Empty when Accessibility isn't granted or
/// the app can't answer in this process.
pub fn controlRects(gpa: std.mem.Allocator, pid: i32, pt: [2]f64, bounds: Rect) ![]Rect {
    if (!AXIsProcessTrusted()) return &.{};
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = AXUIElementCreateApplication(pid) orelse return &.{};
    defer av.CFRelease(app);
    // Keep a hung target app from blocking the picker's main thread.
    _ = AXUIElementSetMessagingTimeout(app, 0.04);
    var hit: ?*anyopaque = null;
    if (AXUIElementCopyElementAtPosition(app, @floatCast(pt[0]), @floatCast(pt[1]), &hit) != 0) return &.{};
    const first = hit orelse return &.{};
    defer av.CFRelease(first);
    var current = first;
    var owned_parent: ?*anyopaque = null;
    defer if (owned_parent) |p| av.CFRelease(p);
    var out: std.ArrayList(Rect) = .empty;
    errdefer out.deinit(gpa);
    const parent_attr = objc.nsString("AXParent");
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        _ = AXUIElementSetMessagingTimeout(current, 0.02);
        var role_buf: [64]u8 = undefined;
        const role = readRole(current, &role_buf);
        if (std.mem.eql(u8, role, "AXApplication") or std.mem.eql(u8, role, "AXWindow")) break;
        if (!ignoredRole(role)) {
            if (readRect(current)) |raw| {
                if (raw.contains(pt[0], pt[1])) {
                    const clamped = raw.intersection(bounds) orelse Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };
                    const leaf = leafRole(role);
                    if (clamped.w > 0 and clamped.h > 0 and acceptable(clamped, leaf) and !clamped.same(bounds, 1)) {
                        var dup = false;
                        for (out.items) |r| if (r.same(clamped, 2)) {
                            dup = true;
                            break;
                        };
                        if (!dup) try out.append(gpa, clamped);
                    }
                }
            }
        }
        var parent_val: ?*anyopaque = null;
        if (AXUIElementCopyAttributeValue(current, @ptrCast(parent_attr), &parent_val) != 0) break;
        const next = parent_val orelse break;
        if (owned_parent) |old| av.CFRelease(old);
        owned_parent = next;
        current = next;
    }
    return out.toOwnedSlice(gpa);
}

test "window hit testing picks the frontmost containing window clipped to display" {
    const gpa = std.testing.allocator;
    var s: Snapshot = .{ .gpa = gpa };
    defer s.deinit();
    var list = try gpa.alloc(Window, 2);
    list[0] = .{ .id = 1, .pid = 1, .layer = 0, .rect = .{ .x = 100, .y = 100, .w = 300, .h = 200 } };
    list[1] = .{ .id = 2, .pid = 2, .layer = 0, .rect = .{ .x = 0, .y = 0, .w = 500, .h = 400 } };
    s.windows = list;
    const display: Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 1000 };
    try std.testing.expectEqual(@as(u32, 1), s.windowAt(150, 150, display).?.id);
    try std.testing.expectEqual(@as(u32, 2), s.windowAt(20, 20, display).?.id);
    try std.testing.expect(s.windowAt(900, 900, display) == null);
    const clipped = list[1].rect.intersection(.{ .x = 100, .y = 100, .w = 50, .h = 50 }).?;
    try std.testing.expectEqual(Rect{ .x = 100, .y = 100, .w = 50, .h = 50 }, clipped);
}
