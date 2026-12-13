/* SPDX-License-Identifier: GPL-3.0-or-later
 * Independent, clipped overlays for GNU Emacs's macOS NS port.
 * No private Emacs symbols or raster rendering dependencies.
 */
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#include <emacs-module.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

int plugin_is_GPL_compatible;

/* Autorelease pools belong to the NS Emacs host, not the module.
 * Emacs initializes its outer pool before loading modules and drains
 * and recreates it during native event processing (ns_read_socket_1).
 * Module API calls may reenter Lisp, allocate, or process pending input.
 * Even otherwise balanced nested @autoreleasepool scopes can therefore
 * have their token invalidated by the host, causing badPop on exit.
 *
 * Never push a pool in an Emacs entry point or GC finalizer. ARC owns
 * strong native references; copy scalar/UTF-8 snapshots before creating
 * Lisp results. The host supplies the event-loop pool; standalone
 * native tests supply their own host pool. No private Emacs API needed.
 */

/* Each Lisp handle owns exactly one surface. Keep only a weak
 * reference to the Emacs view; ARC manages the private layer tree. */
@interface QuiverSurface : NSObject {
@public
    __weak NSView *view;
    CALayer *overlay;
    ptrdiff_t last_n;
    double last_curves[100][8], last_style[5];
    bool last_flip_y;
}
@end

@implementation QuiverSurface
- (instancetype)init
{
    self = [super init];
    if (self) last_n = -1;
    return self;
}
@end

static bool pending(emacs_env *env)
{
    return env->non_local_exit_check(env) != emacs_funcall_exit_return;
}

static emacs_value fail(emacs_env *env, const char *message)
{
    if (!pending(env)) {
        emacs_value data = env->make_string(env, message, (ptrdiff_t)strlen(message));
        emacs_value args[] = {data};
        emacs_value list = env->funcall(env, env->intern(env, "list"), 1, args);
        env->non_local_exit_signal(env, env->intern(env, "error"), list);
    }
    /* Return value is ignored when a nonlocal exit is pending. */
    return (emacs_value)NULL;
}

/* Copy Lisp bytes before allocating Cocoa objects, so no borrowed
 * Objective-C storage is passed through a reentrant host API call. */
static NSString *read_string(emacs_env *env, emacs_value value)
{
    ptrdiff_t size = 0;
    if (!env->copy_string_contents(env, value, NULL, &size) || size <= 0)
        return nil;
    ptrdiff_t capacity = size;
    char *bytes = malloc((size_t)capacity);
    if (!bytes) {
        fail(env, "Quiver: could not allocate title bytes");
        return nil;
    }
    NSString *title = nil;
    if (env->copy_string_contents(env, value, bytes, &size) &&
        !pending(env) && size > 0 && size <= capacity)
        title = [[NSString alloc] initWithBytes:bytes
                                       length:(NSUInteger)(size - 1)
                                     encoding:NSUTF8StringEncoding];
    free(bytes);
    return title;
}

static bool read_vector(emacs_env *env, emacs_value value, ptrdiff_t n, double *out)
{
    ptrdiff_t count = env->vec_size(env, value);
    if (pending(env) || count != n) return false;
    for (ptrdiff_t i = 0; i < n; i++) {
        emacs_value element = env->vec_get(env, value, i);
        if (pending(env)) return false;
        out[i] = env->extract_float(env, element);
        if (pending(env) || !isfinite(out[i])) return false;
    }
    return true;
}

static void collect_views(NSView *view, NSMutableArray<NSView *> *matches)
{
    if (!view) return;
    if ([NSStringFromClass(view.class) isEqualToString:@"EmacsView"]) {
        [matches addObject:view];
        return;
    }
    for (NSView *subview in view.subviews) collect_views(subview, matches);
}

/* Exact title match, exactly one EmacsView, no heuristics or pointer casts. */
static NSView *find_view(NSString *title)
{
    if (!title.length) return nil;
    NSMutableArray<NSView *> *matches = [NSMutableArray array];
    for (NSWindow *window in NSApp.windows) {
        if ([window.title isEqualToString:title])
            collect_views(window.contentView, matches);
    }
    return matches.count == 1 ? matches.firstObject : nil;
}

static void hide_overlay(QuiverSurface *s)
{
    s->last_n = -1;
    if (!s->overlay) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [s->overlay removeFromSuperlayer];
    s->overlay = nil;
    [CATransaction commit];
}

/* The opaque Emacs user pointer owns one ARC retain. Explicit clear
 * removes the layer synchronously. GC must not mutate an AppKit layer
 * tree: if a drawing is abandoned, transfer its last retain to a block
 * on the main queue. A never-bound or explicitly cleared handle needs
 * no deferred work. No native callback retains a Lisp object. */
static void finalize_surface(void *data)
{
    if (!data) return;
    QuiverSurface *s = (__bridge_transfer QuiverSurface *)data;
    if (s->overlay) {
        dispatch_async(dispatch_get_main_queue(), ^{
            hide_overlay(s);
            s->view = nil;
        });
    }
}

static QuiverSurface *get_surface(emacs_env *env, emacs_value value)
{
    void (*finalizer)(void *) = env->get_user_finalizer(env, value);
    if (pending(env)) return nil;
    if (finalizer != finalize_surface) {
        fail(env, "Quiver NS: invalid surface handle");
        return nil;
    }
    void *data = env->get_user_ptr(env, value);
    if (pending(env)) return nil;
    if (!data) {
        fail(env, "Quiver NS: missing surface handle");
        return nil;
    }
    return (__bridge QuiverSurface *)data;
}

static emacs_value module_create(emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
    (void)n; (void)args; (void)data;
    if (![NSThread isMainThread]) return fail(env, "Quiver: must create on the AppKit main thread");
    QuiverSurface *s = [[QuiverSurface alloc] init];
    if (!s) return fail(env, "Quiver: could not allocate surface");
    void *handle = (__bridge_retained void *)s;
    emacs_value value = env->make_user_ptr(env, finalize_surface, handle);
    if (pending(env)) finalize_surface(handle);
    return value;
}

/* Lisp coordinates are local to the clip, with a top-left origin.
 * A standalone CALayer's normal geometry is bottom-left on macOS.
 * A diagnostic switch allows the alternate orientation during GUI testing.
 */
static CGPoint point(double x, double y, double height, bool flip_y)
{
    return CGPointMake(x, flip_y ? height - y : y);
}

static void add_curve(CGMutablePathRef path, const double *p, double height,
                      bool flip_y, double stroke_width)
{
    CGPoint a = point(p[0], p[1], height, flip_y);
    CGPoint b = point(p[2], p[3], height, flip_y);
    CGPoint c = point(p[4], p[5], height, flip_y);
    CGPoint d = point(p[6], p[7], height, flip_y);
    CGPathMoveToPoint(path, NULL, a.x, a.y);
    CGPathAddCurveToPoint(path, NULL, b.x, b.y, c.x, c.y, d.x, d.y);

    /* Scale the open chevron with stroke width, but keep it shorter
     * than the final control segment and the endpoint separation.
     * Compact curves should not get oversized or backwards-looking heads. */
    double dx = d.x - c.x, dy = d.y - c.y;
    double length = hypot(dx, dy);
    double chord = hypot(d.x - a.x, d.y - a.y);
    double desired = fmax(5.0, fmin(12.0, 4.5 * stroke_width));
    double back = fmin(desired, fmin(0.8 * length, 0.55 * chord));
    if (back < 2.0) return;
    dx /= length;
    dy /= length;
    double spread = 0.45 * back;
    CGPathMoveToPoint(path, NULL, d.x - back*dx - spread*dy,
                                 d.y - back*dy + spread*dx);
    CGPathAddLineToPoint(path, NULL, d.x, d.y);
    CGPathAddLineToPoint(path, NULL, d.x - back*dx + spread*dy,
                                    d.y - back*dy - spread*dx);
}

typedef enum { UpdateFailed, UpdateChanged, UpdateUnchanged } UpdateResult;

/* Shared by the module entry point and the headless native layer test.
 * Only this surface's subtree is touched; the parent remains owned by
 * Emacs. Each sibling clips its own paths and never installs an NSView. */
static UpdateResult update_overlay(QuiverSurface *s, CALayer *parent,
                                   CGFloat scale, const double clip[4],
                                   ptrdiff_t n, const double curves[][8],
                                   const double style[5], bool flip_y)
{
    CGRect bounds = parent.bounds;
    /* Native Emacs pixels are logical points on the NS port. */
    CGFloat y = parent.geometryFlipped ? clip[1]
                                       : CGRectGetHeight(bounds) - clip[1] - clip[3];
    CGRect rect = CGRectMake(CGRectGetMinX(bounds) + clip[0],
                             CGRectGetMinY(bounds) + y, clip[2], clip[3]);
    CAShapeLayer *shape = nil;
    if ([s->overlay.sublayers.firstObject isKindOfClass:CAShapeLayer.class])
        shape = (CAShapeLayer *)s->overlay.sublayers.firstObject;

    /* Geometry alone is insufficient: a replaced layer or a Retina
     * scale change must repaint even when Lisp sends identical curves. */
    size_t curve_bytes = (size_t)n * sizeof(curves[0]);
    if (s->last_n == n && s->last_flip_y == flip_y &&
        s->overlay && shape && shape.path &&
        s->overlay.superlayer == parent &&
        shape.superlayer == s->overlay &&
        !s->overlay.hidden && !shape.hidden &&
        CGRectEqualToRect(s->overlay.frame, rect) &&
        CGRectEqualToRect(shape.frame, s->overlay.bounds) &&
        s->overlay.contentsScale == scale && shape.contentsScale == scale &&
        memcmp(s->last_curves, curves, curve_bytes) == 0 &&
        memcmp(s->last_style, style, sizeof(s->last_style)) == 0)
        return UpdateUnchanged;

    CGMutablePathRef path = CGPathCreateMutable();
    if (!path) return UpdateFailed;
    for (ptrdiff_t i = 0; i < n; i++)
        add_curve(path, curves[i], clip[3], flip_y, style[4]);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!s->overlay || s->overlay.superlayer != parent) {
        [s->overlay removeFromSuperlayer];
        s->overlay = [CALayer layer];
        s->overlay.masksToBounds = YES;
        s->overlay.geometryFlipped = NO;
        s->overlay.zPosition = 1000;
        [parent addSublayer:s->overlay];
        shape = nil;
    }
    s->overlay.hidden = NO;
    s->overlay.frame = rect;
    s->overlay.contentsScale = scale;
    if (!shape) {
        shape = [CAShapeLayer layer];
        shape.geometryFlipped = NO;
        shape.fillColor = nil;
        shape.lineCap = kCALineCapRound;
        shape.lineJoin = kCALineJoinRound;
        [s->overlay addSublayer:shape];
    }
    shape.hidden = NO;
    shape.lineWidth = style[4];
    shape.strokeColor = [NSColor colorWithSRGBRed:style[0] green:style[1]
                                                 blue:style[2] alpha:style[3]].CGColor;
    shape.frame = s->overlay.bounds;
    shape.contentsScale = scale;
    shape.path = path;
    [CATransaction commit];
    CGPathRelease(path);
    memcpy(s->last_curves, curves, curve_bytes);
    memcpy(s->last_style, style, sizeof(s->last_style));
    s->last_n = n;
    s->last_flip_y = flip_y;
    return UpdateChanged;
}

/* Bind once, using a temporary, unique Emacs frame title.  Drawing never
 * searches by title again.  A deallocated view becomes nil automatically. */
static emacs_value module_bind(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    if (![NSThread isMainThread]) return fail(env, "Quiver: must bind on the AppKit main thread");
    QuiverSurface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    ++args;
    NSString *title = read_string(env, args[0]);
    if (pending(env)) return (emacs_value)NULL;
    NSView *view = find_view(title);
    if (!view || !view.layer)
        return fail(env, "Quiver: no unique layer-backed EmacsView for the frame title");
    hide_overlay(s);
    s->view = view;
    return env->intern(env, "t");
}

static emacs_value module_update(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    if (![NSThread isMainThread]) return fail(env, "Quiver: must run on the AppKit main thread");
    QuiverSurface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    ++args;
    double clip[4], style[5];
    if (!read_vector(env, args[0], 4, clip) || clip[2] <= 0 || clip[3] <= 0)
        return fail(env, "Quiver: invalid clip rectangle");
    ptrdiff_t n = env->vec_size(env, args[1]);
    if (pending(env) || n < 0 || n > 100)
        return fail(env, "Quiver: expected at most 100 curves");
    if (!read_vector(env, args[2], 5, style) || style[4] <= 0 || style[4] > 20)
        return fail(env, "Quiver: invalid stroke style");
    for (int i = 0; i < 4; i++)
        if (style[i] < 0 || style[i] > 1)
            return fail(env, "Quiver: RGBA components must be between zero and one");
    bool flip_y = env->is_not_nil(env, args[3]);
    if (pending(env)) return (emacs_value)NULL;
    double curves[100][8];
    if (style[3] != 0) {
        for (ptrdiff_t i = 0; i < n; i++) {
            emacs_value item = env->vec_get(env, args[1], i);
            if (pending(env) || !read_vector(env, item, 8, curves[i]))
                return fail(env, "Quiver: invalid cubic curve");
        }
    }

    /* Acquire the weak view only after reading Lisp arguments. A host
     * API call during decoding must not leave us drawing to an old view. */
    NSView *view = s->view;
    if (!view || !view.window || !view.layer) {
        hide_overlay(s);
        return fail(env, "Quiver: the bound native view no longer exists; attach again");
    }
    if (n == 0 || style[3] == 0) {
        hide_overlay(s);
        return env->intern(env, "t");
    }
    UpdateResult result = update_overlay(s, view.layer, view.window.backingScaleFactor,
                                         clip, n, curves, style, flip_y);
    if (result == UpdateFailed)
        return fail(env, "Quiver: could not allocate path");
    if (result == UpdateUnchanged)
        return env->intern(env, ":unchanged");
    return env->intern(env, "t");
}

static emacs_value module_clear(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    if (![NSThread isMainThread]) return fail(env, "Quiver: must clear on the AppKit main thread");
    QuiverSurface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    hide_overlay(s);
    s->view = nil;
    return env->intern(env, "t");
}

static emacs_value module_hide(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    if (![NSThread isMainThread]) return fail(env, "Quiver: must hide on the AppKit main thread");
    QuiverSurface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    hide_overlay(s);
    return env->intern(env, "t");
}

static emacs_value module_inspect(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    if (![NSThread isMainThread]) return fail(env, "Quiver: must inspect on the AppKit main thread");
    QuiverSurface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    NSView *view = s->view;
    if (!view) return fail(env, "Quiver: no bound native view");
    NSString *info = [NSString stringWithFormat:
        @"view=%@ bounds=%@ isFlipped=%d layer=%@ layerFlipped=%d scale=%.2f overlay=%@",
        NSStringFromClass(view.class), NSStringFromRect(view.bounds), view.isFlipped,
        view.layer ? NSStringFromClass(view.layer.class) : @"nil",
        view.layer.geometryFlipped, view.window.backingScaleFactor,
        s->view == view && s->overlay.superlayer == view.layer && s->overlay
            ? NSStringFromRect(NSRectFromCGRect(s->overlay.frame)) : @"none"];
    // Copy the UTF-8 data before calling back into Emacs. ARC does
    // not make a borrowed NSString UTF8String pointer a host value.
    const char *utf8 = info.UTF8String;
    char *bytes = utf8 ? strdup(utf8) : NULL;
    if (!bytes) return fail(env, "Quiver: could not copy native inspection");
    emacs_value result = env->make_string(env, bytes, (ptrdiff_t)strlen(bytes));
    free(bytes);
    return result;
}

/* A scalar snapshot crosses the Cocoa/Lisp boundary. Capture once:
 * interning symbols, allocating floats and calling list may reenter
 * the host. No borrowed Cocoa object or local pool spans that work. */
typedef struct {
    bool bound, attached, flipped;
    CGRect bounds, clip;
    double scale, layer_scale, stroke_width;
    ptrdiff_t curves;
} SurfaceState;

static SurfaceState snapshot_surface(QuiverSurface *s)
{
    NSView *view = s->view;
    CALayer *parent = view.layer;
    bool bound = view && view.window && parent;
    CAShapeLayer *shape = nil;
    if ([s->overlay.sublayers.firstObject isKindOfClass:CAShapeLayer.class])
        shape = (CAShapeLayer *)s->overlay.sublayers.firstObject;
    bool attached = bound && s->overlay && s->overlay.superlayer == parent &&
        shape && shape.superlayer == s->overlay && shape.path &&
        !s->overlay.hidden && !shape.hidden;
    return (SurfaceState) {
        .bound = bound,
        .attached = attached,
        .flipped = parent.geometryFlipped,
        .bounds = parent ? parent.bounds : CGRectZero,
        .clip = attached ? s->overlay.frame : CGRectZero,
        .scale = bound ? view.window.backingScaleFactor : 0,
        .layer_scale = s->overlay ? s->overlay.contentsScale : 0,
        .stroke_width = attached ? shape.lineWidth : 0,
        .curves = attached ? s->last_n : 0
    };
}

/* Structured native state for lifecycle checks and geometry polling.
 * No pointer addresses escape to Lisp. A missing view is unbound;
 * a replaced/detached parent or changed backing scale queues a repaint. */
static emacs_value module_state(emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
    (void)n; (void)data;
    if (![NSThread isMainThread]) return fail(env, "Quiver: must inspect on the AppKit main thread");
    QuiverSurface *s = get_surface(env, args[0]);
    if (!s) return (emacs_value)NULL;
    SurfaceState state = snapshot_surface(s);
    emacs_value info[] = {
        env->intern(env, ":bound"), env->intern(env, state.bound ? "t" : "nil"),
        env->intern(env, ":attached"), env->intern(env, state.attached ? "t" : "nil"),
        env->intern(env, ":scale"), env->make_float(env, state.scale),
        env->intern(env, ":layer-scale"), env->make_float(env, state.layer_scale),
        env->intern(env, ":width"), env->make_float(env, state.bounds.size.width),
        env->intern(env, ":height"), env->make_float(env, state.bounds.size.height),
        env->intern(env, ":origin-x"), env->make_float(env, state.bounds.origin.x),
        env->intern(env, ":origin-y"), env->make_float(env, state.bounds.origin.y),
        env->intern(env, ":flipped"), env->intern(env, state.flipped ? "t" : "nil"),
        env->intern(env, ":x"), env->make_float(env, state.clip.origin.x),
        env->intern(env, ":y"), env->make_float(env, state.clip.origin.y),
        env->intern(env, ":clip-width"), env->make_float(env, state.clip.size.width),
        env->intern(env, ":clip-height"), env->make_float(env, state.clip.size.height),
        env->intern(env, ":curves"), env->make_integer(env, state.curves),
        env->intern(env, ":stroke-width"), env->make_float(env, state.stroke_width)
    };
    if (pending(env)) return (emacs_value)NULL;
    return env->funcall(env, env->intern(env, "list"), sizeof(info)/sizeof(info[0]), info);
}

static void register_function(emacs_env *env, const char *name, ptrdiff_t arity,
                 emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *),
                 const char *doc)
{
    emacs_value args[] = {env->intern(env, name),
                         env->make_function(env, arity, arity, fn, doc, NULL)};
    env->funcall(env, env->intern(env, "fset"), 2, args);
}

int emacs_module_init(struct emacs_runtime *runtime)
{
    if (runtime->size < (ptrdiff_t)sizeof(*runtime)) return 1;
    emacs_env *env = runtime->get_environment(runtime);
    if (env->size < (ptrdiff_t)sizeof(*env)) return 2;
    register_function(env, "quiver-native-create", 0, module_create,
         "Allocate one independent NS drawing handle.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-bind", 2, module_bind,
         "Bind HANDLE to the unique native EmacsView matching TITLE.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-update", 5, module_update,
         "Draw HANDLE's CURVES in CLIP on bound view; STYLE is RGBA and width; FLIP-Y controls path orientation. Return :unchanged if the native layer needs no update.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-hide", 1, module_hide,
         "Hide the overlay without detaching from the bound view.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-clear", 1, module_clear, "Remove only HANDLE's overlay and binding.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-inspect", 1, module_inspect, "Report HANDLE's bound native view geometry.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-state", 1, module_state, "Report HANDLE's native attachment and backing geometry.");
    if (pending(env)) return 3;
    emacs_value feature = env->intern(env, "quiver-native");
    env->funcall(env, env->intern(env, "provide"), 1, &feature);
    return pending(env) ? 3 : 0;
}
