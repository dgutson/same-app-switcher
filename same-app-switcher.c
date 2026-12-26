/*
 * same-app-switcher: hold Alt and tap the key above Tab to pick among the
 * windows of the focused application, shown as thumbnails; release Alt to
 * switch to the selected one. A quick tap switches to the previous window
 * without showing the picker. Shift moves backwards; arrows and Tab move too;
 * Enter picks, Escape cancels, a click picks the clicked window.
 *
 * Runs in the background for the whole session and owns the key grab itself,
 * so nothing is started per key press. No other program may grab the same
 * keys (an XFCE shortcut on <Alt>grave or <Alt>bar makes the grab fail).
 *
 * Thumbnails are read from the windows' own contents, which stay available
 * for covered windows only while a compositor redirects them (xfwm4 with
 * compositing on). Minimised windows show an empty box with their title.
 */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xft/Xft.h>
#include <X11/extensions/Xrandr.h>
#include <X11/extensions/Xrender.h>
#include <X11/keysym.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Layout, in pixels. */
#define THUMB_W 220     /* largest thumbnail */
#define THUMB_H 160
#define TILE_PAD 10     /* inside a tile, around thumbnail and title */
#define TITLE_GAP 6     /* between thumbnail and title */
#define TILE_GAP 12     /* between tiles */
#define POPUP_PAD 16    /* inside the popup, around the row */
#define MAX_SCREEN_FRACTION 0.9
/* Xft draws a character only from this one font; DejaVu Sans covers the
   symbols programs put in titles (for example U+25D1, U+2733). */
#define FONT "DejaVu Sans-10"

/* Colours as 0xRRGGBB. */
#define COLOR_BG 0x2b2b2b
#define COLOR_SELECTED 0x555555
#define COLOR_EMPTY_THUMB 0x3a3a3a
#define COLOR_TEXT 0xe6e6e6

#define MAX_WINDOWS 256

typedef struct {
    Window win;
    char *title;
    int thumb_w, thumb_h;   /* 0 when the window has no visible contents */
    Picture thumb;
    Pixmap thumb_pixmap;
} Tile;

static Display *dpy;
static int screen;
static Window root;
static Visual *visual;
static int depth;
static XRenderPictFormat *format;
static XftFont *font;

static Atom A_ACTIVE, A_STACKING, A_CURRENT_DESKTOP, A_WM_DESKTOP, A_TYPE,
    A_TYPE_DOCK, A_TYPE_DESKTOP, A_STATE, A_SKIP_TASKBAR, A_SKIP_PAGER,
    A_WM_NAME, A_UTF8;

/* Most recently focused first, kept from _NET_ACTIVE_WINDOW changes. */
static Window mru[MAX_WINDOWS];
static int mru_len;

static int last_x_error;

static int on_x_error(Display *d, XErrorEvent *e)
{
    (void)d;
    /* Windows can close at any moment; requests on them then fail. */
    last_x_error = e->error_code;
    return 0;
}

/* Returns the property as an array of longs (format 32) or bytes; free it. */
static unsigned char *get_prop(Window w, Atom prop, Atom type,
                               unsigned long *count)
{
    Atom actual;
    int fmt;
    unsigned long n, after;
    unsigned char *data = NULL;
    if (XGetWindowProperty(dpy, w, prop, 0, 65536, False, type, &actual, &fmt,
                           &n, &after, &data) != Success || !data) {
        *count = 0;
        return NULL;
    }
    *count = n;
    return data;
}

static long get_cardinal(Window w, Atom prop, long fallback)
{
    unsigned long n;
    unsigned char *d = get_prop(w, prop, XA_CARDINAL, &n);
    long v = n ? ((long *)d)[0] : fallback;
    if (d)
        XFree(d);
    return v;
}

static Window get_active(void)
{
    unsigned long n;
    unsigned char *d = get_prop(root, A_ACTIVE, XA_WINDOW, &n);
    Window w = n ? ((Window *)d)[0] : None;
    if (d)
        XFree(d);
    return w;
}

static int has_atom(Window w, Atom prop, Atom value)
{
    unsigned long n;
    unsigned char *d = get_prop(w, prop, XA_ATOM, &n);
    int found = 0;
    for (unsigned long i = 0; i < n; i++)
        if (((Atom *)d)[i] == value)
            found = 1;
    if (d)
        XFree(d);
    return found;
}

/* The class half of WM_CLASS; free it. */
static char *get_class(Window w)
{
    XClassHint h = {0};
    if (!XGetClassHint(dpy, w, &h))
        return NULL;
    if (h.res_name)
        XFree(h.res_name);
    char *c = h.res_class ? strdup(h.res_class) : NULL;
    if (h.res_class)
        XFree(h.res_class);
    return c;
}

static char *get_title(Window w)
{
    unsigned long n;
    unsigned char *d = get_prop(w, A_WM_NAME, A_UTF8, &n);
    char *t;
    if (n) {
        t = strndup((char *)d, n);
    } else {
        char *name = NULL;
        XFetchName(dpy, w, &name);
        t = strdup(name ? name : "");
        if (name)
            XFree(name);
    }
    if (d)
        XFree(d);
    return t;
}

static void mru_touch(Window w)
{
    if (w == None)
        return;
    int i;
    for (i = 0; i < mru_len && mru[i] != w; i++)
        ;
    if (i == mru_len) {
        if (mru_len < MAX_WINDOWS)
            mru_len++;
        i = mru_len - 1;
    }
    memmove(mru + 1, mru, i * sizeof *mru);
    mru[0] = w;
}

static int mru_index(Window w)
{
    for (int i = 0; i < mru_len; i++)
        if (mru[i] == w)
            return i;
    return MAX_WINDOWS;
}

/*
 * Windows of the active window's application on the current workspace, most
 * recently focused first; windows never focused since startup follow, topmost
 * first. Returns the count; the active window is tiles[0].
 */
static int collect_windows(Tile *tiles)
{
    Window active = get_active();
    char *cls = active ? get_class(active) : NULL;
    if (!cls)
        return 0;
    long desk = get_cardinal(root, A_CURRENT_DESKTOP, 0);

    unsigned long n;
    unsigned char *d = get_prop(root, A_STACKING, XA_WINDOW, &n);
    Window *stack = (Window *)d;
    Window found[MAX_WINDOWS];
    int order[MAX_WINDOWS];
    int count = 0;
    for (long i = (long)n - 1; i >= 0 && count < MAX_WINDOWS; i--) {
        Window w = stack[i];
        long wd = get_cardinal(w, A_WM_DESKTOP, desk);
        if (wd != desk && wd != 0xFFFFFFFFL)
            continue;
        if (has_atom(w, A_TYPE, A_TYPE_DOCK) ||
            has_atom(w, A_TYPE, A_TYPE_DESKTOP) ||
            has_atom(w, A_STATE, A_SKIP_TASKBAR) ||
            has_atom(w, A_STATE, A_SKIP_PAGER))
            continue;
        char *c = get_class(w);
        int same = c && strcmp(c, cls) == 0;
        free(c);
        if (!same)
            continue;
        /* Unfocused windows keep their stacking order after the focused. */
        order[count] = w == active ? -1 : mru_index(w) * MAX_WINDOWS + count;
        found[count++] = w;
    }
    if (d)
        XFree(d);
    free(cls);

    for (int i = 1; i < count; i++)      /* insertion sort by order */
        for (int j = i; j > 0 && order[j] < order[j - 1]; j--) {
            int o = order[j]; order[j] = order[j - 1]; order[j - 1] = o;
            Window w = found[j]; found[j] = found[j - 1]; found[j - 1] = w;
        }
    for (int i = 0; i < count; i++) {
        memset(&tiles[i], 0, sizeof tiles[i]);
        tiles[i].win = found[i];
    }
    return count;
}

static void fill(Picture dst, unsigned rgb, int x, int y, int w, int h)
{
    XRenderColor c = {
        .red = ((rgb >> 16) & 0xff) * 0x101,
        .green = ((rgb >> 8) & 0xff) * 0x101,
        .blue = (rgb & 0xff) * 0x101,
        .alpha = 0xffff,
    };
    XRenderFillRectangle(dpy, PictOpSrc, dst, &c, x, y, w, h);
}

static void set_scale(Picture p, double s)
{
    XTransform t = {{
        {XDoubleToFixed(1 / s), 0, 0},
        {0, XDoubleToFixed(1 / s), 0},
        {0, 0, XDoubleToFixed(1)},
    }};
    XRenderSetPictureTransform(dpy, p, &t);
    XRenderSetPictureFilter(dpy, p, FilterBilinear, NULL, 0);
}

/*
 * Scale the window's contents into a thumbnail no larger than max_w x max_h.
 * Bilinear filtering only samples neighbouring pixels, so a large reduction
 * in one step drops most of the picture; halving repeatedly keeps text and
 * lines visible.
 */
static void make_thumb(Tile *t, int max_w, int max_h)
{
    XWindowAttributes wa;
    if (!XGetWindowAttributes(dpy, t->win, &wa) ||
        wa.map_state != IsViewable || wa.width < 1 || wa.height < 1)
        return;
    XRenderPictFormat *wf = XRenderFindVisualFormat(dpy, wa.visual);
    if (!wf)
        return;
    XRenderPictureAttributes pa = {.subwindow_mode = IncludeInferiors};
    Picture src = XRenderCreatePicture(dpy, t->win, wf, CPSubwindowMode, &pa);

    double s = (double)max_w / wa.width;
    if ((double)max_h / wa.height < s)
        s = (double)max_h / wa.height;
    if (s > 1)
        s = 1;
    int w = wa.width, h = wa.height;
    Pixmap step_pm = None;
    while (s < 0.5 && w > 1 && h > 1) {
        int nw = (w + 1) / 2, nh = (h + 1) / 2;
        Pixmap pm = XCreatePixmap(dpy, root, nw, nh, depth);
        Picture dst = XRenderCreatePicture(dpy, pm, format, 0, NULL);
        set_scale(src, 0.5);
        XRenderComposite(dpy, PictOpSrc, src, None, dst, 0, 0, 0, 0, 0, 0,
                         nw, nh);
        XRenderFreePicture(dpy, src);
        if (step_pm)
            XFreePixmap(dpy, step_pm);
        src = dst;
        step_pm = pm;
        w = nw;
        h = nh;
        s *= 2;
    }
    t->thumb_w = (int)(w * s + 0.5);
    t->thumb_h = (int)(h * s + 0.5);
    if (t->thumb_w < 1) t->thumb_w = 1;
    if (t->thumb_h < 1) t->thumb_h = 1;
    t->thumb_pixmap = XCreatePixmap(dpy, root, t->thumb_w, t->thumb_h, depth);
    t->thumb = XRenderCreatePicture(dpy, t->thumb_pixmap, format, 0, NULL);
    set_scale(src, s);
    XRenderComposite(dpy, PictOpSrc, src, None, t->thumb, 0, 0, 0, 0, 0, 0,
                     t->thumb_w, t->thumb_h);
    XRenderFreePicture(dpy, src);
    if (step_pm)
        XFreePixmap(dpy, step_pm);
}

static void free_tiles(Tile *tiles, int n)
{
    for (int i = 0; i < n; i++) {
        free(tiles[i].title);
        if (tiles[i].thumb)
            XRenderFreePicture(dpy, tiles[i].thumb);
        if (tiles[i].thumb_pixmap)
            XFreePixmap(dpy, tiles[i].thumb_pixmap);
    }
}

/* Length in bytes of the longest prefix of s that fits in max_w with "…". */
static int fit_text(const char *s, int max_w, int *ellipsis)
{
    XGlyphInfo g;
    int len = strlen(s);
    XftTextExtentsUtf8(dpy, font, (const FcChar8 *)s, len, &g);
    *ellipsis = 0;
    if (g.xOff <= max_w)
        return len;
    *ellipsis = 1;
    XftTextExtentsUtf8(dpy, font, (const FcChar8 *)"…", 3, &g);
    int room = max_w - g.xOff;
    while (len > 0) {
        do
            len--;
        while (len > 0 && ((unsigned char)s[len] & 0xc0) == 0x80);
        XftTextExtentsUtf8(dpy, font, (const FcChar8 *)s, len, &g);
        if (g.xOff <= room)
            break;
    }
    return len;
}

typedef struct {
    Window win;
    Pixmap back;
    Picture back_pic;
    XftDraw *xft;
    XftColor text;
    int w, h, tile_w, tile_h, box_w, box_h;
} Popup;

static void draw(Popup *p, Tile *tiles, int n, int selected)
{
    fill(p->back_pic, COLOR_BG, 0, 0, p->w, p->h);
    for (int i = 0; i < n; i++) {
        int x = POPUP_PAD + i * (p->tile_w + TILE_GAP), y = POPUP_PAD;
        if (i == selected)
            fill(p->back_pic, COLOR_SELECTED, x, y, p->tile_w, p->tile_h);
        int bx = x + TILE_PAD, by = y + TILE_PAD;
        Tile *t = &tiles[i];
        if (t->thumb) {
            XRenderComposite(dpy, PictOpSrc, t->thumb, None, p->back_pic, 0, 0,
                             0, 0, bx + (p->box_w - t->thumb_w) / 2,
                             by + (p->box_h - t->thumb_h) / 2, t->thumb_w,
                             t->thumb_h);
        } else {
            fill(p->back_pic, COLOR_EMPTY_THUMB, bx, by + p->box_h / 4,
                 p->box_w, p->box_h / 2);
        }
        int ell;
        int len = fit_text(t->title, p->box_w, &ell);
        XGlyphInfo g;
        XftTextExtentsUtf8(dpy, font, (const FcChar8 *)t->title, len, &g);
        int tw = g.xOff;
        if (ell) {
            XftTextExtentsUtf8(dpy, font, (const FcChar8 *)"…", 3, &g);
            tw += g.xOff;
        }
        int tx = bx + (p->box_w - tw) / 2;
        int ty = by + p->box_h + TITLE_GAP + font->ascent;
        XftDrawStringUtf8(p->xft, &p->text, font, tx, ty,
                          (const FcChar8 *)t->title, len);
        if (ell) {
            XftTextExtentsUtf8(dpy, font, (const FcChar8 *)t->title, len, &g);
            XftDrawStringUtf8(p->xft, &p->text, font, tx + g.xOff, ty,
                              (const FcChar8 *)"…", 3);
        }
    }
    GC gc = DefaultGC(dpy, screen);
    XCopyArea(dpy, p->back, p->win, gc, 0, 0, p->w, p->h, 0, 0);
}

/* The monitor holding the centre of window w, or the whole screen. */
static void monitor_of(Window w, int *mx, int *my, int *mw, int *mh)
{
    *mx = 0;
    *my = 0;
    *mw = DisplayWidth(dpy, screen);
    *mh = DisplayHeight(dpy, screen);
    XWindowAttributes wa;
    Window child;
    int cx, cy;
    if (!XGetWindowAttributes(dpy, w, &wa) ||
        !XTranslateCoordinates(dpy, w, root, wa.width / 2, wa.height / 2, &cx,
                               &cy, &child))
        return;
    int n;
    XRRMonitorInfo *m = XRRGetMonitors(dpy, root, True, &n);
    for (int i = 0; m && i < n; i++)
        if (cx >= m[i].x && cx < m[i].x + m[i].width && cy >= m[i].y &&
            cy < m[i].y + m[i].height) {
            *mx = m[i].x;
            *my = m[i].y;
            *mw = m[i].width;
            *mh = m[i].height;
        }
    if (m)
        XRRFreeMonitors(m);
}

static void popup_open(Popup *p, Tile *tiles, int n)
{
    int mx, my, mw, mh;
    monitor_of(tiles[0].win, &mx, &my, &mw, &mh);

    p->box_w = THUMB_W;
    p->box_h = THUMB_H;
    int text_h = font->ascent + font->descent;
    for (;;) {
        p->tile_w = p->box_w + 2 * TILE_PAD;
        p->tile_h = p->box_h + TITLE_GAP + text_h + 2 * TILE_PAD;
        p->w = 2 * POPUP_PAD + n * p->tile_w + (n - 1) * TILE_GAP;
        p->h = 2 * POPUP_PAD + p->tile_h;
        if (p->w <= mw * MAX_SCREEN_FRACTION || p->box_w <= 40)
            break;
        p->box_w = p->box_w * 9 / 10;
        p->box_h = p->box_h * 9 / 10;
    }
    for (int i = 0; i < n; i++) {
        tiles[i].title = get_title(tiles[i].win);
        make_thumb(&tiles[i], p->box_w, p->box_h);
    }

    XSetWindowAttributes a = {
        .override_redirect = True,
        .background_pixel = COLOR_BG,
        .event_mask = ExposureMask | ButtonPressMask,
    };
    p->win = XCreateWindow(dpy, root, mx + (mw - p->w) / 2,
                           my + (mh - p->h) / 2, p->w, p->h, 0, depth,
                           InputOutput, visual,
                           CWOverrideRedirect | CWBackPixel | CWEventMask, &a);
    XClassHint ch = {.res_name = "same-app-switcher",
                     .res_class = "Same-app-switcher"};
    XSetClassHint(dpy, p->win, &ch);
    XStoreName(dpy, p->win, "same-app-switcher");
    p->back = XCreatePixmap(dpy, root, p->w, p->h, depth);
    p->back_pic = XRenderCreatePicture(dpy, p->back, format, 0, NULL);
    p->xft = XftDrawCreate(dpy, p->back, visual, DefaultColormap(dpy, screen));
    XRenderColor tc = {
        .red = ((COLOR_TEXT >> 16) & 0xff) * 0x101,
        .green = ((COLOR_TEXT >> 8) & 0xff) * 0x101,
        .blue = (COLOR_TEXT & 0xff) * 0x101,
        .alpha = 0xffff,
    };
    XftColorAllocValue(dpy, visual, DefaultColormap(dpy, screen), &tc,
                       &p->text);
    XMapRaised(dpy, p->win);
}

static void popup_close(Popup *p)
{
    XftColorFree(dpy, visual, DefaultColormap(dpy, screen), &p->text);
    XftDrawDestroy(p->xft);
    XRenderFreePicture(dpy, p->back_pic);
    XFreePixmap(dpy, p->back);
    XDestroyWindow(dpy, p->win);
}

static void activate(Window w, Time when)
{
    XEvent e = {0};
    e.xclient.type = ClientMessage;
    e.xclient.window = w;
    e.xclient.message_type = A_ACTIVE;
    e.xclient.format = 32;
    e.xclient.data.l[0] = 2; /* request from a pager: always honoured */
    e.xclient.data.l[1] = when;
    XSendEvent(dpy, root, False,
               SubstructureRedirectMask | SubstructureNotifyMask, &e);
}

static int is_alt(XKeyEvent *k)
{
    KeySym s = XLookupKeysym(k, 0);
    return s == XK_Alt_L || s == XK_Alt_R || s == XK_Meta_L || s == XK_Meta_R;
}

static KeyCode trigger_keys[2];
static int n_trigger_keys;

static int is_trigger(unsigned keycode)
{
    for (int i = 0; i < n_trigger_keys; i++)
        if (trigger_keys[i] == keycode)
            return 1;
    return 0;
}

/*
 * Runs from the trigger key press until a window is picked or the choice is
 * cancelled. The press activated our passive grab, so every key event up to
 * the release of the trigger key is ours; taking the whole keyboard now,
 * before that release, means the Alt release cannot be missed.
 */
static void run_switcher(XKeyEvent *trigger)
{
    Tile tiles[MAX_WINDOWS];
    int n = collect_windows(tiles);
    if (n < 2)
        return;
    XGrabKeyboard(dpy, root, False, GrabModeAsync, GrabModeAsync,
                  trigger->time);
    int selected = (trigger->state & ShiftMask) ? n - 1 : 1;
    int done = 0, picked = 0;
    Time when = trigger->time;

    /* A quick tap: the Alt release is already queued; skip the picker. */
    XSync(dpy, False);
    while (!done && XPending(dpy)) {
        XEvent e;
        XNextEvent(dpy, &e);
        if (e.type == KeyRelease && is_alt(&e.xkey)) {
            done = picked = 1;
            when = e.xkey.time;
        } else if (e.type == KeyPress && is_trigger(e.xkey.keycode)) {
            int back = (e.xkey.state & ShiftMask) != 0;
            selected = (selected + (back ? n - 1 : 1)) % n;
        }
    }

    Popup p = {0};
    int shown = 0;
    if (!done) {
        popup_open(&p, tiles, n);
        shown = 1;
    }
    while (!done) {
        XEvent e;
        XNextEvent(dpy, &e);
        if (e.type == Expose && e.xexpose.count == 0) {
            draw(&p, tiles, n, selected);
        } else if (e.type == KeyPress) {
            KeySym s = XLookupKeysym(&e.xkey, 0);
            int back = (e.xkey.state & ShiftMask) != 0;
            if (is_trigger(e.xkey.keycode))
                selected = (selected + (back ? n - 1 : 1)) % n;
            else if (s == XK_Right || s == XK_Down || (s == XK_Tab && !back))
                selected = (selected + 1) % n;
            else if (s == XK_Left || s == XK_Up || s == XK_ISO_Left_Tab ||
                     s == XK_Tab)
                selected = (selected + n - 1) % n;
            else if (s == XK_Return || s == XK_KP_Enter)
                done = picked = 1;
            else if (s == XK_Escape)
                done = 1;
            when = e.xkey.time;
            if (!done)
                draw(&p, tiles, n, selected);
        } else if (e.type == KeyRelease && is_alt(&e.xkey)) {
            done = picked = 1;
            when = e.xkey.time;
        } else if (e.type == ButtonPress && e.xbutton.window == p.win) {
            int i = (e.xbutton.x - POPUP_PAD) / (p.tile_w + TILE_GAP);
            if (e.xbutton.x >= POPUP_PAD && i >= 0 && i < n) {
                selected = i;
                done = picked = 1;
                when = e.xbutton.time;
            }
        } else if (e.type == PropertyNotify && e.xproperty.atom == A_ACTIVE) {
            mru_touch(get_active());
        }
    }
    XUngrabKeyboard(dpy, when);
    if (shown)
        popup_close(&p);
    if (picked)
        activate(tiles[selected].win, when);
    free_tiles(tiles, n);
    XFlush(dpy);
}

static Atom atom(const char *name)
{
    return XInternAtom(dpy, name, False);
}

int main(void)
{
    dpy = XOpenDisplay(NULL);
    if (!dpy) {
        fprintf(stderr, "same-app-switcher: cannot open display\n");
        return 1;
    }
    screen = DefaultScreen(dpy);
    root = RootWindow(dpy, screen);
    visual = DefaultVisual(dpy, screen);
    depth = DefaultDepth(dpy, screen);
    format = XRenderFindVisualFormat(dpy, visual);
    font = XftFontOpenName(dpy, screen, FONT);
    if (!format || !font) {
        fprintf(stderr, "same-app-switcher: no XRender format or font\n");
        return 1;
    }
    A_ACTIVE = atom("_NET_ACTIVE_WINDOW");
    A_STACKING = atom("_NET_CLIENT_LIST_STACKING");
    A_CURRENT_DESKTOP = atom("_NET_CURRENT_DESKTOP");
    A_WM_DESKTOP = atom("_NET_WM_DESKTOP");
    A_TYPE = atom("_NET_WM_WINDOW_TYPE");
    A_TYPE_DOCK = atom("_NET_WM_WINDOW_TYPE_DOCK");
    A_TYPE_DESKTOP = atom("_NET_WM_WINDOW_TYPE_DESKTOP");
    A_STATE = atom("_NET_WM_STATE");
    A_SKIP_TASKBAR = atom("_NET_WM_STATE_SKIP_TASKBAR");
    A_SKIP_PAGER = atom("_NET_WM_STATE_SKIP_PAGER");
    A_WM_NAME = atom("_NET_WM_NAME");
    A_UTF8 = atom("UTF8_STRING");

    /* The key above Tab types grave on a US layout and bar on a Latin
       American one; both name the same key, but look up each. */
    KeySym syms[] = {XK_grave, XK_bar};
    for (unsigned i = 0; i < sizeof syms / sizeof *syms; i++) {
        KeyCode kc = XKeysymToKeycode(dpy, syms[i]);
        if (kc && !is_trigger(kc))
            trigger_keys[n_trigger_keys++] = kc;
    }

    XSetErrorHandler(on_x_error);
    /* Grab with and without Shift, Caps Lock and Num Lock (Mod2). */
    unsigned extra[] = {0, LockMask, Mod2Mask, LockMask | Mod2Mask};
    last_x_error = 0;
    for (int k = 0; k < n_trigger_keys; k++)
        for (unsigned i = 0; i < 4; i++) {
            XGrabKey(dpy, trigger_keys[k], Mod1Mask | extra[i], root, True,
                     GrabModeAsync, GrabModeAsync);
            XGrabKey(dpy, trigger_keys[k], Mod1Mask | ShiftMask | extra[i],
                     root, True, GrabModeAsync, GrabModeAsync);
        }
    XSync(dpy, False);
    if (last_x_error == BadAccess) {
        fprintf(stderr, "same-app-switcher: Alt plus the key above Tab is "
                        "already grabbed by another program\n");
        return 1;
    }

    XSelectInput(dpy, root, PropertyChangeMask);
    Window w = get_active();
    if (w)
        mru_touch(w);

    for (;;) {
        XEvent e;
        XNextEvent(dpy, &e);
        if (e.type == KeyPress && is_trigger(e.xkey.keycode))
            run_switcher(&e.xkey);
        else if (e.type == PropertyNotify && e.xproperty.atom == A_ACTIVE)
            mru_touch(get_active());
        else if (e.type == MappingNotify)
            XRefreshKeyboardMapping(&e.xmapping);
    }
}
