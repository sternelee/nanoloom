//! Pixel-level visual detection, ported from MSnip's VisualDetector and
//! VisualPanelDetector: scans a frozen screenshot for closed rectangular
//! boundaries around the pointer, verifies all four edges with adaptive
//! rounded-corner tolerance, detects long enclosing panels/sidebars, and
//! normalizes/deduplicates the hierarchy. Works without Accessibility
//! permission for pixel-only cards, images and custom UI.
const std = @import("std");
const av = @import("av.zig");
const snap = @import("snap.zig");

pub const RGB = struct { r: i64, g: i64, b: i64 };

/// A frozen display screenshot in 32-bit BGRA (top-left row first).
pub const Bitmap = struct {
    gpa: std.mem.Allocator,
    width: i64,
    height: i64,
    stride: usize,
    pixels: []u8,
    r_idx: usize = 2,
    g_idx: usize = 1,
    b_idx: usize = 0,

    pub fn deinit(b: *Bitmap) void {
        b.gpa.free(b.pixels);
        b.* = .{ .gpa = b.gpa, .width = 0, .height = 0, .stride = 0, .pixels = &.{} };
    }

    pub fn sample(b: *const Bitmap, px: i64, py: i64) RGB {
        if (b.width <= 0 or b.height <= 0 or b.pixels.len == 0) return .{ .r = 128, .g = 128, .b = 128 };
        const cx = @min(@max(px, 0), b.width - 1);
        const cy = @min(@max(py, 0), b.height - 1);
        const off: usize = @as(usize, @intCast(cy)) * b.stride + @as(usize, @intCast(cx)) * 4;
        if (off + 3 >= b.pixels.len) return .{ .r = 128, .g = 128, .b = 128 };
        return .{ .r = b.pixels[off + b.r_idx], .g = b.pixels[off + b.g_idx], .b = b.pixels[off + b.b_idx] };
    }
};

extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
extern "c" fn CGImageGetWidth(img: *anyopaque) usize;
extern "c" fn CGImageGetHeight(img: *anyopaque) usize;
extern "c" fn CGColorSpaceCreateDeviceRGB() ?*anyopaque;
extern "c" fn CGBitmapContextCreate(data: ?*anyopaque, w: usize, h: usize, bits: usize, row: usize, space: ?*anyopaque, info: u32) ?*anyopaque;
extern "c" fn CGContextDrawImage(ctx: *anyopaque, rect: av.CGRect, img: *anyopaque) void;

/// Freezes one display's pixels for visual detection. Null when screen
/// capture isn't permitted or the legacy display capture is unavailable.
pub fn captureDisplay(gpa: std.mem.Allocator, display_id: u32) ?Bitmap {
    const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
    const raw = dlsym(rtld_default, "CGDisplayCreateImage") orelse return null;
    const create: *const fn (u32) callconv(.c) ?*anyopaque = @ptrCast(@alignCast(raw));
    const img = create(display_id) orelse return null;
    defer av.CFRelease(img);
    const w = CGImageGetWidth(img);
    const h = CGImageGetHeight(img);
    if (w == 0 or h == 0) return null;
    const pixels = gpa.alloc(u8, w * h * 4) catch return null;
    errdefer gpa.free(pixels);
    const space = CGColorSpaceCreateDeviceRGB() orelse return null;
    defer av.CFRelease(space);
    // Premultiplied first, little endian: BGRA in memory (same as art.zig).
    const ctx = CGBitmapContextCreate(pixels.ptr, w, h, 8, w * 4, space, 2 | (2 << 12)) orelse return null;
    defer av.CFRelease(ctx);
    CGContextDrawImage(ctx, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) } }, img);
    return .{ .gpa = gpa, .width = @intCast(w), .height = @intCast(h), .stride = w * 4, .pixels = pixels };
}

fn absi(v: i64) i64 {
    return if (v < 0) -v else v;
}

fn roundI(v: f64) i64 {
    return @intFromFloat(@round(v));
}

fn rgbDiff(a: RGB, b: RGB) i64 {
    return absi(a.r - b.r) + absi(a.g - b.g) + absi(a.b - b.b);
}

fn sampleAxis(s: *const Bitmap, horizontal: bool, main: i64, cross: i64) RGB {
    return if (horizontal) s.sample(cross, main) else s.sample(main, cross);
}

fn edgeStrength(s: *const Bitmap, horizontal: bool, main: i64, cross: i64, sharp: i64, wide: i64) i64 {
    const a = sampleAxis(s, horizontal, main - sharp, cross);
    const m = sampleAxis(s, horizontal, main, cross);
    const b = sampleAxis(s, horizontal, main + sharp, cross);
    const sharp_diff = @max(rgbDiff(a, b), @max(rgbDiff(a, m), rgbDiff(m, b)));
    const wide_diff = rgbDiff(sampleAxis(s, horizontal, main - wide, cross), sampleAxis(s, horizontal, main + wide, cross));
    return @max(sharp_diff, wide_diff);
}

fn bestEdgeHit(s: *const Bitmap, horizontal: bool, main: i64, cross: i64, sharp: i64, wide: i64, min_strength: i64) ?i64 {
    const s0 = edgeStrength(s, horizontal, main, cross, sharp, wide);
    const sm = edgeStrength(s, horizontal, main - 1, cross, sharp, wide);
    const sp = edgeStrength(s, horizontal, main + 1, cross, sharp, wide);
    var best_m = main;
    var best_s = s0;
    if (sm > best_s) {
        best_s = sm;
        best_m = main - 1;
    }
    if (sp > best_s) {
        best_s = sp;
        best_m = main + 1;
    }
    return if (best_s >= min_strength) best_m else null;
}

fn checkEdgeSpan(s: *const Bitmap, horizontal: bool, main: i64, start: i64, end: i64, sharp: i64, wide: i64, scale: f64, min_strength: i64) bool {
    const span = end - start;
    if (span <= 0) return false;
    if (bestEdgeHit(s, horizontal, main, start, sharp, wide, min_strength) == null) return false;
    if (bestEdgeHit(s, horizontal, main, end, sharp, wide, min_strength) == null) return false;
    const step_px = @max(@as(i64, 4), roundI(6.0 * scale));
    const samples_i = roundI(@as(f64, @floatFromInt(span)) / @as(f64, @floatFromInt(step_px))) + 1;
    const samples: i64 = @max(14, @min(28, samples_i));
    const max_misses: i64 = @max(1, @divTrunc(samples, 14));
    var misses: i64 = 0;
    var consec: i64 = 0;
    var hits: i64 = 0;
    var pos_step: i64 = 0;
    var neg_step: i64 = 0;
    var pos_stroke: i64 = 0;
    var neg_stroke: i64 = 0;
    var neg_smooth: i64 = 0;
    var pos_smooth: i64 = 0;
    var prev_neg: ?RGB = null;
    var prev_pos: ?RGB = null;
    var i: i64 = 0;
    while (i < samples) : (i += 1) {
        const c = start + @divTrunc(span * i, @max(samples - 1, 1));
        const mm = bestEdgeHit(s, horizontal, main, c, sharp, wide, min_strength) orelse {
            misses += 1;
            consec += 1;
            if (consec >= 2 or misses > max_misses) return false;
            continue;
        };
        consec = 0;
        hits += 1;
        const neg = sampleAxis(s, horizontal, mm - wide, c);
        const mid = sampleAxis(s, horizontal, mm, c);
        const pos = sampleAxis(s, horizontal, mm + wide, c);
        const aa = sampleAxis(s, horizontal, mm - sharp, c);
        const bb = sampleAxis(s, horizontal, mm + sharp, c);
        const step_delta = (pos.r + pos.g + pos.b) - (neg.r + neg.g + neg.b);
        if (step_delta >= 12) pos_step += 1 else if (step_delta <= -12) neg_step += 1;
        const stroke_delta = 2 * (mid.r + mid.g + mid.b) - (aa.r + aa.g + aa.b) - (bb.r + bb.g + bb.b);
        if (stroke_delta >= 20) pos_stroke += 1 else if (stroke_delta <= -20) neg_stroke += 1;
        if (prev_neg) |pn| if (rgbDiff(neg, pn) <= 32) {
            neg_smooth += 1;
        };
        if (prev_pos) |pp| if (rgbDiff(pos, pp) <= 32) {
            pos_smooth += 1;
        };
        prev_neg = neg;
        prev_pos = pos;
    }
    if (hits < 4) return false;
    const pairs = @max(@as(i64, 1), hits - 1);
    const consistent_step = @max(pos_step, neg_step) * 100 >= hits * 70;
    const consistent_stroke = @max(pos_stroke, neg_stroke) * 100 >= hits * 70;
    const smooth_side = @max(neg_smooth, pos_smooth) * 100 >= pairs * 72;
    return consistent_step or consistent_stroke or smooth_side;
}

fn checkEdgeAdaptive(s: *const Bitmap, horizontal: bool, main: i64, start: i64, end: i64, sharp: i64, wide: i64, scale: f64, start_is_limit: bool, end_is_limit: bool, min_strength: i64) bool {
    const span = end - start;
    const c1 = @min(roundI(5.0 * scale), @divTrunc(span, 8));
    if (checkEdgeSpan(s, horizontal, main, start + c1, end - c1, sharp, wide, scale, min_strength)) return true;
    const c2 = @min(roundI(22.0 * scale), @divTrunc(span, 4));
    if (span < roundI(28.0 * scale) or c2 <= c1) return false;
    const probe_out = @max(@as(i64, 4), roundI(8.0 * scale));
    const out1 = main - probe_out;
    const out2 = main + probe_out;
    const main_limit = if (horizontal) s.height else s.width;
    const in_bounds = out1 > 1 and out2 < main_limit - 2;
    const start_blocked = start_is_limit or (in_bounds and
        bestEdgeHit(s, !horizontal, start, out1, sharp, wide, min_strength) != null and
        bestEdgeHit(s, !horizontal, start, out2, sharp, wide, min_strength) != null);
    const end_blocked = end_is_limit or (in_bounds and
        bestEdgeHit(s, !horizontal, end, out1, sharp, wide, min_strength) != null and
        bestEdgeHit(s, !horizontal, end, out2, sharp, wide, min_strength) != null);
    if (start_blocked and end_blocked) return false;
    const c_start = start + (if (start_blocked) c1 else c2);
    const c_end = end - (if (end_blocked) c1 else c2);
    const min_span = roundI((if (horizontal) @as(f64, 14.0) else 10.0) * scale);
    if (c_end - c_start < min_span) return false;
    return checkEdgeSpan(s, horizontal, main, c_start, c_end, sharp, wide, scale, min_strength);
}

fn checkHorizontalEdge(s: *const Bitmap, y: i64, lx: i64, rx: i64, sharp: i64, wide: i64, scale: f64, left_limit: bool, right_limit: bool, min_strength: i64) bool {
    return checkEdgeAdaptive(s, true, y, lx, rx, sharp, wide, scale, left_limit, right_limit, min_strength);
}

fn checkVerticalEdge(s: *const Bitmap, x: i64, ty: i64, by: i64, sharp: i64, wide: i64, scale: f64, top_limit: bool, bottom_limit: bool, min_strength: i64) bool {
    return checkEdgeAdaptive(s, false, x, ty, by, sharp, wide, scale, top_limit, bottom_limit, min_strength);
}

fn refinePeak(s: *const Bitmap, horizontal: bool, center: i64, cross: i64, min_cross: i64, max_cross: i64, radius: i64) i64 {
    const cs = [3]i64{
        @max(min_cross + 1, cross - 3),
        cross,
        @min(max_cross - 1, cross + 3),
    };
    var best_m = center;
    var best_score: i64 = -1;
    var m = center - radius;
    while (m <= center + radius) : (m += 1) {
        var score: i64 = 0;
        for (cs) |c| {
            const prev = sampleAxis(s, horizontal, m - 1, c);
            const cur = sampleAxis(s, horizontal, m, c);
            const next = sampleAxis(s, horizontal, m + 1, c);
            score += rgbDiff(prev, next) * 2 + rgbDiff(prev, cur);
        }
        if (score > best_score) {
            best_score = score;
            best_m = m;
        }
    }
    return best_m;
}

fn passesLocalProbes(s: *const Bitmap, horizontal: bool, main: i64, at_cross: i64, offsets: []const i64, min_cross: i64, max_cross: i64, sharp: i64, wide: i64) bool {
    var hits: i64 = 0;
    var tested: i64 = 0;
    for (offsets) |d| {
        const c = at_cross + d;
        if (c <= min_cross or c >= max_cross) continue;
        tested += 1;
        if (edgeStrength(s, horizontal, main, c, sharp, wide) >= 18) hits += 1;
    }
    return tested >= 2 and hits * 4 >= tested * 3;
}

fn scanCandidates(gpa: std.mem.Allocator, out: *std.ArrayList(i64), s: *const Bitmap, horizontal: bool, from_main: i64, to_main: i64, dir: i64, at_cross: i64, min_cross: i64, max_cross: i64, gap: i64, sharp: i64, wide: i64, scale: f64) !void {
    var m = from_main + dir * @max(@as(i64, 2), sharp);
    var last_m = from_main;
    const raw_long = if (horizontal) [_]i64{ -18, -9, 9, 18 } else [_]i64{ -16, -8, 8, 16 };
    const raw_short = if (horizontal) [_]i64{ -8, -4, 4, 8 } else [_]i64{ -7, -3, 3, 7 };
    var long_offsets: [4]i64 = undefined;
    var short_offsets: [4]i64 = undefined;
    for (raw_long, 0..) |v, i| long_offsets[i] = roundI(@as(f64, @floatFromInt(v)) * scale);
    for (raw_short, 0..) |v, i| short_offsets[i] = roundI(@as(f64, @floatFromInt(v)) * scale);
    while ((if (dir > 0) m < to_main - sharp else m > to_main + sharp) and out.items.len < 20) {
        if (absi(m - last_m) >= gap and edgeStrength(s, horizontal, m, at_cross, sharp, wide) >= 20) {
            const is_long = passesLocalProbes(s, horizontal, m, at_cross, &long_offsets, min_cross, max_cross, sharp, wide);
            const is_short = !is_long and out.items.len < 12 and
                passesLocalProbes(s, horizontal, m, at_cross, &short_offsets, min_cross, max_cross, sharp, wide);
            if (is_long or is_short) {
                const exact = refinePeak(s, horizontal, m, at_cross, min_cross, max_cross, wide + 1);
                if (out.items.len == 0 or absi(out.items[out.items.len - 1] - exact) >= @divTrunc(gap, 2)) {
                    try out.append(gpa, exact);
                    last_m = exact;
                    m = exact + dir * gap;
                    continue;
                }
            }
        }
        m += dir;
    }
}

fn containsRect(a: snap.Rect, b: snap.Rect) bool {
    return a.x <= b.x and a.y <= b.y and a.x + a.w >= b.x + b.w and a.y + a.h >= b.y + b.h;
}

pub fn iou(a: snap.Rect, b: snap.Rect) f64 {
    const inter = a.intersection(b) orelse return 0;
    const ia = inter.area();
    const ua = a.area() + b.area() - ia;
    return if (ua > 0) ia / ua else 0;
}

/// Sorts small to large and merges redundant wrappers by close edges (5pt)
/// and IoU (0.86), keeping each level of the hierarchy.
pub fn normalizeHierarchy(gpa: std.mem.Allocator, rects: []const snap.Rect, min_size: f64) ![]snap.Rect {
    var sorted: std.ArrayList(snap.Rect) = .empty;
    defer sorted.deinit(gpa);
    for (rects) |r| {
        if (r.w >= min_size and r.h >= min_size and std.math.isFinite(r.w) and std.math.isFinite(r.h)) try sorted.append(gpa, r);
    }
    std.mem.sort(snap.Rect, sorted.items, {}, struct {
        fn lt(_: void, a: snap.Rect, b: snap.Rect) bool {
            return a.area() < b.area();
        }
    }.lt);
    var result: std.ArrayList(snap.Rect) = .empty;
    errdefer result.deinit(gpa);
    for (sorted.items) |r| {
        const rounded: snap.Rect = .{
            .x = @round(r.x),
            .y = @round(r.y),
            .w = @round(r.w),
            .h = @round(r.h),
        };
        var redundant = false;
        for (result.items) |e| {
            const close_edges = @abs(e.x - rounded.x) <= 5 and
                @abs(e.y - rounded.y) <= 5 and
                @abs((e.x + e.w) - (rounded.x + rounded.w)) <= 5 and
                @abs((e.y + e.h) - (rounded.y + rounded.h)) <= 5;
            if (close_edges or iou(e, rounded) > 0.86) {
                redundant = true;
                break;
            }
        }
        if (!redundant) try result.append(gpa, rounded);
    }
    return result.toOwnedSlice(gpa);
}

/// Detects closed UI rectangles containing `point` within `limit` (local
/// points, top-left origin), sorted small to large.
pub fn detectVisualRects(gpa: std.mem.Allocator, point: [2]f64, limit: snap.Rect, s: *const Bitmap, scale: f64) ![]snap.Rect {
    if (scale <= 0 or !limit.contains(point[0], point[1])) return gpa.alloc(snap.Rect, 0);
    const px = roundI(point[0] * scale);
    const py = roundI(point[1] * scale);
    const min_x = @max(@as(i64, 0), roundI(limit.x * scale));
    const max_x = @min(s.width - 1, roundI((limit.x + limit.w) * scale));
    const min_y = @max(@as(i64, 0), roundI(limit.y * scale));
    const max_y = @min(s.height - 1, roundI((limit.y + limit.h) * scale));
    const min_w = roundI(24.0 * scale);
    const min_h = roundI(18.0 * scale);
    if (max_x - min_x < min_w or max_y - min_y < min_h or
        !(px > min_x and px < max_x and py > min_y and py < max_y)) return gpa.alloc(snap.Rect, 0);
    const sharp = @max(@as(i64, 1), roundI(scale));
    const wide = @max(@as(i64, 2), roundI(1.5 * scale));
    const gap = @max(@as(i64, 6), roundI(7.0 * scale));

    var lefts: std.ArrayList(i64) = .empty;
    defer lefts.deinit(gpa);
    var rights: std.ArrayList(i64) = .empty;
    defer rights.deinit(gpa);
    var tops: std.ArrayList(i64) = .empty;
    defer tops.deinit(gpa);
    var bottoms: std.ArrayList(i64) = .empty;
    defer bottoms.deinit(gpa);
    try scanCandidates(gpa, &lefts, s, false, px, min_x, -1, py, min_y, max_y, gap, sharp, wide, scale);
    try scanCandidates(gpa, &rights, s, false, px, max_x, 1, py, min_y, max_y, gap, sharp, wide, scale);
    try scanCandidates(gpa, &tops, s, true, py, min_y, -1, px, min_x, max_x, gap, sharp, wide, scale);
    try scanCandidates(gpa, &bottoms, s, true, py, max_y, 1, px, min_x, max_x, gap, sharp, wide, scale);
    if (lefts.items.len == 0 or lefts.items[lefts.items.len - 1] != min_x) try lefts.append(gpa, min_x);
    if (rights.items.len == 0 or rights.items[rights.items.len - 1] != max_x) try rights.append(gpa, max_x);
    if (tops.items.len == 0 or tops.items[tops.items.len - 1] != min_y) try tops.append(gpa, min_y);
    if (bottoms.items.len == 0 or bottoms.items[bottoms.items.len - 1] != max_y) try bottoms.append(gpa, max_y);

    var verified: std.ArrayList(snap.Rect) = .empty;
    defer verified.deinit(gpa);
    for (lefts.items) |lx| {
        const left_limit = lx <= min_x + 2;
        for (rights.items) |rx| {
            if (rx - lx < min_w) continue;
            const right_limit = rx >= max_x - 2;
            const w = rx - lx;
            const h_min_strength: i64 = if (left_limit and right_limit) 24 else 18;
            for (tops.items) |ty| {
                if (!(ty <= min_y + 2 or checkHorizontalEdge(s, ty, lx, rx, sharp, wide, scale, left_limit, right_limit, h_min_strength))) continue;
                const top_limit = ty <= min_y + 2;
                for (bottoms.items) |by| {
                    if (by - ty < min_h) continue;
                    if (!(by >= max_y - 2 or checkHorizontalEdge(s, by, lx, rx, sharp, wide, scale, left_limit, right_limit, h_min_strength))) continue;
                    const bottom_limit = by >= max_y - 2;
                    const h = by - ty;
                    const thin_wide = (w > h * 18) and (@as(f64, @floatFromInt(h)) / scale < 28);
                    const thin_tall = (h > w * 14) and (@as(f64, @floatFromInt(w)) / scale < 44);
                    if (w > h * 24 or h > w * 16 or thin_wide or thin_tall) continue;
                    if (left_limit and right_limit and top_limit and bottom_limit) continue;
                    const v_min_strength: i64 = if (top_limit and bottom_limit) 24 else 18;
                    if (!(left_limit or checkVerticalEdge(s, lx, ty, by, sharp, wide, scale, top_limit, bottom_limit, v_min_strength))) continue;
                    if (!(right_limit or checkVerticalEdge(s, rx, ty, by, sharp, wide, scale, top_limit, bottom_limit, v_min_strength))) continue;
                    const rect = snap.Rect{
                        .x = @as(f64, @floatFromInt(lx)) / scale,
                        .y = @as(f64, @floatFromInt(ty)) / scale,
                        .w = @as(f64, @floatFromInt(w)) / scale,
                        .h = @as(f64, @floatFromInt(h)) / scale,
                    };
                    const clipped = rect.intersection(limit) orelse continue;
                    if (clipped.contains(point[0], point[1])) try verified.append(gpa, clipped);
                }
            }
        }
    }
    return normalizeHierarchy(gpa, verified.items, 16);
}

/// Whether `rect` has a real visible boundary in the frozen pixels (used
/// to validate semantic/AX candidates that may be invisible wrappers).
pub fn hasVisualBoundary(rect: snap.Rect, limit: snap.Rect, s: *const Bitmap, scale: f64) bool {
    if (scale <= 0 or rect.w < 20 or rect.h < 18) return false;
    const lx = @max(@as(i64, 0), roundI(rect.x * scale));
    const rx = @min(s.width - 1, roundI((rect.x + rect.w) * scale));
    const ty = @max(@as(i64, 0), roundI(rect.y * scale));
    const by = @min(s.height - 1, roundI((rect.y + rect.h) * scale));
    if (rx - lx < 14 or by - ty < 12) return false;
    const sharp = @max(@as(i64, 1), roundI(scale));
    const wide = @max(@as(i64, 2), roundI(1.5 * scale));
    const tol: f64 = 3.5;
    const touches_top = @abs(rect.y - limit.y) <= tol;
    const touches_bottom = @abs((rect.y + rect.h) - (limit.y + limit.h)) <= tol;
    const touches_left = @abs(rect.x - limit.x) <= tol;
    const touches_right = @abs((rect.x + rect.w) - (limit.x + limit.w)) <= tol;
    var interior: i64 = 0;
    var visible: i64 = 0;
    if (!touches_top) {
        interior += 1;
        if (checkHorizontalEdge(s, ty, lx, rx, sharp, wide, scale, touches_left, touches_right, 18) or
            (by - ty > sharp * 4 and checkHorizontalEdge(s, ty + sharp, lx, rx, sharp, wide, scale, touches_left, touches_right, 18))) visible += 1;
    }
    if (!touches_bottom) {
        interior += 1;
        if (checkHorizontalEdge(s, by, lx, rx, sharp, wide, scale, touches_left, touches_right, 18) or
            (by - ty > sharp * 4 and checkHorizontalEdge(s, by - sharp, lx, rx, sharp, wide, scale, touches_left, touches_right, 18))) visible += 1;
    }
    if (!touches_left) {
        interior += 1;
        if (checkVerticalEdge(s, lx, ty, by, sharp, wide, scale, touches_top, touches_bottom, 18) or
            (rx - lx > sharp * 4 and checkVerticalEdge(s, lx + sharp, ty, by, sharp, wide, scale, touches_top, touches_bottom, 18))) visible += 1;
    }
    if (!touches_right) {
        interior += 1;
        if (checkVerticalEdge(s, rx, ty, by, sharp, wide, scale, touches_top, touches_bottom, 18) or
            (rx - lx > sharp * 4 and checkVerticalEdge(s, rx - sharp, ty, by, sharp, wide, scale, touches_top, touches_bottom, 18))) visible += 1;
    }
    if (interior == 0) return false;
    if (interior <= 3) return visible == interior;
    return visible >= 3;
}

// MARK: - Long-side panels/sidebars/drawers/dialogs (VisualPanelDetector)

pub fn isPanelShape(r: snap.Rect) bool {
    return r.w >= 96 and r.h >= 160 and r.h >= r.w * 1.32;
}

fn isDrawerOrPanelShape(r: snap.Rect, bounds: snap.Rect) bool {
    if (!(r.w >= 96 and r.h >= 120 and r.h >= r.w * 0.45)) return false;
    const ba = bounds.area();
    return ba > 0 and r.area() < ba * 0.90;
}

const Side = struct { x: i64, top: ?i64 = null, bottom: ?i64 = null };

const PanelFrameProbe = struct {
    sampler: *const Bitmap,
    scale: f64,
    bounds: snap.Rect,
    x0: i64,
    x1: i64,
    y0: i64,
    y1: i64,
    step: i64,
    corner: i64,

    const min_contrast: i64 = 5;

    fn init(bounds: snap.Rect, s: *const Bitmap, scale: f64) PanelFrameProbe {
        const x0 = @max(@as(i64, 0), roundI(bounds.x * scale));
        const x1 = @min(s.width, roundI((bounds.x + bounds.w) * scale));
        const y0 = @max(@as(i64, 0), roundI(bounds.y * scale));
        const y1 = @min(s.height, roundI((bounds.y + bounds.h) * scale));
        const step = @max(@as(i64, 1), roundI(8.0 * scale));
        const corner = @max(@as(i64, 1), roundI(22.0 * scale)) + step;
        return .{ .sampler = s, .scale = scale, .bounds = bounds, .x0 = x0, .x1 = x1, .y0 = y0, .y1 = y1, .step = step, .corner = corner };
    }

    fn contrast(self: *const PanelFrameProbe, x: i64, y: i64, dx: i64, dy: i64) i64 {
        const a = self.sampler.sample(x, y);
        const b = self.sampler.sample(x - dx, y - dy);
        return rgbDiff(a, b);
    }

    fn verticalEdge(self: *const PanelFrameProbe, x: i64, y: i64) bool {
        return self.contrast(x, y, 1, 0) >= min_contrast;
    }

    fn straightVerticalEdge(self: *const PanelFrameProbe, x: i64, y: i64) bool {
        if (!self.verticalEdge(x, y)) return false;
        if (y > self.y0 and (self.contrast(x, y, 0, 1) <= 24 or self.contrast(x - 1, y, 0, 1) <= 24)) return true;
        return y + 1 < self.y1 and (self.contrast(x, y + 1, 0, 1) <= 24 or self.contrast(x - 1, y + 1, 0, 1) <= 24);
    }

    fn verified(self: *const PanelFrameProbe, x: i64, top: i64, bottom: i64) bool {
        const sharp = @max(@as(i64, 1), roundI(self.scale));
        const wide = @max(@as(i64, 2), roundI(1.5 * self.scale));
        return checkVerticalEdge(self.sampler, x, top, bottom, sharp, wide, self.scale, top == self.y0, bottom == self.y1, min_contrast);
    }

    fn hasVisibleSides(self: *const PanelFrameProbe, rect: snap.Rect) bool {
        const left = roundI(rect.x * self.scale);
        const right = roundI((rect.x + rect.w) * self.scale);
        const top = roundI((rect.y + rect.h / 3.0) * self.scale);
        const bottom = roundI((rect.y + rect.h - rect.h / 3.0) * self.scale);
        const tol = roundI(3.0 * self.scale);
        var count: usize = 0;
        var ok = true;
        for ([2]i64{ left, right }) |x| {
            if (x > self.x0 + tol and x < self.x1 - tol) {
                count += 1;
                if (!self.verified(x, top, bottom)) ok = false;
            }
        }
        return count > 0 and ok;
    }

    fn sides(self: *const PanelFrameProbe, gpa: std.mem.Allocator, start: i64, y: i64, direction: i64) ![]Side {
        const limit = if (direction < 0) self.x0 else self.x1;
        const dist = @min(absi(limit - start), @as(i64, @intFromFloat(@as(f64, @floatFromInt(self.x1 - self.x0)) * 0.90)));
        var result: std.ArrayList(Side) = .empty;
        errdefer result.deinit(gpa);
        var offset: i64 = 0;
        while (offset < dist) : (offset += 1) {
            const x = start + offset * direction;
            if (!(x > self.x0 and x < self.x1 and self.straightVerticalEdge(x, y))) continue;
            if (result.items.len > 0 and absi(x - result.items[result.items.len - 1].x) <= 2) continue;
            var top = y;
            var bottom = y;
            while (top - self.step >= self.y0) {
                if (self.straightVerticalEdge(x, top - self.step)) {
                    top -= self.step;
                } else if (top - 2 * self.step >= self.y0 and self.straightVerticalEdge(x, top - 2 * self.step)) {
                    top -= 2 * self.step;
                } else break;
            }
            while (bottom + self.step < self.y1) {
                if (self.straightVerticalEdge(x, bottom + self.step)) {
                    bottom += self.step;
                } else if (bottom + 2 * self.step < self.y1 and self.straightVerticalEdge(x, bottom + 2 * self.step)) {
                    bottom += 2 * self.step;
                } else break;
            }
            if (@as(f64, @floatFromInt(bottom - top + 2 * self.corner)) < 120.0 * self.scale) continue;
            try result.append(gpa, .{ .x = x, .top = top, .bottom = bottom });
            if (result.items.len == 8) break;
        }
        try result.append(gpa, .{ .x = limit });
        return result.toOwnedSlice(gpa);
    }

    fn cap(self: *const PanelFrameProbe, near: i64, direction: i64, left: Side, right: Side) ?i64 {
        const limit = if (direction < 0) self.y0 else self.y1;
        const first = @min(self.y1 - 1, @max(self.y0 + 1, near + direction * self.corner));
        const last = @min(self.y1 - 1, @max(self.y0 + 1, near - direction * self.step));
        const span_w = right.x - left.x;
        const m1 = left.x + @divTrunc(span_w, 4);
        const m2 = @divTrunc(left.x + right.x, 2);
        const m3 = right.x - @divTrunc(span_w, 4);
        const sharp = @max(@as(i64, 1), roundI(self.scale));
        const wide = @max(@as(i64, 2), roundI(1.5 * self.scale));
        var best_y: ?i64 = null;
        var best_score: i64 = -1;
        const step_y = -direction;
        var y = first;
        while (if (step_y > 0) y <= last else y >= last) : (y += step_y) {
            const s1 = self.contrast(m1, y, 0, 1);
            const s2 = self.contrast(m2, y, 0, 1);
            const s3 = self.contrast(m3, y, 0, 1);
            if (@max(s1, @max(s2, s3)) < min_contrast) continue;
            const score = s1 + s2 + s3;
            if (!(score > best_score and checkHorizontalEdge(self.sampler, y, left.x, right.x, sharp, wide, self.scale, left.top == null, right.top == null, min_contrast))) continue;
            best_score = score;
            best_y = y;
        }
        if (best_y) |hit| return hit;
        if (absi(near - limit) > self.corner) return null;
        const last_row = if (direction < 0) self.y0 else self.y1 - 1;
        const inset = @min(self.corner - self.step, @divTrunc(span_w, 4));
        var left_reaches = left.top == null;
        if (!left_reaches) {
            var i: i64 = 0;
            while (i <= inset) : (i += 1) {
                if (self.verticalEdge(left.x + i, last_row)) {
                    left_reaches = true;
                    break;
                }
            }
        }
        var right_reaches = right.top == null;
        if (!right_reaches) {
            var i: i64 = 0;
            while (i <= inset) : (i += 1) {
                if (self.verticalEdge(right.x - i, last_row)) {
                    right_reaches = true;
                    break;
                }
            }
        }
        return if (left_reaches and right_reaches) limit else null;
    }

    fn frames(self: *const PanelFrameProbe, gpa: std.mem.Allocator, point: [2]f64) ![]snap.Rect {
        const px: i64 = @intFromFloat(@floor(point[0] * self.scale));
        const py: i64 = @intFromFloat(@floor(point[1] * self.scale));
        if (!(px >= self.x0 and px < self.x1 and py >= self.y0 and py < self.y1)) return gpa.alloc(snap.Rect, 0);
        const lefts = try self.sides(gpa, px, py, -1);
        defer gpa.free(lefts);
        const rights = try self.sides(gpa, px + 1, py, 1);
        defer gpa.free(rights);
        var found: std.ArrayList(snap.Rect) = .empty;
        errdefer found.deinit(gpa);
        for (lefts) |left| {
            for (rights) |right| {
                const width = @as(f64, @floatFromInt(right.x - left.x)) / self.scale;
                if (width < 96) continue;
                const span = if (left.top != null) left else if (right.top != null) right else continue;
                if (left.top != null and right.top != null) {
                    const d_top = absi(left.top.? - right.top.?);
                    const d_bottom = absi(left.bottom.? - right.bottom.?);
                    if (@max(d_top, d_bottom) > self.corner) continue;
                }
                const count = span.bottom.? - span.top.? + 1;
                const min_height = @max(@as(f64, 120.0), width * 0.45);
                if (@as(f64, @floatFromInt(count + 2 * self.corner)) / self.scale < min_height) continue;
                const top = self.cap(span.top.?, -1, left, right) orelse continue;
                const bottom = self.cap(span.bottom.?, 1, left, right) orelse continue;
                const rect: snap.Rect = .{
                    .x = @as(f64, @floatFromInt(left.x)) / self.scale,
                    .y = @as(f64, @floatFromInt(top)) / self.scale,
                    .w = width,
                    .h = @as(f64, @floatFromInt(bottom - top)) / self.scale,
                };
                if (!isDrawerOrPanelShape(rect, self.bounds) or !rect.contains(point[0], point[1])) continue;
                if (left.top != null and !self.verified(left.x, top, bottom)) continue;
                if (right.top != null and !self.verified(right.x, top, bottom)) continue;
                try found.append(gpa, rect);
            }
        }
        return found.toOwnedSlice(gpa);
    }
};

/// Long-side panels/sidebars/drawers/dialogs containing `point`, sorted
/// small to large. `semantic_frames` may add AX pane bounds.
pub fn enclosingPanels(gpa: std.mem.Allocator, point: [2]f64, bounds: snap.Rect, s: *const Bitmap, scale: f64, semantic_frames: []const snap.Rect) ![]snap.Rect {
    if (!(scale > 0 and bounds.contains(point[0], point[1]) and bounds.h >= 140 and bounds.w >= 96)) return gpa.alloc(snap.Rect, 0);
    const probe = PanelFrameProbe.init(bounds, s, scale);
    const detected_list = try probe.frames(gpa, point);
    defer gpa.free(detected_list);
    var detected: std.ArrayList(snap.Rect) = .empty;
    defer detected.deinit(gpa);
    try detected.appendSlice(gpa, detected_list);

    var panes: std.ArrayList(snap.Rect) = .empty;
    defer panes.deinit(gpa);
    for (semantic_frames) |p| {
        if (p.contains(point[0], point[1]) and containsRect(bounds, p) and isDrawerOrPanelShape(p, bounds) and p.w <= bounds.w * 0.85) try panes.append(gpa, p);
    }
    std.mem.sort(snap.Rect, panes.items, {}, struct {
        fn lt(_: void, a: snap.Rect, b: snap.Rect) bool {
            return a.area() < b.area();
        }
    }.lt);
    for (panes.items) |pane| {
        if (!probe.hasVisibleSides(pane)) continue;
        var replaced = false;
        for (detected.items, 0..) |d, i| {
            if (@abs(d.x - pane.x) <= 3 and @abs((d.x + d.w) - (pane.x + pane.w)) <= 3) {
                const expanded = snap.Rect{ .x = pane.x - 2, .y = pane.y - 2, .w = pane.w + 4, .h = pane.h + 4 };
                if (containsRect(expanded, d)) {
                    detected.items[i] = pane;
                    replaced = true;
                }
                break;
            }
        }
        if (!replaced) try detected.append(gpa, pane);
    }
    return normalizeHierarchy(gpa, detected.items, 96);
}

test "visual detector finds a framed card in a synthetic screenshot" {
    const gpa = std.testing.allocator;
    const w: usize = 220;
    const h: usize = 160;
    const pixels = try gpa.alloc(u8, w * h * 4);
    // Dark gray background.
    for (0..w * h) |i| {
        pixels[i * 4 + 0] = 40;
        pixels[i * 4 + 1] = 40;
        pixels[i * 4 + 2] = 40;
        pixels[i * 4 + 3] = 255;
    }
    // A light 2px frame: x 40..180, y 30..130.
    for (30..131) |yy| {
        for (40..181) |xx| {
            if (yy < 32 or yy > 128 or xx < 42 or xx > 178) {
                const i = (yy * w + xx) * 4;
                pixels[i + 0] = 220;
                pixels[i + 1] = 220;
                pixels[i + 2] = 220;
            }
        }
    }
    var bmp: Bitmap = .{ .gpa = gpa, .width = w, .height = h, .stride = w * 4, .pixels = pixels };
    defer bmp.deinit();
    const rects = try detectVisualRects(gpa, .{ 100, 80 }, .{ .x = 0, .y = 0, .w = w, .h = h }, &bmp, 1);
    defer gpa.free(rects);
    try std.testing.expect(rects.len > 0);
    var found = false;
    for (rects) |r| {
        if (@abs(r.x - 40) <= 2 and @abs(r.y - 30) <= 2 and @abs(r.w - 140) <= 3 and @abs(r.h - 100) <= 3) found = true;
    }
    try std.testing.expect(found);
}

test "panel detector finds a sidebar-like panel in a synthetic screenshot" {
    const gpa = std.testing.allocator;
    const w: usize = 220;
    const h: usize = 180;
    const pixels = try gpa.alloc(u8, w * h * 4);
    for (0..w * h) |i| {
        pixels[i * 4 + 0] = 30;
        pixels[i * 4 + 1] = 30;
        pixels[i * 4 + 2] = 30;
        pixels[i * 4 + 3] = 255;
    }
    // A light panel x 70..190, y 15..165 (120×150) on dark background.
    for (15..165) |yy| {
        for (70..190) |xx| {
            const i = (yy * w + xx) * 4;
            pixels[i + 0] = 230;
            pixels[i + 1] = 230;
            pixels[i + 2] = 230;
        }
    }
    var bmp: Bitmap = .{ .gpa = gpa, .width = w, .height = h, .stride = w * 4, .pixels = pixels };
    defer bmp.deinit();
    const bounds: snap.Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
    const panels = try enclosingPanels(gpa, .{ 120, 90 }, bounds, &bmp, 1, &.{});
    defer gpa.free(panels);
    try std.testing.expect(panels.len > 0);
    var found = false;
    for (panels) |r| {
        if (@abs(r.x - 70) <= 3 and @abs(r.y - 15) <= 3 and @abs(r.w - 120) <= 4 and @abs(r.h - 150) <= 4) found = true;
    }
    try std.testing.expect(found);
}
