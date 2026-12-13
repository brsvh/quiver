/* SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (C) 2026 Julian Herrera
 * Assisted-by: ChatGPT:GPT-6.2
 *
 * X11 shaped child surface.  No private Emacs symbols or borrowed Xlib
 * connection.  Cairo rasterizes coverage; X Shape defines visible pixels
 * and an independently empty input region.  XCB checked requests prevent
 * a stale window ID from invoking Emacs's Xlib error handler.
 */
#include <emacs-module.h>
#include <cairo.h>
#include <xcb/xcb.h>
#include <xcb/shape.h>
#include <xcb/damage.h>
#include <xcb/xfixes.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int plugin_is_GPL_compatible;

#define MAX_CURVES 100
#define MAX_DIMENSION 8192
#define MAX_PIXELS (16u * 1024u * 1024u)
#define MAX_RECTS 32768u

typedef struct {
    xcb_connection_t *connection;
    xcb_window_t parent, surface, root;
    uint32_t red_mask, green_mask, blue_mask, alpha_mask;
    bool mapped, damage_repaint;
    uint8_t parent_depth;
    uint32_t repaint_count;
    ptrdiff_t last_n;
    double last_clip[4], last_style[5], last_curves[MAX_CURVES][8];
    bool last_flip;
    uint32_t rectangle_count;
} Surface;

static bool pending(emacs_env *env)
{
    return env->non_local_exit_check(env) != emacs_funcall_exit_return;
}

static emacs_value fail(emacs_env *env, const char *message)
{
    if (!pending(env)) {
        emacs_value data = env->make_string(env, message, (ptrdiff_t)strlen(message));
        emacs_value list = env->funcall(env, env->intern(env, "list"), 1, &data);
        if (!pending(env))
            env->non_local_exit_signal(env, env->intern(env, "error"), list);
    }
    return (emacs_value)NULL;
}

static bool checked(Surface *s, xcb_void_cookie_t cookie)
{
    xcb_generic_error_t *err = xcb_request_check(s->connection, cookie);
    bool ok = !err && !xcb_connection_has_error(s->connection);
    free(err);
    return ok;
}

/* The legacy shaped-child path uses full ARGB-parent damage after
   actual surface transitions. This can repair incremental repaint
   artifacts but is not sufficient for all compositors. Prefer the
   separately composited sibling when the helper is available. */
static bool supports_damage_repaint(Surface *s)
{
    const xcb_query_extension_reply_t *fixes =
        xcb_get_extension_data(s->connection, &xcb_xfixes_id);
    const xcb_query_extension_reply_t *damage =
        xcb_get_extension_data(s->connection, &xcb_damage_id);
    if (!fixes || !fixes->present || !damage || !damage->present)
        return false;
    xcb_xfixes_query_version_reply_t *fv = xcb_xfixes_query_version_reply(
        s->connection, xcb_xfixes_query_version(s->connection, 2, 0), NULL);
    xcb_damage_query_version_reply_t *dv = xcb_damage_query_version_reply(
        s->connection, xcb_damage_query_version(s->connection, 1, 1), NULL);
    bool ok = fv && fv->major_version >= 2 && dv &&
        (dv->major_version > 1 ||
         (dv->major_version == 1 && dv->minor_version >= 1));
    free(fv);
    free(dv);
    return ok;
}

static void repaint_parent(Surface *s)
{
    if (!s->connection || !s->parent || !s->damage_repaint) return;
    xcb_get_geometry_reply_t *geom = xcb_get_geometry_reply(
        s->connection, xcb_get_geometry(s->connection, s->parent), NULL);
    if (!geom) return;
    xcb_rectangle_t rect = {0, 0, geom->width, geom->height};
    free(geom);
    xcb_xfixes_region_t region = xcb_generate_id(s->connection);
    if (!checked(s, xcb_xfixes_create_region_checked(s->connection, region, 1, &rect)))
        return;
    if (checked(s, xcb_damage_add_checked(s->connection, s->parent, region)))
        ++s->repaint_count;
    checked(s, xcb_xfixes_destroy_region_checked(s->connection, region));
}

static void clear(Surface *s)
{
    /* A separate connection owns exactly this session's resources.
       Closing it also destroys a mapped window after an interrupted update. */
    if (s->connection) {
        if (s->surface) {
            bool was_mapped = s->mapped;
            /* Complete destruction before notifying the compositor.
               Disconnecting a still-existing child after the notification
               could introduce another incremental damage transition. */
            if (checked(s, xcb_destroy_window_checked(s->connection, s->surface)) &&
                was_mapped)
                repaint_parent(s);
        }
        xcb_disconnect(s->connection);
    }
    s->connection = NULL;
    s->parent = s->surface = s->root = XCB_NONE;
    s->mapped = false;
    s->last_n = -1;
    s->rectangle_count = s->repaint_count = 0;
    s->parent_depth = 0;
    s->damage_repaint = false;
}

/* An opaque user pointer is the only native session identity.  Explicit
   clear disconnects immediately; the finalizer also handles abandoned
   handles.  Check the finalizer before dereferencing a foreign pointer. */
static void finalize_surface(void *ptr)
{
    Surface *s = ptr;
    if (s) {
        /* Do not perform synchronous X requests during garbage collection.
           Closing the connection destroys its windows. */
        if (s->connection) xcb_disconnect(s->connection);
        free(s);
    }
}

static Surface *get_surface(emacs_env *env, emacs_value value)
{
    void (*finalizer)(void *) = env->get_user_finalizer(env, value);
    if (pending(env)) return NULL;
    if (finalizer != finalize_surface) {
        fail(env, "Quiver X11: invalid surface handle");
        return NULL;
    }
    Surface *s = env->get_user_ptr(env, value);
    if (pending(env)) return NULL;
    if (!s) fail(env, "Quiver X11: missing surface handle");
    return s;
}

static emacs_value module_create(emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
    (void)n; (void)args; (void)data;
    Surface *s = calloc(1, sizeof(*s));
    if (!s) return fail(env, "Quiver X11: allocation failed");
    s->last_n = -1;
    emacs_value value = env->make_user_ptr(env, finalize_surface, s);
    if (pending(env)) free(s);
    return value;
}

static emacs_value xerror(Surface *s, emacs_env *env, const char *message)
{
    clear(s);
    return fail(env, message);
}

static bool hide(Surface *s)
{
    s->last_n = -1;
    if (!s->connection || !s->surface || !s->mapped) return true;
    if (!checked(s, xcb_unmap_window_checked(s->connection, s->surface))) {
        clear(s);
        return false;
    }
    s->mapped = false;
    repaint_parent(s);
    return true;
}

static bool read_vector(emacs_env *env, emacs_value value, ptrdiff_t n, double *out)
{
    ptrdiff_t count = env->vec_size(env, value);
    if (pending(env) || count != n) return false;
    for (ptrdiff_t i = 0; i < n; ++i) {
        emacs_value item = env->vec_get(env, value, i);
        if (pending(env)) return false;
        out[i] = env->extract_float(env, item);
        if (pending(env) || !isfinite(out[i])) return false;
    }
    return true;
}

static char *read_display(emacs_env *env, emacs_value value)
{
    ptrdiff_t n = 0;
    if (!env->copy_string_contents(env, value, NULL, &n) || n < 1 || n > 4096)
        return NULL;
    char *name = malloc((size_t)n);
    if (!name) return NULL;
    if (!env->copy_string_contents(env, value, name, &n)) {
        free(name);
        return NULL;
    }
    return name;
}

static bool find_visual(Surface *s, xcb_visualid_t id)
{
    const xcb_setup_t *setup = xcb_get_setup(s->connection);
    for (xcb_screen_iterator_t screen = xcb_setup_roots_iterator(setup);
         screen.rem; xcb_screen_next(&screen)) {
        for (xcb_depth_iterator_t d = xcb_screen_allowed_depths_iterator(screen.data);
             d.rem; xcb_depth_next(&d)) {
            for (xcb_visualtype_iterator_t v = xcb_depth_visuals_iterator(d.data);
                 v.rem; xcb_visualtype_next(&v)) {
                if (v.data->visual_id != id) continue;
                if (v.data->_class != XCB_VISUAL_CLASS_TRUE_COLOR)
                    return false;
                s->red_mask = v.data->red_mask;
                s->green_mask = v.data->green_mask;
                s->blue_mask = v.data->blue_mask;
                return true;
            }
        }
    }
    return false;
}

static uint32_t channel(double value, uint32_t mask)
{
    if (!mask) return 0;
    unsigned shift = 0;
    while (((mask >> shift) & 1u) == 0u) ++shift;
    uint32_t levels = mask >> shift;
    return ((uint32_t)llround(value * (double)levels) << shift) & mask;
}

static emacs_value module_bind(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    Surface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    ++args;
    char *display = read_display(env, args[0]);
    if (!display) return fail(env, "Quiver X11: invalid display name");
    intmax_t xid = env->extract_integer(env, args[1]);
    if (pending(env) || xid <= 0 || (uintmax_t)xid > UINT32_MAX) {
        free(display);
        return fail(env, "Quiver X11: invalid parent window ID");
    }
    clear(s);
    s->connection = xcb_connect(*display ? display : NULL, NULL);
    free(display);
    if (!s->connection || xcb_connection_has_error(s->connection))
        return xerror(s, env, "Quiver X11: could not connect to the frame's display");
    s->parent = (xcb_window_t)xid;
    const xcb_query_extension_reply_t *ext =
        xcb_get_extension_data(s->connection, &xcb_shape_id);
    if (!ext || !ext->present)
        return xerror(s, env, "Quiver X11: the SHAPE extension is unavailable");
    xcb_shape_query_version_reply_t *version =
        xcb_shape_query_version_reply(s->connection, xcb_shape_query_version(s->connection), NULL);
    bool input_shape = version &&
        (version->major_version > 1 ||
         (version->major_version == 1 && version->minor_version >= 1));
    free(version);
    if (!input_shape)
        return xerror(s, env, "Quiver X11: SHAPE 1.1 input regions are required");
    xcb_get_window_attributes_reply_t *attrs =
        xcb_get_window_attributes_reply(s->connection, xcb_get_window_attributes(s->connection, s->parent), NULL);
    xcb_get_geometry_reply_t *geom =
        xcb_get_geometry_reply(s->connection, xcb_get_geometry(s->connection, s->parent), NULL);
    bool ok = attrs && geom && attrs->_class == XCB_WINDOW_CLASS_INPUT_OUTPUT
        && find_visual(s, attrs->visual);
    if (geom) {
        s->root = geom->root;
        s->parent_depth = geom->depth;
        s->alpha_mask = geom->depth == 32 ? ~(s->red_mask | s->green_mask | s->blue_mask) : 0;
    }
    free(attrs);
    free(geom);
    if (!ok) return xerror(s, env, "Quiver X11: parent is not a live TrueColor window");
    s->damage_repaint = s->parent_depth == 32 && supports_damage_repaint(s);
    return env->intern(env, "t");
}

static void add_curve(cairo_t *cr, const double *p, double height,
                      bool flip, double width)
{
    double a[8];
    memcpy(a, p, sizeof(a));
    if (flip)
        for (int i = 1; i < 8; i += 2) a[i] = height - a[i];
    cairo_move_to(cr, a[0], a[1]);
    cairo_curve_to(cr, a[2], a[3], a[4], a[5], a[6], a[7]);
    /* Match the macOS renderer's open chevron and short-curve limits. */
    double dx = a[6] - a[4], dy = a[7] - a[5];
    double length = hypot(dx, dy), chord = hypot(a[6]-a[0], a[7]-a[1]);
    double back = fmin(fmax(5.0, fmin(12.0, 4.5*width)),
                       fmin(0.8*length, 0.55*chord));
    if (back < 2.0) return;
    dx /= length;
    dy /= length;
    double spread = 0.45*back;
    cairo_move_to(cr, a[6]-back*dx-spread*dy, a[7]-back*dy+spread*dx);
    cairo_line_to(cr, a[6], a[7]);
    cairo_line_to(cr, a[6]-back*dx+spread*dy, a[7]-back*dy-spread*dx);
}

static bool make_shape(Surface *s, int width, int height, ptrdiff_t n,
                       double curves[MAX_CURVES][8], const double *style,
                       bool flip, xcb_rectangle_t **out, uint32_t *count)
{
    cairo_surface_t *mask = cairo_image_surface_create(CAIRO_FORMAT_A8, width, height);
    cairo_t *cr = cairo_create(mask);
    cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, 1, 1, 1, 1);
    cairo_set_line_width(cr, style[4]);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    for (ptrdiff_t i = 0; i < n; ++i)
        add_curve(cr, curves[i], height, flip, style[4]);
    cairo_stroke(cr);
    bool ok = cairo_status(cr) == CAIRO_STATUS_SUCCESS;
    cairo_destroy(cr);
    cairo_surface_flush(mask);
    if (!ok || cairo_surface_status(mask) != CAIRO_STATUS_SUCCESS) {
        cairo_surface_destroy(mask);
        return false;
    }

    /* Binary coverage is intentional: the X server clips the child
       to the stroke pixels.  Unlike a rectangular ARGB child this does
       not flatten a transparent background into the parent hierarchy.
       Limit request size even on servers without BIG-REQUESTS. */
    uint32_t words = xcb_get_maximum_request_length(s->connection);
    uint32_t limit = words > 16 ? (words-16)/2 : 0;
    if (limit > MAX_RECTS) limit = MAX_RECTS;
    xcb_rectangle_t *rects = limit ? malloc((size_t)limit*sizeof(*rects)) : NULL;
    if (!rects) { cairo_surface_destroy(mask); return false; }
    unsigned char *pixels = cairo_image_surface_get_data(mask);
    int stride = cairo_image_surface_get_stride(mask);
    uint32_t used = 0;
    for (int y = 0; y < height && ok; ++y) {
        const unsigned char *row = pixels + (size_t)y*(size_t)stride;
        for (int x = 0; x < width;) {
            while (x < width && row[x] < 96) ++x;
            int start = x;
            while (x < width && row[x] >= 96) ++x;
            if (x == start) continue;
            if (used == limit) { ok = false; break; }
            rects[used++] = (xcb_rectangle_t){
                (int16_t)start, (int16_t)y, (uint16_t)(x-start), 1};
        }
    }
    cairo_surface_destroy(mask);
    if (!ok) { free(rects); return false; }
    *out = rects;
    *count = used;
    return true;
}

/* Check that the child still belongs to its parent and is above any
   overlapping, viewable child.  Disjoint Quiver clips do not need to be
   ordered relative to each other.  Unconditionally raising on every
   deduplicated redraw causes siblings to leapfrog and can invalidate
   Picom's cached pixels of an ARGB parent even though the shapes did
   not change.  Querying the tree also detects a destroyed surface. */
static bool ensure_stacking(Surface *s, const double *clip, bool *raised)
{
    *raised = false;
    xcb_query_tree_reply_t *tree = xcb_query_tree_reply(
        s->connection, xcb_query_tree(s->connection, s->parent), NULL);
    if (!tree) return false;

    xcb_window_t *children = xcb_query_tree_children(tree);
    int count = xcb_query_tree_children_length(tree);
    int index = 0;
    while (index < count && children[index] != s->surface) ++index;
    if (index == count) {
        free(tree);
        return false;
    }

    int x = (int)clip[0], y = (int)clip[1];
    int right = x + (int)ceil(clip[2]), bottom = y + (int)ceil(clip[3]);
    bool raise = false;
    for (int i = index + 1; i < count && !raise; ++i) {
        xcb_get_window_attributes_reply_t *attrs = xcb_get_window_attributes_reply(
            s->connection, xcb_get_window_attributes(s->connection, children[i]), NULL);
        bool viewable = attrs && attrs->_class == XCB_WINDOW_CLASS_INPUT_OUTPUT &&
            attrs->map_state == XCB_MAP_STATE_VIEWABLE;
        free(attrs);
        if (!viewable) continue;
        xcb_get_geometry_reply_t *geom = xcb_get_geometry_reply(
            s->connection, xcb_get_geometry(s->connection, children[i]), NULL);
        if (!geom) continue;
        int sibling_right = geom->x + geom->width + 2 * geom->border_width;
        int sibling_bottom = geom->y + geom->height + 2 * geom->border_width;
        raise = x < sibling_right && right > geom->x &&
                y < sibling_bottom && bottom > geom->y;
        free(geom);
    }
    free(tree);
    if (raise) {
        uint32_t above = XCB_STACK_MODE_ABOVE;
        if (!checked(s, xcb_configure_window_checked(s->connection, s->surface,
                                                     XCB_CONFIG_WINDOW_STACK_MODE, &above)))
            return false;
        *raised = true;
    }
    return !xcb_connection_has_error(s->connection);
}

static emacs_value module_update(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    Surface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    ++args;
    if (!s->connection || !s->parent)
        return fail(env, "Quiver X11: no live bound parent");
    double clip[4], style[5], curves[MAX_CURVES][8];
    if (!read_vector(env, args[0], 4, clip) ||
        clip[0] < 0 || clip[1] < 0 || clip[0] > INT16_MAX ||
        clip[1] > INT16_MAX || clip[2] < 1 || clip[3] < 1 ||
        clip[2] > MAX_DIMENSION || clip[3] > MAX_DIMENSION ||
        clip[2]*clip[3] > MAX_PIXELS)
        return fail(env, "Quiver X11: invalid or oversized clip");
    ptrdiff_t n = env->vec_size(env, args[1]);
    if (pending(env) || n < 0 || n > MAX_CURVES ||
        !read_vector(env, args[2], 5, style) || style[4] <= 0 || style[4] > 20)
        return fail(env, "Quiver X11: invalid curves or stroke width");
    for (int i = 0; i < 4; ++i)
        if (style[i] < 0 || style[i] > 1)
            return fail(env, "Quiver X11: invalid RGBA components");
    bool flip = env->is_not_nil(env, args[3]);
    if (pending(env)) return (emacs_value)NULL;
    if (!n || style[3] == 0) {
        if (!hide(s)) return fail(env, "Quiver X11: lost overlay window");
        return env->intern(env, "t");
    }
    for (ptrdiff_t i = 0; i < n; ++i) {
        emacs_value item = env->vec_get(env, args[1], i);
        if (pending(env) || !read_vector(env, item, 8, curves[i]))
            return fail(env, "Quiver X11: invalid cubic");
        for (int k = 0; k < 8; ++k)
            if (fabs(curves[i][k]) > 4*MAX_DIMENSION)
                return fail(env, "Quiver X11: curve coordinate out of bounds");
    }

    if (s->mapped && s->last_n == n && s->last_flip == flip &&
        memcmp(s->last_clip, clip, sizeof(clip)) == 0 &&
        memcmp(s->last_style, style, sizeof(style)) == 0 &&
        memcmp(s->last_curves, curves, (size_t)n*sizeof(curves[0])) == 0) {
        bool raised;
        if (!ensure_stacking(s, clip, &raised))
            return xerror(s, env, "Quiver X11: bound surface disappeared");
        if (raised) repaint_parent(s);
        return env->intern(env, ":unchanged");
    }

    int x = (int)clip[0], y = (int)clip[1];
    int width = (int)ceil(clip[2]), height = (int)ceil(clip[3]);
    if ((size_t)width*(size_t)height > MAX_PIXELS)
        return fail(env, "Quiver X11: oversized raster");
    xcb_rectangle_t *rects = NULL;
    uint32_t count = 0;
    if (!make_shape(s, width, height, n, curves, style, flip, &rects, &count))
        return fail(env, "Quiver X11: could not rasterize bounded stroke shape");
    if (!count) {
        free(rects);
        if (!hide(s)) return fail(env, "Quiver X11: lost overlay window");
        return env->intern(env, "t");
    }

    /* TrueColor background paints the solid stroke automatically on expose.
       Nonzero opacity is currently solid; zero is handled above. */
    uint32_t pixel = s->alpha_mask | channel(style[0], s->red_mask) |
                     channel(style[1], s->green_mask) |
                     channel(style[2], s->blue_mask);
    bool ok = true;
    if (!s->surface) {
        s->surface = xcb_generate_id(s->connection);
        uint32_t attrs[] = {pixel, 0, 1, 0};
        ok = checked(s, xcb_create_window_checked(s->connection, XCB_COPY_FROM_PARENT,
                       s->surface, s->parent, (int16_t)x, (int16_t)y,
                       (uint16_t)width, (uint16_t)height, 0,
                       XCB_WINDOW_CLASS_INPUT_OUTPUT, XCB_COPY_FROM_PARENT,
                       XCB_CW_BACK_PIXEL | XCB_CW_BORDER_PIXEL |
                       XCB_CW_OVERRIDE_REDIRECT | XCB_CW_EVENT_MASK, attrs));
        /* Never map a window until its input and bounding shapes exist. */
        if (ok)
            ok = checked(s, xcb_shape_rectangles_checked(s->connection, XCB_SHAPE_SO_SET,
                           XCB_SHAPE_SK_INPUT, XCB_CLIP_ORDERING_UNSORTED,
                           s->surface, 0, 0, 0, NULL));
    } else {
        /* Unmap during size/shape replacement so a transient rectangular
           window cannot obscure text or receive input. */
        if (s->mapped) ok = hide(s);
        uint32_t dims[] = {(uint32_t)x, (uint32_t)y, (uint32_t)width, (uint32_t)height};
        if (ok) ok = checked(s, xcb_configure_window_checked(s->connection, s->surface,
                            XCB_CONFIG_WINDOW_X | XCB_CONFIG_WINDOW_Y |
                            XCB_CONFIG_WINDOW_WIDTH | XCB_CONFIG_WINDOW_HEIGHT, dims));
        if (ok) ok = checked(s, xcb_change_window_attributes_checked(s->connection, s->surface,
                            XCB_CW_BACK_PIXEL, &pixel));
    }
    if (ok) ok = checked(s, xcb_shape_rectangles_checked(s->connection, XCB_SHAPE_SO_SET,
                         XCB_SHAPE_SK_BOUNDING, XCB_CLIP_ORDERING_Y_SORTED,
                         s->surface, 0, 0, count, rects));
    free(rects);
    bool raised;
    if (ok) ok = ensure_stacking(s, clip, &raised);
    if (ok) ok = checked(s, xcb_map_window_checked(s->connection, s->surface));
    if (ok) ok = checked(s, xcb_clear_area_checked(s->connection, 0, s->surface, 0, 0, 0, 0));
    if (!ok) return xerror(s, env, "Quiver X11: could not update child surface");
    s->mapped = true;
    repaint_parent(s);
    s->rectangle_count = count;
    memcpy(s->last_clip, clip, sizeof(clip));
    memcpy(s->last_style, style, sizeof(style));
    memcpy(s->last_curves, curves, (size_t)n*sizeof(curves[0]));
    s->last_n = n;
    s->last_flip = flip;
    return env->intern(env, "t");
}

static emacs_value module_hide(emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
    (void)n; (void)data;
    Surface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    hide(s); /* Already destroyed is equivalent to hidden. */
    return env->intern(env, "t");
}

static emacs_value module_clear(emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
    (void)n; (void)data;
    Surface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    clear(s);
    return env->intern(env, "t");
}

/* Query the compositor selection of the parent's actual X screen,
   not the preferred screen of an unrelated display connection. */
static bool has_compositor(Surface *s)
{
    if (!s->connection || !s->root) return false;
    int screen = 0;
    xcb_screen_iterator_t it =
        xcb_setup_roots_iterator(xcb_get_setup(s->connection));
    for (; it.rem && it.data->root != s->root; xcb_screen_next(&it))
        ++screen;
    if (!it.rem) return false;
    char name[64];
    int length = snprintf(name, sizeof(name), "_NET_WM_CM_S%d", screen);
    if (length < 0 || (size_t)length >= sizeof(name)) return false;
    xcb_intern_atom_reply_t *atom = xcb_intern_atom_reply(
        s->connection, xcb_intern_atom(s->connection, 1, (uint16_t)length, name), NULL);
    if (!atom) return false;
    xcb_atom_t id = atom->atom;
    free(atom);
    if (id == XCB_ATOM_NONE) return false;
    xcb_get_selection_owner_reply_t *owner = xcb_get_selection_owner_reply(
        s->connection, xcb_get_selection_owner(s->connection, id), NULL);
    bool present = owner && owner->owner != XCB_NONE;
    free(owner);
    return present;
}

static emacs_value module_inspect(emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
    (void)n; (void)data;
    Surface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    int root_x = 0, root_y = 0, input_rectangles = -1;
    if (s->connection && s->parent) {
        xcb_translate_coordinates_reply_t *pos =
            xcb_translate_coordinates_reply(s->connection,
                xcb_translate_coordinates(s->connection, s->parent, s->root, 0, 0), NULL);
        if (!pos) return xerror(s, env, "Quiver X11: parent no longer exists");
        root_x = pos->dst_x;
        root_y = pos->dst_y;
        free(pos);
        if (s->surface) {
            xcb_shape_get_rectangles_reply_t *input =
                xcb_shape_get_rectangles_reply(s->connection,
                    xcb_shape_get_rectangles(s->connection, s->surface, XCB_SHAPE_SK_INPUT), NULL);
            if (!input) return xerror(s, env, "Quiver X11: surface no longer exists");
            input_rectangles = (int)input->rectangles_len;
            free(input);
        }
    }
    emacs_value info[] = {
        env->intern(env, ":parent"), env->make_integer(env, s->parent),
        env->intern(env, ":window"), env->make_integer(env, s->surface),
        env->intern(env, ":mapped"), env->intern(env, s->mapped ? "t" : "nil"),
        env->intern(env, ":rectangles"), env->make_integer(env, s->rectangle_count),
        env->intern(env, ":input-rectangles"), env->make_integer(env, input_rectangles),
        env->intern(env, ":root-x"), env->make_integer(env, root_x),
        env->intern(env, ":root-y"), env->make_integer(env, root_y),
        env->intern(env, ":parent-depth"), env->make_integer(env, s->parent_depth),
        env->intern(env, ":damage-repaint"), env->intern(env, s->damage_repaint ? "t" : "nil"),
        env->intern(env, ":repaint-count"), env->make_integer(env, s->repaint_count),
        env->intern(env, ":opacity-mode"), env->intern(env, "binary"),
        env->intern(env, ":placement"), env->intern(env, "child"),
        env->intern(env, ":composited"), env->intern(env, has_compositor(s) ? "t" : "nil")
    };
    return env->funcall(env, env->intern(env, "list"),
                         (ptrdiff_t)(sizeof(info)/sizeof(info[0])), info);
}

static void register_function(emacs_env *env, const char *name, ptrdiff_t arity,
             emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *),
             const char *doc)
{
    if (pending(env)) return;
    emacs_value args[] = {env->intern(env, name),
        env->make_function(env, arity, arity, fn, doc, NULL)};
    env->funcall(env, env->intern(env, "fset"), 2, args);
}

int emacs_module_init(struct emacs_runtime *runtime)
{
    if (runtime->size < (ptrdiff_t)sizeof(*runtime)) return 1;
    emacs_env *env = runtime->get_environment(runtime);
    if (env->size < (ptrdiff_t)sizeof(*env)) return 2;
    register_function(env, "quiver-x11-create", 0, module_create,
                      "Allocate an independent native X11 surface handle.");
    register_function(env, "quiver-x11-bind", 3, module_bind,
                      "Bind HANDLE to DISPLAY and the numeric inner X11 window ID.");
    register_function(env, "quiver-x11-update", 5, module_update,
                      "Draw HANDLE CLIP CURVES STYLE FLIP-Y using an X11 stroke shape.");
    register_function(env, "quiver-x11-hide", 1, module_hide,
                      "Unmap the overlay belonging to HANDLE.");
    register_function(env, "quiver-x11-clear", 1, module_clear,
                      "Release HANDLE's X11 connection and resources.");
    register_function(env, "quiver-x11-inspect", 1, module_inspect,
                      "Return HANDLE's native surface and input-region diagnostics.");
    if (pending(env)) return 3;
    emacs_value feature = env->intern(env, "quiver-x11-native");
    env->funcall(env, env->intern(env, "provide"), 1, &feature);
    return pending(env) ? 3 : 0;
}
