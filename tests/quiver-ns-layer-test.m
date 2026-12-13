/* SPDX-License-Identifier: GPL-3.0-or-later
 * Headless test of the production CoreAnimation layer construction.
 * No WindowServer connection, synthetic NSApp, or private Emacs symbols.
 */
#import "../native/quiver.m"
#include <stdio.h>
#include <stdlib.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "NS layer check failed at line %d: %s\n", __LINE__, #expr); \
        exit(1); \
    } \
} while (0)

static CALayer *make_parent(bool flipped)
{
    CALayer *parent = [CALayer layer];
    parent.bounds = CGRectMake(11, 17, 800, 600);
    parent.geometryFlipped = flipped;
    return parent;
}

static CAShapeLayer *shape_of(QuiverSurface *s)
{
    CHECK(s->overlay.sublayers.count == 1);
    CHECK([s->overlay.sublayers.firstObject isKindOfClass:CAShapeLayer.class]);
    return (CAShapeLayer *)s->overlay.sublayers.firstObject;
}

static void check_pair(bool flipped)
{
    CALayer *parent = make_parent(flipped);
    CALayer *replacement = make_parent(flipped);
    CALayer *unrelated = [CALayer layer];
    [parent addSublayer:unrelated];
    QuiverSurface *a = [[QuiverSurface alloc] init];
    QuiverSurface *b = [[QuiverSurface alloc] init];
    const double ac[4] = {10, 20, 350, 480};
    const double bc[4] = {400, 30, 350, 480};
    const double ap[1][8] = {{20, 30, 100, 20, 150, 110, 220, 140}};
    const double bp[1][8] = {{240, 50, 160, 70, 100, 120, 40, 150}};
    const double ast[5] = {0, 1, 1, .65, 3};
    const double bst[5] = {1, 0, .5, .65, 2.5};
    const double narrow[5] = {0, 1, 1, .65, 1.5};

    CHECK(update_overlay(a, parent, 1, ac, 1, ap, ast, false) == UpdateChanged);
    CHECK(update_overlay(b, parent, 1, bc, 1, bp, bst, false) == UpdateChanged);
    CHECK(a->overlay != b->overlay && parent.sublayers.count == 3);
    CHECK(a->overlay.superlayer == parent && b->overlay.superlayer == parent);
    CHECK(a->overlay.masksToBounds && b->overlay.masksToBounds);
    CHECK(CGRectEqualToRect(a->overlay.frame,
          CGRectMake(21, flipped ? 37 : 117, 350, 480)));
    CHECK(CGRectEqualToRect(b->overlay.frame,
          CGRectMake(411, flipped ? 47 : 107, 350, 480)));
    CHECK(!CGRectIntersectsRect(a->overlay.frame, b->overlay.frame));
    CAShapeLayer *as = shape_of(a), *bs = shape_of(b);
    CHECK(as != bs && as.path && bs.path);
    CHECK(as.lineWidth == 3 && bs.lineWidth == 2.5);
    CHECK(CGRectEqualToRect(as.frame, a->overlay.bounds));
    CHECK(CGRectEqualToRect(bs.frame, b->overlay.bounds));

    CALayer *original_b = b->overlay;
    CGPathRef original_path = CGPathCreateCopy(bs.path);
    CHECK(original_path);
    CHECK(update_overlay(a, parent, 1, ac, 1, ap, ast, false) == UpdateUnchanged);
    CHECK(update_overlay(b, parent, 1, bc, 1, bp, bst, false) == UpdateUnchanged);
    CHECK(update_overlay(a, parent, 1, ac, 1, ap, narrow, false) == UpdateChanged);
    CHECK(shape_of(a).lineWidth == 1.5 && bs.lineWidth == 2.5);
    CHECK(b->overlay == original_b && CGPathEqualToPath(bs.path, original_path));
    CHECK(update_overlay(b, parent, 1, bc, 1, bp, bst, false) == UpdateUnchanged);

    /* Exercise the same expanded clip used for spanning connections,
       then shrink it to its original window. The independent layer's
       path, scale and clip remain unchanged through both updates. */
    const double span_clip[4] = {10, 20, 740, 480};
    const double span_path[1][8] = {{20, 30, 200, 20, 510, 110, 600, 140}};
    CHECK(update_overlay(a, parent, 2, span_clip, 1, span_path, ast, false) == UpdateChanged);
    CHECK(CGRectEqualToRect(a->overlay.frame,
          CGRectMake(21, flipped ? 37 : 117, 740, 480)));
    CHECK(a->overlay.masksToBounds && a->overlay.contentsScale == 2);
    CHECK(CGPathGetBoundingBox(shape_of(a).path).size.width > 350);
    CHECK(b->overlay == original_b && CGPathEqualToPath(bs.path, original_path));
    CHECK(update_overlay(a, parent, 1, ac, 1, ap, narrow, false) == UpdateChanged);
    CHECK(CGRectEqualToRect(a->overlay.frame,
          CGRectMake(21, flipped ? 37 : 117, 350, 480)));
    CHECK(b->overlay == original_b && CGPathEqualToPath(bs.path, original_path));

    /* Simulate a backing-scale change and parent layer replacement. */
    CHECK(update_overlay(a, parent, 2, ac, 1, ap, narrow, false) == UpdateChanged);
    CHECK(a->overlay.contentsScale == 2 && shape_of(a).contentsScale == 2);
    CHECK(b->overlay.contentsScale == 1 && bs.contentsScale == 1);
    CHECK(update_overlay(a, replacement, 2, ac, 1, ap, ast, false) == UpdateChanged);
    CHECK(a->overlay.superlayer == replacement);
    CHECK(parent.sublayers.count == 2 && unrelated.superlayer == parent);
    CHECK(b->overlay == original_b && b->overlay.superlayer == parent);
    CHECK(CGPathEqualToPath(bs.path, original_path));

    /* Independently recover from a detached layer and hide/clear. */
    [a->overlay removeFromSuperlayer];
    CHECK(update_overlay(a, parent, 1, ac, 1, ap, ast, false) == UpdateChanged);
    CHECK(parent.sublayers.count == 3);
    hide_overlay(a);
    CHECK(!a->overlay && a->last_n == -1 && parent.sublayers.count == 2);
    CHECK(b->overlay == original_b && CGPathEqualToPath(bs.path, original_path));
    CHECK(update_overlay(b, parent, 1, bc, 1, bp, bst, false) == UpdateUnchanged);
    hide_overlay(a);
    hide_overlay(b);
    CHECK(parent.sublayers.count == 1 && unrelated.superlayer == parent);
    CGPathRelease(original_path);
}

/* Model the host's outer-pool rotation without starting a WindowServer
 * session. These are Clang's ARC pool runtime entry points, used ONLY by
 * this standalone test harness to represent an independently managed
 * host pool. The production module does not call them.
 *
 * The old module_state kept its own nested pool open across env->funcall.
 * Rotating the host pool during that callback invalidates the nested
 * token. The corrected module must survive repeated rotations and
 * return its complete scalar snapshot on every call. */
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *pool);
static void *host_pool;
static void *mock_handle;
static int mock_token;
static unsigned pool_rotations, float_count, integer_count, list_count;

static void rotate_host_pool(void)
{
    objc_autoreleasePoolPop(host_pool);
    host_pool = objc_autoreleasePoolPush();
    ++pool_rotations;
}

static enum emacs_funcall_exit mock_pending(emacs_env *env)
{
    (void)env;
    return emacs_funcall_exit_return;
}

static void (*mock_finalizer(emacs_env *env, emacs_value value))(void *)
{
    (void)env;
    CHECK(value == (emacs_value)&mock_token);
    return finalize_surface;
}

static void *mock_user_ptr(emacs_env *env, emacs_value value)
{
    (void)env;
    CHECK(value == (emacs_value)&mock_token);
    return mock_handle;
}

static emacs_value mock_intern(emacs_env *env, const char *name)
{
    (void)env;
    CHECK(name && *name);
    return (emacs_value)&mock_token;
}

static emacs_value mock_float(emacs_env *env, double value)
{
    (void)env;
    CHECK(value == 0); // The fixture handle is deliberately unbound.
    ++float_count;
    // Allocation can be an event/GC boundary too.
    if (float_count == 1) rotate_host_pool();
    return (emacs_value)&mock_token;
}

static emacs_value mock_integer(emacs_env *env, intmax_t value)
{
    (void)env;
    CHECK(value == 0);
    ++integer_count;
    return (emacs_value)&mock_token;
}

static emacs_value mock_list(emacs_env *env, emacs_value fn,
                             ptrdiff_t nargs, emacs_value *args)
{
    (void)env;
    CHECK(fn == (emacs_value)&mock_token);
    CHECK(nargs == 30);
    for (ptrdiff_t i = 0; i < nargs; ++i)
        CHECK(args[i] == (emacs_value)&mock_token);
    ++list_count;
    rotate_host_pool();
    return (emacs_value)&mock_token;
}

static void check_host_pool_rotation(void)
{
    // No lexically nested pool encloses this function. The fake host
    // owns the sole pool token and replaces it during the module call.
    host_pool = objc_autoreleasePoolPush();
    mock_handle = (__bridge_retained void *)[[QuiverSurface alloc] init];
    emacs_env env = {
        .size = sizeof(env),
        .non_local_exit_check = mock_pending,
        .get_user_finalizer = mock_finalizer,
        .get_user_ptr = mock_user_ptr,
        .intern = mock_intern,
        .make_float = mock_float,
        .make_integer = mock_integer,
        .funcall = mock_list
    };
    emacs_value args[] = {(emacs_value)&mock_token};
    for (unsigned i = 0; i < 128; ++i) {
        float_count = integer_count = list_count = 0;
        CHECK(module_state(&env, 1, args, NULL) == args[0]);
        CHECK(float_count == 11 && integer_count == 1 && list_count == 1);
    }
    CHECK(pool_rotations == 256);
    finalize_surface(mock_handle);
    mock_handle = NULL;
    objc_autoreleasePoolPop(host_pool);
    host_pool = NULL;
    puts("NS module state survived 256 independent host autorelease-pool rotations");
}

int main(void)
{
    @autoreleasepool {
        CHECK([NSThread isMainThread]);
        check_pair(false);
        check_pair(true);
        /* The native handle must never retain the editor's NSView. */
        QuiverSurface *s = [[QuiverSurface alloc] init];
        @autoreleasepool {
            __attribute__((objc_precise_lifetime)) NSView *v =
                [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 200, 200)];
            s->view = v;
            CHECK(s->view != nil);
        }
        CHECK(s->view == nil);
        puts("NS CoreAnimation independent layer trees, clipping, cache, scale, replacement and cleanup passed");
    }
    check_host_pool_rotation();
    return 0;
}
