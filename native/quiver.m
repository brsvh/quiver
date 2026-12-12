/* SPDX-License-Identifier: GPL-3.0-or-later
 * Experimental, reusable single-window overlay for GNU Emacs's macOS NS port.
 * No private Emacs symbols or raster rendering dependencies.
 */
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <emacs-module.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

int plugin_is_GPL_compatible;

/* Only touched on the AppKit main thread.  Never retain an Emacs view. */
static __weak NSView *active_view;
static CALayer *active_overlay;
/* Cache only plain numeric inputs; never retain a native view or parent. */
static ptrdiff_t last_n = -1;
static double last_curves[100][8], last_style[5];
static bool last_flip_y;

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

static NSString *read_string(emacs_env *env, emacs_value value)
{
    ptrdiff_t size = 0;
    if (!env->copy_string_contents(env, value, NULL, &size) || size <= 0)
        return nil;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)size];
    if (!env->copy_string_contents(env, value, data.mutableBytes, &size))
        return nil;
    return [[NSString alloc] initWithBytes:data.bytes
                                  length:(NSUInteger)(size - 1)
                                encoding:NSUTF8StringEncoding];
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

static void hide_overlay(void)
{
    last_n = -1;
    if (!active_overlay) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [active_overlay removeFromSuperlayer];
    active_overlay = nil;
    [CATransaction commit];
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

/* Bind once, using a temporary, unique Emacs frame title.  Drawing never
 * searches by title again.  A deallocated view becomes nil automatically. */
static emacs_value module_bind(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    @autoreleasepool {
        if (![NSThread isMainThread]) return fail(env, "Quiver: must bind on the AppKit main thread");
        NSString *title = read_string(env, args[0]);
        if (pending(env)) return (emacs_value)NULL;
        NSView *view = find_view(title);
        if (!view || !view.layer)
            return fail(env, "Quiver: no unique layer-backed EmacsView for the frame title");
        hide_overlay();
        active_view = view;
        return env->intern(env, "t");
    }
}

static emacs_value module_update(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)data;
    @autoreleasepool {
        if (![NSThread isMainThread]) return fail(env, "Quiver: must run on the AppKit main thread");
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
        NSView *view = active_view;
        if (!view || !view.window || !view.layer) {
            hide_overlay();
            return fail(env, "Quiver: the bound native view no longer exists; attach again");
        }
        if (n == 0) {
            hide_overlay();
            return env->intern(env, "t");
        }
        double curves[100][8];
        for (ptrdiff_t i = 0; i < n; i++) {
            emacs_value item = env->vec_get(env, args[1], i);
            if (pending(env) || !read_vector(env, item, 8, curves[i]))
                return fail(env, "Quiver: invalid cubic curve");
        }

        CALayer *parent = view.layer;
        CGRect bounds = parent.bounds;
        /* Native Emacs pixels are logical points on the NS port. */
        CGFloat y = parent.geometryFlipped ? clip[1]
                                           : CGRectGetHeight(bounds) - clip[1] - clip[3];
        CGRect rect = CGRectMake(CGRectGetMinX(bounds) + clip[0],
                                 CGRectGetMinY(bounds) + y, clip[2], clip[3]);
        CGFloat scale = view.window.backingScaleFactor;
        CAShapeLayer *shape = nil;
        if ([active_overlay.sublayers.firstObject isKindOfClass:CAShapeLayer.class])
            shape = (CAShapeLayer *)active_overlay.sublayers.firstObject;

        /* Geometry alone is insufficient: a replaced layer or a Retina
         * scale change must repaint even when Lisp sends identical curves. */
        size_t curve_bytes = (size_t)n * sizeof(curves[0]);
        if (last_n == n && last_flip_y == flip_y &&
            active_overlay && shape && shape.path &&
            active_overlay.superlayer == parent &&
            shape.superlayer == active_overlay &&
            !active_overlay.hidden && !shape.hidden &&
            CGRectEqualToRect(active_overlay.frame, rect) &&
            CGRectEqualToRect(shape.frame, active_overlay.bounds) &&
            active_overlay.contentsScale == scale && shape.contentsScale == scale &&
            memcmp(last_curves, curves, curve_bytes) == 0 &&
            memcmp(last_style, style, sizeof(style)) == 0)
            return env->intern(env, ":unchanged");

        CGMutablePathRef path = CGPathCreateMutable();
        if (!path) return fail(env, "Quiver: could not allocate path");
        for (ptrdiff_t i = 0; i < n; i++)
            add_curve(path, curves[i], clip[3], flip_y, style[4]);

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (!active_overlay || active_overlay.superlayer != parent) {
            [active_overlay removeFromSuperlayer];
            active_overlay = [CALayer layer];
            active_overlay.masksToBounds = YES;
            active_overlay.geometryFlipped = NO;
            active_overlay.zPosition = 1000;
            [parent addSublayer:active_overlay];
            shape = nil;
        }
        active_overlay.frame = rect;
        active_overlay.contentsScale = scale;
        if (!shape) {
            shape = [CAShapeLayer layer];
            shape.geometryFlipped = NO;
            shape.fillColor = nil;
            shape.lineCap = kCALineCapRound;
            shape.lineJoin = kCALineJoinRound;
            [active_overlay addSublayer:shape];
        }
        shape.lineWidth = style[4];
        shape.strokeColor = [NSColor colorWithSRGBRed:style[0] green:style[1]
                                                     blue:style[2] alpha:style[3]].CGColor;
        shape.frame = active_overlay.bounds;
        shape.contentsScale = scale;
        shape.path = path;
        [CATransaction commit];
        CGPathRelease(path);
        memcpy(last_curves, curves, curve_bytes);
        memcpy(last_style, style, sizeof(style));
        last_n = n;
        last_flip_y = flip_y;
        return env->intern(env, "t");
    }
}

static emacs_value module_clear(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)args; (void)data;
    @autoreleasepool {
        if (![NSThread isMainThread]) return fail(env, "Quiver: must clear on the AppKit main thread");
        hide_overlay();
        active_view = nil;
        return env->intern(env, "t");
    }
}

static emacs_value module_hide(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)args; (void)data;
    @autoreleasepool {
        if (![NSThread isMainThread]) return fail(env, "Quiver: must hide on the AppKit main thread");
        hide_overlay();
        return env->intern(env, "t");
    }
}

static emacs_value module_inspect(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
    (void)nargs; (void)args; (void)data;
    @autoreleasepool {
        if (![NSThread isMainThread]) return fail(env, "Quiver: must inspect on the AppKit main thread");
        NSView *view = active_view;
        if (!view) return fail(env, "Quiver: no bound native view");
        NSString *info = [NSString stringWithFormat:
            @"view=%@ bounds=%@ isFlipped=%d layer=%@ layerFlipped=%d scale=%.2f overlay=%@",
            NSStringFromClass(view.class), NSStringFromRect(view.bounds), view.isFlipped,
            view.layer ? NSStringFromClass(view.layer.class) : @"nil",
            view.layer.geometryFlipped, view.window.backingScaleFactor,
            active_view == view && active_overlay.superlayer == view.layer && active_overlay
                ? NSStringFromRect(NSRectFromCGRect(active_overlay.frame)) : @"none"];
        const char *utf8 = info.UTF8String;
        return env->make_string(env, utf8, (ptrdiff_t)strlen(utf8));
    }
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
    register_function(env, "quiver-native-bind", 1, module_bind,
         "Bind to the unique native EmacsView matching TITLE.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-update", 4, module_update,
         "Draw CURVES in CLIP on bound view; STYLE is RGBA and width; FLIP-Y controls path orientation. Return :unchanged if the native layer needs no update.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-hide", 0, module_hide,
         "Hide the overlay without detaching from the bound view.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-clear", 0, module_clear, "Remove the experimental overlay.");
    if (pending(env)) return 3;
    register_function(env, "quiver-native-inspect", 0, module_inspect, "Report bound native view geometry.");
    if (pending(env)) return 3;
    emacs_value feature = env->intern(env, "quiver-native");
    env->funcall(env, env->intern(env, "provide"), 1, &feature);
    return pending(env) ? 3 : 0;
}
