//! same-app-switcher, Zig version of ../../same-app-switcher.c.
//!
//! Hold Alt and tap the key above Tab to pick among the windows of the
//! focused application, shown as thumbnails; release Alt to switch to the
//! selected one. A quick tap switches to the previous window without showing
//! the picker. Shift moves backwards; arrows and Tab move too; Enter picks,
//! Escape cancels, a click picks the clicked window.
//!
//! Runs in the background for the whole session and owns the key grab
//! itself. No other program may grab the same keys.
//!
//! Thumbnails are read from the windows' own contents, which stay available
//! for covered windows only while a compositor redirects them (xfwm4 with
//! compositing on). Minimised windows show an empty box with their title.

const std = @import("std");
const c = @import("c");

// Layout, in pixels.
const thumb_w = 220; // largest thumbnail
const thumb_h = 160;
const tile_pad = 10; // inside a tile, around thumbnail and title
const title_gap = 6; // between thumbnail and title
const tile_gap = 12; // between tiles
const popup_pad = 16; // inside the popup, around the row
const max_screen_fraction = 0.9;
/// Xft draws a character only from this one font; DejaVu Sans covers the
/// symbols programs put in titles (for example U+25D1, U+2733).
const font_name = "DejaVu Sans-10";

// Colours as 0xRRGGBB.
const color_bg = 0x2b2b2b;
const color_selected = 0x555555;
const color_empty_thumb = 0x3a3a3a;
const color_text = 0xe6e6e6;

const max_windows = 256;
const ellipsis = "…";

const Tile = struct {
    win: c.Window,
    /// Owned by the allocator. The constant empty slice is safe to free too:
    /// Allocator.free returns at once for zero length (std/mem/Allocator.zig:474).
    title: []u8 = &.{},
    /// 0 when the window has no visible contents.
    thumb_w: c_int = 0,
    thumb_h: c_int = 0,
    thumb: c.Picture = 0,
    thumb_pixmap: c.Pixmap = 0,
};

const Atoms = struct {
    active: c.Atom,
    stacking: c.Atom,
    current_desktop: c.Atom,
    wm_desktop: c.Atom,
    type: c.Atom,
    type_dock: c.Atom,
    type_desktop: c.Atom,
    state: c.Atom,
    skip_taskbar: c.Atom,
    skip_pager: c.Atom,
    wm_name: c.Atom,
    utf8: c.Atom,
};

var dpy: *c.Display = undefined;
var screen: c_int = undefined;
var root: c.Window = undefined;
var visual: *c.Visual = undefined;
var depth: c_int = undefined;
var format: *c.XRenderPictFormat = undefined;
var font: *c.XftFont = undefined;
var atoms: Atoms = undefined;
const allocator = std.heap.c_allocator;
const log = std.log.scoped(.same_app_switcher);

/// Most recently focused first, kept from _NET_ACTIVE_WINDOW changes.
var mru: [max_windows]c.Window = undefined;
var mru_len: usize = 0;

var last_x_error: c_int = 0;

fn onXError(_: ?*c.Display, e: [*c]c.XErrorEvent) callconv(.c) c_int {
    // Windows can close at any moment; requests on them then fail.
    last_x_error = e.*.error_code;
    return 0;
}

/// A window property as returned by the server; free it with deinit.
const Prop = struct {
    data: [*c]u8,
    count: usize,

    /// Format-32 properties arrive as an array of C longs.
    fn longs(self: Prop, comptime T: type) []const T {
        const p: [*]const T = @ptrCast(@alignCast(self.data));
        return p[0..self.count];
    }

    fn bytes(self: Prop) []const u8 {
        return self.data[0..self.count];
    }

    fn deinit(self: Prop) void {
        _ = c.XFree(self.data);
    }
};

fn getProp(w: c.Window, prop: c.Atom, typ: c.Atom) ?Prop {
    var actual: c.Atom = undefined;
    var fmt: c_int = undefined;
    var n: c_ulong = undefined;
    var after: c_ulong = undefined;
    var data: [*c]u8 = null;
    const status = c.XGetWindowProperty(
        dpy,
        w,
        prop,
        0,
        65536,
        c.False,
        typ,
        &actual,
        &fmt,
        &n,
        &after,
        &data,
    );
    if (status != c.Success or data == null) return null;
    if (n == 0) {
        _ = c.XFree(data);
        return null;
    }
    return .{ .data = data, .count = n };
}

fn getCardinal(w: c.Window, prop: c.Atom, fallback: c_long) c_long {
    const p = getProp(w, prop, c.XA_CARDINAL) orelse return fallback;
    defer p.deinit();
    return p.longs(c_long)[0];
}

fn getActive() c.Window {
    const p = getProp(root, atoms.active, c.XA_WINDOW) orelse return c.None;
    defer p.deinit();
    return p.longs(c.Window)[0];
}

fn hasAtom(w: c.Window, prop: c.Atom, value: c.Atom) bool {
    const p = getProp(w, prop, c.XA_ATOM) orelse return false;
    defer p.deinit();
    return std.mem.findScalar(c.Atom, p.longs(c.Atom), value) != null;
}

/// The class half of WM_CLASS; free it with the allocator.
fn getClass(w: c.Window) ?[]u8 {
    var h = std.mem.zeroes(c.XClassHint);
    if (c.XGetClassHint(dpy, w, &h) == 0) return null;
    defer {
        if (h.res_name != null) _ = c.XFree(h.res_name);
        if (h.res_class != null) _ = c.XFree(h.res_class);
    }
    if (h.res_class == null) return null;
    return allocator.dupe(u8, std.mem.span(h.res_class)) catch {
        log.warn("out of memory reading a window class; window skipped", .{});
        return null;
    };
}

/// Free the result with the allocator.
fn getTitle(w: c.Window) []u8 {
    if (getProp(w, atoms.wm_name, atoms.utf8)) |p| {
        defer p.deinit();
        return dupeTitle(p.bytes());
    }
    var name: [*c]u8 = null;
    _ = c.XFetchName(dpy, w, &name);
    if (name == null) return &.{};
    defer _ = c.XFree(name);
    return dupeTitle(std.mem.span(name));
}

/// A copy of s owned by the allocator, or an empty title when memory runs out.
fn dupeTitle(s: []const u8) []u8 {
    return allocator.dupe(u8, s) catch {
        log.warn("out of memory reading a window title; shown without one", .{});
        return &.{};
    };
}

fn mruTouch(w: c.Window) void {
    if (w == c.None) return;
    var i = std.mem.findScalar(c.Window, mru[0..mru_len], w) orelse blk: {
        if (mru_len < max_windows) mru_len += 1;
        break :blk mru_len - 1;
    };
    while (i > 0) : (i -= 1) mru[i] = mru[i - 1];
    mru[0] = w;
}

fn mruIndex(w: c.Window) usize {
    return std.mem.findScalar(c.Window, mru[0..mru_len], w) orelse max_windows;
}

/// Windows of the active window's application on the current workspace, most
/// recently focused first; windows never focused since startup follow,
/// topmost first. The active window is the first tile.
fn collectWindows(buf: *[max_windows]Tile) []Tile {
    const active = getActive();
    if (active == c.None) return buf[0..0];
    const class = getClass(active) orelse return buf[0..0];
    defer allocator.free(class);
    const desk = getCardinal(root, atoms.current_desktop, 0);

    const stack = getProp(root, atoms.stacking, c.XA_WINDOW) orelse return buf[0..0];
    defer stack.deinit();

    const Found = struct { win: c.Window, order: usize };
    var found: [max_windows]Found = undefined;
    var count: usize = 0;
    const windows = stack.longs(c.Window);
    var i = windows.len;
    while (i > 0 and count < max_windows) {
        i -= 1;
        const w = windows[i];
        const wd = getCardinal(w, atoms.wm_desktop, desk);
        if (wd != desk and wd != 0xFFFFFFFF) continue;
        if (hasAtom(w, atoms.type, atoms.type_dock) or
            hasAtom(w, atoms.type, atoms.type_desktop) or
            hasAtom(w, atoms.state, atoms.skip_taskbar) or
            hasAtom(w, atoms.state, atoms.skip_pager)) continue;
        const wc = getClass(w) orelse continue;
        defer allocator.free(wc);
        if (!std.mem.eql(u8, wc, class)) continue;
        // Unfocused windows keep their stacking order after the focused.
        found[count] = .{
            .win = w,
            .order = if (w == active) 0 else 1 + mruIndex(w) * max_windows + count,
        };
        count += 1;
    }

    std.mem.sort(Found, found[0..count], {}, struct {
        fn lessThan(_: void, a: Found, b: Found) bool {
            return a.order < b.order;
        }
    }.lessThan);
    for (found[0..count], buf[0..count]) |f, *t| t.* = .{ .win = f.win };
    return buf[0..count];
}

fn renderColor(rgb: u32) c.XRenderColor {
    return .{
        .red = @intCast(((rgb >> 16) & 0xff) * 0x101),
        .green = @intCast(((rgb >> 8) & 0xff) * 0x101),
        .blue = @intCast((rgb & 0xff) * 0x101),
        .alpha = 0xffff,
    };
}

fn fill(dst: c.Picture, rgb: u32, x: c_int, y: c_int, w: c_int, h: c_int) void {
    const col = renderColor(rgb);
    c.XRenderFillRectangle(dpy, c.PictOpSrc, dst, &col, x, y, @intCast(w), @intCast(h));
}

fn toFixed(v: f64) c.XFixed {
    return @intFromFloat(v * 65536.0);
}

fn setScale(p: c.Picture, s: f64) void {
    var t: c.XTransform = .{ .matrix = .{
        .{ toFixed(1 / s), 0, 0 },
        .{ 0, toFixed(1 / s), 0 },
        .{ 0, 0, toFixed(1) },
    } };
    c.XRenderSetPictureTransform(dpy, p, &t);
    c.XRenderSetPictureFilter(dpy, p, c.FilterBilinear, null, 0);
}

/// Scale the window's contents into a thumbnail no larger than max_w x max_h.
/// Bilinear filtering only samples neighbouring pixels, so a large reduction
/// in one step drops most of the picture; halving repeatedly keeps text and
/// lines visible.
fn makeThumb(t: *Tile, max_w: c_int, max_h: c_int) void {
    var wa: c.XWindowAttributes = undefined;
    if (c.XGetWindowAttributes(dpy, t.win, &wa) == 0 or
        wa.map_state != c.IsViewable or wa.width < 1 or wa.height < 1) return;
    const wf = c.XRenderFindVisualFormat(dpy, wa.visual) orelse return;
    var pa = std.mem.zeroes(c.XRenderPictureAttributes);
    pa.subwindow_mode = c.IncludeInferiors;
    var src = c.XRenderCreatePicture(dpy, t.win, wf, c.CPSubwindowMode, &pa);

    var w = wa.width;
    var h = wa.height;
    var s = @min(
        @as(f64, @floatFromInt(max_w)) / @as(f64, @floatFromInt(w)),
        @as(f64, @floatFromInt(max_h)) / @as(f64, @floatFromInt(h)),
        1.0,
    );
    var step_pm: c.Pixmap = 0;
    while (s < 0.5 and w > 1 and h > 1) {
        const nw = @divTrunc(w + 1, 2);
        const nh = @divTrunc(h + 1, 2);
        const pm = c.XCreatePixmap(dpy, root, @intCast(nw), @intCast(nh), @intCast(depth));
        const dst = c.XRenderCreatePicture(dpy, pm, format, 0, null);
        setScale(src, 0.5);
        c.XRenderComposite(dpy, c.PictOpSrc, src, c.None, dst, 0, 0, 0, 0, 0, 0, @intCast(nw), @intCast(nh));
        c.XRenderFreePicture(dpy, src);
        if (step_pm != 0) _ = c.XFreePixmap(dpy, step_pm);
        src = dst;
        step_pm = pm;
        w = nw;
        h = nh;
        s *= 2;
    }
    t.thumb_w = @max(1, @as(c_int, @intFromFloat(@as(f64, @floatFromInt(w)) * s + 0.5)));
    t.thumb_h = @max(1, @as(c_int, @intFromFloat(@as(f64, @floatFromInt(h)) * s + 0.5)));
    t.thumb_pixmap = c.XCreatePixmap(dpy, root, @intCast(t.thumb_w), @intCast(t.thumb_h), @intCast(depth));
    t.thumb = c.XRenderCreatePicture(dpy, t.thumb_pixmap, format, 0, null);
    setScale(src, s);
    c.XRenderComposite(
        dpy,
        c.PictOpSrc,
        src,
        c.None,
        t.thumb,
        0,
        0,
        0,
        0,
        0,
        0,
        @intCast(t.thumb_w),
        @intCast(t.thumb_h),
    );
    c.XRenderFreePicture(dpy, src);
    if (step_pm != 0) _ = c.XFreePixmap(dpy, step_pm);
}

fn freeTiles(tiles: []Tile) void {
    for (tiles) |t| {
        allocator.free(t.title);
        if (t.thumb != 0) c.XRenderFreePicture(dpy, t.thumb);
        if (t.thumb_pixmap != 0) _ = c.XFreePixmap(dpy, t.thumb_pixmap);
    }
}

fn textWidth(s: []const u8) c_int {
    var g: c.XGlyphInfo = undefined;
    c.XftTextExtentsUtf8(dpy, font, s.ptr, @intCast(s.len), &g);
    return g.xOff;
}

/// The longest prefix of s that fits in max_w, and whether "…" must follow.
fn fitText(s: []const u8, max_w: c_int) struct { text: []const u8, ellipsis: bool } {
    if (textWidth(s) <= max_w) return .{ .text = s, .ellipsis = false };
    const room = max_w - textWidth(ellipsis);
    var len = s.len;
    while (len > 0) {
        len -= 1;
        while (len > 0 and s[len] & 0xc0 == 0x80) len -= 1; // UTF-8 boundary
        if (textWidth(s[0..len]) <= room) break;
    }
    return .{ .text = s[0..len], .ellipsis = true };
}

const Popup = struct {
    win: c.Window,
    back: c.Pixmap,
    back_pic: c.Picture,
    xft: *c.XftDraw,
    text: c.XftColor,
    w: c_int,
    h: c_int,
    tile_w: c_int,
    tile_h: c_int,
    box_w: c_int,
    box_h: c_int,

    /// Width of a popup holding n tiles whose thumbnail boxes are box_w wide.
    fn width(n: c_int, box_w: c_int) c_int {
        return 2 * popup_pad + n * (box_w + 2 * tile_pad) + (n - 1) * tile_gap;
    }

    /// Fills in the tiles' titles and thumbnails, then shows the popup.
    fn open(tiles: []Tile) error{OutOfMemory}!Popup {
        const m = monitorOf(tiles[0].win);
        const n: c_int = @intCast(tiles.len);
        const max_w = @as(f64, @floatFromInt(m.w)) * max_screen_fraction;
        var box_w: c_int = thumb_w;
        var box_h: c_int = thumb_h;
        while (box_w > 40 and @as(f64, @floatFromInt(width(n, box_w))) > max_w) {
            box_w = @divTrunc(box_w * 9, 10);
            box_h = @divTrunc(box_h * 9, 10);
        }
        const tile_w = box_w + 2 * tile_pad;
        const tile_h = box_h + title_gap + font.ascent + font.descent + 2 * tile_pad;
        const w = width(n, box_w);
        const h = 2 * popup_pad + tile_h;

        for (tiles) |*t| {
            t.title = getTitle(t.win);
            makeThumb(t, box_w, box_h);
        }

        var a = std.mem.zeroes(c.XSetWindowAttributes);
        a.override_redirect = c.True;
        a.background_pixel = color_bg;
        a.event_mask = c.ExposureMask | c.ButtonPressMask;
        const win = c.XCreateWindow(
            dpy,
            root,
            m.x + @divTrunc(m.w - w, 2),
            m.y + @divTrunc(m.h - h, 2),
            @intCast(w),
            @intCast(h),
            0,
            depth,
            c.InputOutput,
            visual,
            c.CWOverrideRedirect | c.CWBackPixel | c.CWEventMask,
            &a,
        );
        errdefer _ = c.XDestroyWindow(dpy, win);
        var ch: c.XClassHint = .{
            .res_name = @constCast("same-app-switcher"),
            .res_class = @constCast("Same-app-switcher"),
        };
        _ = c.XSetClassHint(dpy, win, &ch);
        _ = c.XStoreName(dpy, win, "same-app-switcher");
        const back = c.XCreatePixmap(dpy, root, @intCast(w), @intCast(h), @intCast(depth));
        errdefer _ = c.XFreePixmap(dpy, back);
        const back_pic = c.XRenderCreatePicture(dpy, back, format, 0, null);
        errdefer c.XRenderFreePicture(dpy, back_pic);
        // Null only when Xft cannot allocate the drawing state.
        const xft = c.XftDrawCreate(dpy, back, visual, c.XDefaultColormap(dpy, screen)) orelse
            return error.OutOfMemory;
        var text: c.XftColor = undefined;
        const tc = renderColor(color_text);
        _ = c.XftColorAllocValue(dpy, visual, c.XDefaultColormap(dpy, screen), &tc, &text);
        _ = c.XMapRaised(dpy, win);
        return .{
            .win = win,
            .back = back,
            .back_pic = back_pic,
            .xft = xft,
            .text = text,
            .w = w,
            .h = h,
            .tile_w = tile_w,
            .tile_h = tile_h,
            .box_w = box_w,
            .box_h = box_h,
        };
    }

    fn close(p: *Popup) void {
        c.XftColorFree(dpy, visual, c.XDefaultColormap(dpy, screen), &p.text);
        c.XftDrawDestroy(p.xft);
        c.XRenderFreePicture(dpy, p.back_pic);
        _ = c.XFreePixmap(dpy, p.back);
        _ = c.XDestroyWindow(dpy, p.win);
    }

    fn draw(p: *Popup, tiles: []const Tile, selected: usize) void {
        fill(p.back_pic, color_bg, 0, 0, p.w, p.h);
        for (tiles, 0..) |t, i| {
            const x = popup_pad + @as(c_int, @intCast(i)) * (p.tile_w + tile_gap);
            const y = popup_pad;
            if (i == selected) fill(p.back_pic, color_selected, x, y, p.tile_w, p.tile_h);
            const bx = x + tile_pad;
            const by = y + tile_pad;
            if (t.thumb != 0) {
                c.XRenderComposite(
                    dpy,
                    c.PictOpSrc,
                    t.thumb,
                    c.None,
                    p.back_pic,
                    0,
                    0,
                    0,
                    0,
                    bx + @divTrunc(p.box_w - t.thumb_w, 2),
                    by + @divTrunc(p.box_h - t.thumb_h, 2),
                    @intCast(t.thumb_w),
                    @intCast(t.thumb_h),
                );
            } else {
                fill(p.back_pic, color_empty_thumb, bx, by + @divTrunc(p.box_h, 4), p.box_w, @divTrunc(p.box_h, 2));
            }
            const fit = fitText(t.title, p.box_w);
            var tw = textWidth(fit.text);
            if (fit.ellipsis) tw += textWidth(ellipsis);
            const tx = bx + @divTrunc(p.box_w - tw, 2);
            const ty = by + p.box_h + title_gap + font.ascent;
            c.XftDrawStringUtf8(p.xft, &p.text, font, tx, ty, fit.text.ptr, @intCast(fit.text.len));
            if (fit.ellipsis)
                c.XftDrawStringUtf8(p.xft, &p.text, font, tx + textWidth(fit.text), ty, ellipsis, ellipsis.len);
        }
        _ = c.XCopyArea(dpy, p.back, p.win, c.XDefaultGC(dpy, screen), 0, 0, @intCast(p.w), @intCast(p.h), 0, 0);
    }

    /// Index of the tile under popup coordinate x, if any.
    fn tileAt(p: *const Popup, x: c_int, n: usize) ?usize {
        if (x < popup_pad) return null;
        const i: usize = @intCast(@divTrunc(x - popup_pad, p.tile_w + tile_gap));
        return if (i < n) i else null;
    }
};

const Rect = struct { x: c_int, y: c_int, w: c_int, h: c_int };

/// The monitor holding the centre of window w, or the whole screen.
fn monitorOf(w: c.Window) Rect {
    var r: Rect = .{
        .x = 0,
        .y = 0,
        .w = c.XDisplayWidth(dpy, screen),
        .h = c.XDisplayHeight(dpy, screen),
    };
    var wa: c.XWindowAttributes = undefined;
    var cx: c_int = undefined;
    var cy: c_int = undefined;
    var child: c.Window = undefined;
    if (c.XGetWindowAttributes(dpy, w, &wa) == 0 or
        c.XTranslateCoordinates(dpy, w, root, @divTrunc(wa.width, 2), @divTrunc(wa.height, 2), &cx, &cy, &child) == 0)
        return r;
    var n: c_int = 0;
    const monitors = c.XRRGetMonitors(dpy, root, c.True, &n);
    if (monitors == null) return r;
    defer c.XRRFreeMonitors(monitors);
    for (monitors[0..@intCast(n)]) |m| {
        if (cx >= m.x and cx < m.x + m.width and cy >= m.y and cy < m.y + m.height)
            r = .{ .x = m.x, .y = m.y, .w = m.width, .h = m.height };
    }
    return r;
}

fn activate(w: c.Window, when: c.Time) void {
    var e = std.mem.zeroes(c.XEvent);
    e.xclient.type = c.ClientMessage;
    e.xclient.window = w;
    e.xclient.message_type = atoms.active;
    e.xclient.format = 32;
    e.xclient.data.l[0] = 2; // request from a pager: always honoured
    e.xclient.data.l[1] = @intCast(when);
    _ = c.XSendEvent(dpy, root, c.False, c.SubstructureRedirectMask | c.SubstructureNotifyMask, &e);
}

fn isAlt(k: *c.XKeyEvent) bool {
    const s = c.XLookupKeysym(k, 0);
    return s == c.XK_Alt_L or s == c.XK_Alt_R or s == c.XK_Meta_L or s == c.XK_Meta_R;
}

var trigger_keys: [2]c.KeyCode = undefined;
var n_trigger_keys: usize = 0;

fn isTrigger(keycode: c_uint) bool {
    for (trigger_keys[0..n_trigger_keys]) |k| {
        if (k == keycode) return true;
    }
    return false;
}

/// The selection after one step forwards or backwards, wrapping around.
fn step(selected: usize, n: usize, back: bool) usize {
    return (selected + if (back) n - 1 else 1) % n;
}

/// Runs from the trigger key press until a window is picked or the choice is
/// cancelled. The press activated our passive grab, so every key event up to
/// the release of the trigger key is ours; taking the whole keyboard now,
/// before that release, means the Alt release cannot be missed.
fn runSwitcher(trigger: *c.XKeyEvent) void {
    var buf: [max_windows]Tile = undefined;
    const tiles = collectWindows(&buf);
    const n = tiles.len;
    if (n < 2) return;
    defer freeTiles(tiles);

    _ = c.XGrabKeyboard(dpy, root, c.False, c.GrabModeAsync, c.GrabModeAsync, trigger.time);
    var selected: usize = if (trigger.state & c.ShiftMask != 0) n - 1 else 1;
    var done = false;
    var picked = false;
    var when = trigger.time;

    // A quick tap: the Alt release is already queued; skip the picker.
    _ = c.XSync(dpy, c.False);
    while (!done and c.XPending(dpy) > 0) {
        var e: c.XEvent = undefined;
        _ = c.XNextEvent(dpy, &e);
        if (e.type == c.KeyRelease and isAlt(&e.xkey)) {
            done = true;
            picked = true;
            when = e.xkey.time;
        } else if (e.type == c.KeyPress and isTrigger(e.xkey.keycode)) {
            selected = step(selected, n, e.xkey.state & c.ShiftMask != 0);
        }
    }

    if (!done) picker: {
        var popup = Popup.open(tiles) catch |err| {
            log.warn("cannot show the picker ({s}); switching without it", .{@errorName(err)});
            picked = true;
            break :picker;
        };
        defer popup.close();
        const p = &popup;
        while (!done) {
            var e: c.XEvent = undefined;
            _ = c.XNextEvent(dpy, &e);
            switch (e.type) {
                c.Expose => if (e.xexpose.count == 0) p.draw(tiles, selected),
                c.KeyPress => {
                    const s = c.XLookupKeysym(&e.xkey, 0);
                    const back = e.xkey.state & c.ShiftMask != 0;
                    if (isTrigger(e.xkey.keycode)) {
                        selected = step(selected, n, back);
                    } else if (s == c.XK_Right or s == c.XK_Down or (s == c.XK_Tab and !back)) {
                        selected = step(selected, n, false);
                    } else if (s == c.XK_Left or s == c.XK_Up or s == c.XK_ISO_Left_Tab or s == c.XK_Tab) {
                        selected = step(selected, n, true);
                    } else if (s == c.XK_Return or s == c.XK_KP_Enter) {
                        done = true;
                        picked = true;
                    } else if (s == c.XK_Escape) {
                        done = true;
                    }
                    when = e.xkey.time;
                    if (!done) p.draw(tiles, selected);
                },
                c.KeyRelease => if (isAlt(&e.xkey)) {
                    done = true;
                    picked = true;
                    when = e.xkey.time;
                },
                c.ButtonPress => if (e.xbutton.window == p.win) {
                    if (p.tileAt(e.xbutton.x, n)) |i| {
                        selected = i;
                        done = true;
                        picked = true;
                        when = e.xbutton.time;
                    }
                },
                c.PropertyNotify => if (e.xproperty.atom == atoms.active) mruTouch(getActive()),
                else => {},
            }
        }
    }
    _ = c.XUngrabKeyboard(dpy, when);
    if (picked) activate(tiles[selected].win, when);
    _ = c.XFlush(dpy);
}

fn atom(name: [*:0]const u8) c.Atom {
    return c.XInternAtom(dpy, name, c.False);
}

pub fn main() u8 {
    dpy = c.XOpenDisplay(null) orelse {
        log.err("cannot open display", .{});
        return 1;
    };
    screen = c.XDefaultScreen(dpy);
    root = c.XRootWindow(dpy, screen);
    visual = c.XDefaultVisual(dpy, screen);
    depth = c.XDefaultDepth(dpy, screen);
    format = c.XRenderFindVisualFormat(dpy, visual) orelse {
        log.err("no XRender format", .{});
        return 1;
    };
    font = c.XftFontOpenName(dpy, screen, font_name) orelse {
        log.err("cannot open font", .{});
        return 1;
    };
    atoms = .{
        .active = atom("_NET_ACTIVE_WINDOW"),
        .stacking = atom("_NET_CLIENT_LIST_STACKING"),
        .current_desktop = atom("_NET_CURRENT_DESKTOP"),
        .wm_desktop = atom("_NET_WM_DESKTOP"),
        .type = atom("_NET_WM_WINDOW_TYPE"),
        .type_dock = atom("_NET_WM_WINDOW_TYPE_DOCK"),
        .type_desktop = atom("_NET_WM_WINDOW_TYPE_DESKTOP"),
        .state = atom("_NET_WM_STATE"),
        .skip_taskbar = atom("_NET_WM_STATE_SKIP_TASKBAR"),
        .skip_pager = atom("_NET_WM_STATE_SKIP_PAGER"),
        .wm_name = atom("_NET_WM_NAME"),
        .utf8 = atom("UTF8_STRING"),
    };

    // The key above Tab types grave on a US layout and bar on a Latin
    // American one; both name the same key, but look up each.
    for ([_]c.KeySym{ c.XK_grave, c.XK_bar }) |sym| {
        const kc = c.XKeysymToKeycode(dpy, sym);
        if (kc != 0 and !isTrigger(kc)) {
            trigger_keys[n_trigger_keys] = kc;
            n_trigger_keys += 1;
        }
    }

    _ = c.XSetErrorHandler(onXError);
    // Grab with and without Shift, Caps Lock and Num Lock (Mod2).
    last_x_error = 0;
    for (trigger_keys[0..n_trigger_keys]) |kc| {
        for ([_]c_uint{ 0, c.LockMask, c.Mod2Mask, c.LockMask | c.Mod2Mask }) |extra| {
            for ([_]c_uint{ c.Mod1Mask, c.Mod1Mask | c.ShiftMask }) |mods| {
                _ = c.XGrabKey(dpy, kc, mods | extra, root, c.True, c.GrabModeAsync, c.GrabModeAsync);
            }
        }
    }
    _ = c.XSync(dpy, c.False);
    if (last_x_error == c.BadAccess) {
        log.err("Alt plus the key above Tab is already grabbed by another program", .{});
        return 1;
    }

    _ = c.XSelectInput(dpy, root, c.PropertyChangeMask);
    mruTouch(getActive());

    while (true) {
        var e: c.XEvent = undefined;
        _ = c.XNextEvent(dpy, &e);
        switch (e.type) {
            c.KeyPress => if (isTrigger(e.xkey.keycode)) runSwitcher(&e.xkey),
            c.PropertyNotify => if (e.xproperty.atom == atoms.active) mruTouch(getActive()),
            c.MappingNotify => _ = c.XRefreshKeyboardMapping(&e.xmapping),
            else => {},
        }
    }
}
