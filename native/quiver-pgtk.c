/* SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (C) 2026 Julian Herrera
 * Assisted-by: ChatGPT:GPT-6.2
 *
 * Native PGTK renderer for Wayland. Paint after Emacs's own
 * GTK draw handler, not into its backing store. No additional widget,
 * native window, event handler, private Emacs symbol or Wayland proxy.
 */
#include <emacs-module.h>
#include <gtk/gtk.h>
#include <gdk/gdkwayland.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

int plugin_is_GPL_compatible;

#define MAX_CURVES 100

static GtkWidget *widget;
static GThread *owner_thread;
static gulong draw_handler, resize_handler, unmap_handler, destroy_handler, scale_handler;
static double clip[4], curves[MAX_CURVES][8], style[5];
static ptrdiff_t count;
static bool active, flip_y;
static int bound_width, bound_height, bound_scale;
static intmax_t paints, callbacks, geometry_generation;

static bool pending(emacs_env *env)
{
    return env->non_local_exit_check(env) != emacs_funcall_exit_return;
}

static emacs_value fail(emacs_env *env, const char *message)
{
    if (!pending(env)) {
        emacs_value item = env->make_string(env, message, strlen(message));
        emacs_value list = env->funcall(env, env->intern(env,"list"), 1, &item);
        if (!pending(env))
            env->non_local_exit_signal(env, env->intern(env,"error"), list);
    }
    return (emacs_value)NULL;
}

static bool same_thread(void)
{
    return !owner_thread || owner_thread == g_thread_self();
}

static bool read_vector(emacs_env *env, emacs_value value, ptrdiff_t size, double *out)
{
    ptrdiff_t n = env->vec_size(env, value);
    if (pending(env) || n != size) return false;
    for (ptrdiff_t i = 0; i < n; ++i) {
        emacs_value v = env->vec_get(env,value,i);
        if (pending(env)) return false;
        out[i] = env->extract_float(env,v);
        if (pending(env) || !isfinite(out[i])) return false;
    }
    return true;
}

static char *read_title(emacs_env *env, emacs_value value)
{
    ptrdiff_t n = 0;
    if (!env->copy_string_contents(env,value,NULL,&n) || n < 2 || n > 4096)
        return NULL;
    char *s = malloc((size_t)n);
    if (!s) return NULL;
    if (!env->copy_string_contents(env,value,s,&n)) { free(s); return NULL; }
    return s;
}

typedef struct { GtkWidget *found; unsigned matches; } Search;

static void collect(GtkWidget *w, gpointer data)
{
    Search *s = data;
    /* Runtime GType name only; do not cast to EmacsFixed or inspect
       its private layout. A new widget implementation fails closed. */
    if (strcmp(G_OBJECT_TYPE_NAME(w),"EmacsFixed") == 0) {
        ++s->matches;
        s->found = w;
    }
    if (GTK_IS_CONTAINER(w))
        gtk_container_foreach(GTK_CONTAINER(w),collect,data);
}

static GtkWidget *find_widget(const char *title)
{
    Search s = {0};
    GList *list = gtk_window_list_toplevels();
    for (GList *it = list; it; it = it->next) {
        GtkWindow *window = GTK_WINDOW(it->data);
        if (g_strcmp0(gtk_window_get_title(window),title)==0 &&
            gtk_widget_get_mapped(GTK_WIDGET(window)))
            collect(GTK_WIDGET(window),&s);
    }
    g_list_free(list);
    if (s.matches != 1 || !gtk_widget_get_mapped(s.found) ||
        !gtk_widget_get_realized(s.found) || !gtk_widget_get_has_window(s.found) ||
        !GDK_IS_WAYLAND_DISPLAY(gtk_widget_get_display(s.found)))
        return NULL;
    return s.found;
}

static void add_curve(cairo_t *cr, const double *p)
{
    double a[8];
    memcpy(a,p,sizeof(a));
    if (flip_y)
        for (int i=1;i<8;i+=2) a[i]=clip[3]-a[i];
    cairo_move_to(cr,a[0],a[1]);
    cairo_curve_to(cr,a[2],a[3],a[4],a[5],a[6],a[7]);
    double dx=a[6]-a[4],dy=a[7]-a[5];
    double length=hypot(dx,dy),chord=hypot(a[6]-a[0],a[7]-a[1]);
    double back=fmin(fmax(5.,fmin(12.,4.5*style[4])),fmin(.8*length,.55*chord));
    if (back < 2.) return;
    dx/=length;dy/=length;
    double spread=.45*back;
    cairo_move_to(cr,a[6]-back*dx-spread*dy,a[7]-back*dy+spread*dx);
    cairo_line_to(cr,a[6],a[7]);
    cairo_line_to(cr,a[6]-back*dx+spread*dy,a[7]-back*dy-spread*dx);
}

static gboolean draw_after(GtkWidget *w, cairo_t *cr, gpointer unused)
{
    (void)unused;
    ++callbacks;
    if (!active || widget != w || !gtk_widget_get_mapped(w) ||
        !gtk_cairo_should_draw_window(cr,gtk_widget_get_window(w)))
        return FALSE;
    if (gtk_widget_get_allocated_width(w)!=bound_width ||
        gtk_widget_get_allocated_height(w)!=bound_height ||
        gtk_widget_get_scale_factor(w)!=bound_scale) {
        active=false;
        ++geometry_generation;
        return FALSE;
    }
    cairo_save(cr);
    cairo_rectangle(cr,clip[0],clip[1],clip[2],clip[3]);
    cairo_clip(cr);
    cairo_translate(cr,clip[0],clip[1]);
    cairo_set_operator(cr,CAIRO_OPERATOR_OVER);
    cairo_set_source_rgba(cr,style[0],style[1],style[2],style[3]);
    cairo_set_line_width(cr,style[4]);
    cairo_set_line_cap(cr,CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr,CAIRO_LINE_JOIN_ROUND);
    for (ptrdiff_t i=0;i<count;++i) add_curve(cr,curves[i]);
    cairo_stroke(cr);
    cairo_restore(cr);
    ++paints;
    return FALSE;
}

static void invalidate(GtkWidget *w)
{
    if (active) {
        active=false;
        if (gtk_widget_get_mapped(w)) gtk_widget_queue_draw(w);
    }
}

/* Geometry changes are asynchronous relative to Lisp.  Preserve a
   generation even if the widget changes and changes back between
   samples.  Never invoke Lisp from a GTK signal callback. */
static void invalidate_geometry(GtkWidget *w)
{
    ++geometry_generation;
    invalidate(w);
}

static void on_resize(GtkWidget *w,GtkAllocation *allocation,gpointer unused)
{
    (void)unused;
    if (active && (allocation->width!=bound_width || allocation->height!=bound_height))
        invalidate_geometry(w);
}

static void on_scale(GtkWidget *w,GParamSpec *property,gpointer unused)
{
    (void)property;(void)unused;
    if (active && gtk_widget_get_scale_factor(w)!=bound_scale)
        invalidate_geometry(w);
}

static void on_unmap(GtkWidget *w,gpointer unused)
{
    (void)unused;
    if (active) invalidate_geometry(w);
}

static void detach(void)
{
    GtkWidget *w=widget;
    active=false;
    count=0;
    if (!w) return;
    /* Disconnect first. Queued GTK repaints see no overlay. */
    g_signal_handler_disconnect(w,draw_handler);
    g_signal_handler_disconnect(w,resize_handler);
    g_signal_handler_disconnect(w,unmap_handler);
    g_signal_handler_disconnect(w,destroy_handler);
    g_signal_handler_disconnect(w,scale_handler);
    g_object_remove_weak_pointer(G_OBJECT(w),(gpointer*)&widget);
    widget=NULL;
    draw_handler=resize_handler=unmap_handler=destroy_handler=scale_handler=0;
    if (!gtk_widget_in_destruction(w) && gtk_widget_get_mapped(w))
        gtk_widget_queue_draw(w);
}

static void on_destroy(GtkWidget *w,gpointer unused)
{
    (void)unused;
    if (widget==w) detach();
}

static emacs_value bind_widget(emacs_env *env,ptrdiff_t n,emacs_value *args,void *data)
{
    (void)n;(void)data;
    if (!same_thread()) return fail(env,"Quiver PGTK: wrong GTK thread");
    char *title=read_title(env,args[0]);
    if (!title) return fail(env,"Quiver PGTK: invalid frame title");
    GtkWidget *found=find_widget(title);
    free(title);
    if (!found) return fail(env,"Quiver PGTK: no unique mapped Wayland EmacsFixed");
    detach();
    owner_thread=g_thread_self();
    widget=found;
    g_object_add_weak_pointer(G_OBJECT(widget),(gpointer*)&widget);
    draw_handler=g_signal_connect_after(widget,"draw",G_CALLBACK(draw_after),NULL);
    resize_handler=g_signal_connect_after(widget,"size-allocate",G_CALLBACK(on_resize),NULL);
    unmap_handler=g_signal_connect(widget,"unmap",G_CALLBACK(on_unmap),NULL);
    destroy_handler=g_signal_connect(widget,"destroy",G_CALLBACK(on_destroy),NULL);
    scale_handler=g_signal_connect_after(widget,"notify::scale-factor",G_CALLBACK(on_scale),NULL);
    paints=callbacks=geometry_generation=0;
    return env->intern(env,"t");
}

static emacs_value update(emacs_env *env,ptrdiff_t n,emacs_value *args,void *data)
{
    (void)n;(void)data;
    if (!same_thread() || !widget) return fail(env,"Quiver PGTK: no bound widget");
    double new_clip[4],new_style[5],new_curves[MAX_CURVES][8];
    if (!read_vector(env,args[0],4,new_clip) ||
        !read_vector(env,args[2],5,new_style))
        return fail(env,"Quiver PGTK: invalid geometry");
    int w=gtk_widget_get_allocated_width(widget);
    int h=gtk_widget_get_allocated_height(widget);
    int scale=gtk_widget_get_scale_factor(widget);
    if (new_clip[0]<0 || new_clip[1]<0 ||
        new_clip[2]<=0 || new_clip[3]<=0 ||
        new_clip[0]+new_clip[2]>w || new_clip[1]+new_clip[3]>h)
        return fail(env,"Quiver PGTK: clip outside widget");
    for (int i=0;i<5;++i)
        if (new_style[i]<0 || new_style[i]>(i==4?20:1))
            return fail(env,"Quiver PGTK: invalid style");
    ptrdiff_t nc=env->vec_size(env,args[1]);
    if (pending(env) || nc<0 || nc>MAX_CURVES || new_style[4]<=0)
        return fail(env,"Quiver PGTK: invalid curves");
    for (ptrdiff_t i=0;i<nc;++i) {
        emacs_value value=env->vec_get(env,args[1],i);
        if (pending(env) || !read_vector(env,value,8,new_curves[i]))
            return fail(env,"Quiver PGTK: invalid cubic");
        for (int j=0;j<8;++j)
            if (fabs(new_curves[i][j])>32768)
                return fail(env,"Quiver PGTK: coordinate out of bounds");
    }
    bool flip=env->is_not_nil(env,args[3]);
    if (pending(env)) return (emacs_value)NULL;
    if (!nc || new_style[3]==0 || !gtk_widget_get_mapped(widget)) {
        invalidate(widget);
        return env->intern(env,"t");
    }
    if (active && count==nc && flip_y==flip && bound_width==w &&
        bound_height==h && bound_scale==scale &&
        memcmp(clip,new_clip,sizeof(clip))==0 &&
        memcmp(style,new_style,sizeof(style))==0 &&
        memcmp(curves,new_curves,(size_t)nc*sizeof(curves[0]))==0)
        return env->intern(env,":unchanged");
    memcpy(clip,new_clip,sizeof(clip));
    memcpy(style,new_style,sizeof(style));
    memcpy(curves,new_curves,(size_t)nc*sizeof(curves[0]));
    count=nc;flip_y=flip;bound_width=w;bound_height=h;bound_scale=scale;
    active=true;
    /* Use the normal GTK invalidation path. Never drive the main loop
       synchronously or draw directly into the GdkWindow from Lisp. */
    gtk_widget_queue_draw(widget);
    return env->intern(env,"t");
}

static emacs_value hide(emacs_env *env,ptrdiff_t n,emacs_value *args,void *data)
{
    (void)n;(void)args;(void)data;
    if (!same_thread()) return fail(env,"Quiver PGTK: wrong GTK thread");
    if (widget) invalidate(widget);
    return env->intern(env,"t");
}

static emacs_value clear(emacs_env *env,ptrdiff_t n,emacs_value *args,void *data)
{
    (void)n;(void)args;(void)data;
    if (!same_thread()) return fail(env,"Quiver PGTK: wrong GTK thread");
    detach();
    return env->intern(env,"t");
}

static emacs_value inspect(emacs_env *env,ptrdiff_t n,emacs_value *args,void *data)
{
    (void)n;(void)args;(void)data;
    if (!same_thread()) return fail(env,"Quiver PGTK: wrong GTK thread");
    int x=0,y=0,w=0,h=0,tw=0,th=0,scale=0;
    bool translated=false;
    if (widget) {
        GtkWidget *top=gtk_widget_get_toplevel(widget);
        translated=gtk_widget_translate_coordinates(widget,top,0,0,&x,&y);
        w=gtk_widget_get_allocated_width(widget);
        h=gtk_widget_get_allocated_height(widget);
        tw=gtk_widget_get_allocated_width(top);
        th=gtk_widget_get_allocated_height(top);
        scale=gtk_widget_get_scale_factor(widget);
    }
    emacs_value info[]={
        env->intern(env,":bound"),env->intern(env,widget?"t":"nil"),
        env->intern(env,":active"),env->intern(env,active&&widget?"t":"nil"),
        env->intern(env,":mapped"),env->intern(env,widget&&gtk_widget_get_mapped(widget)?"t":"nil"),
        env->intern(env,":geometry-generation"),env->make_integer(env,geometry_generation),
        env->intern(env,":wayland"),env->intern(env,widget?"t":"nil"),
        env->intern(env,":translated"),env->intern(env,translated?"t":"nil"),
        env->intern(env,":origin-x"),env->make_integer(env,x),
        env->intern(env,":origin-y"),env->make_integer(env,y),
        env->intern(env,":width"),env->make_integer(env,w),
        env->intern(env,":height"),env->make_integer(env,h),
        env->intern(env,":top-width"),env->make_integer(env,tw),
        env->intern(env,":top-height"),env->make_integer(env,th),
        env->intern(env,":scale"),env->make_integer(env,scale),
        env->intern(env,":paints"),env->make_integer(env,paints),
        env->intern(env,":callbacks"),env->make_integer(env,callbacks)
    };
    return env->funcall(env,env->intern(env,"list"),sizeof(info)/sizeof(info[0]),info);
}

static void reg(emacs_env *env,const char *name,ptrdiff_t arity,
                emacs_value (*fn)(emacs_env*,ptrdiff_t,emacs_value*,void*))
{
    if (pending(env)) return;
    emacs_value args[]={env->intern(env,name),
        env->make_function(env,arity,arity,fn,"Native Wayland PGTK renderer operation.",NULL)};
    env->funcall(env,env->intern(env,"fset"),2,args);
}

int emacs_module_init(struct emacs_runtime *runtime)
{
    if (runtime->size<(ptrdiff_t)sizeof(*runtime)) return 1;
    emacs_env *env=runtime->get_environment(runtime);
    if (env->size<(ptrdiff_t)sizeof(*env)) return 2;
    /* Loading the module does not initialize GTK or discover a display. */
    reg(env,"quiver-pgtk-bind",1,bind_widget);
    reg(env,"quiver-pgtk-update",4,update);
    reg(env,"quiver-pgtk-hide",0,hide);
    reg(env,"quiver-pgtk-clear",0,clear);
    reg(env,"quiver-pgtk-inspect",0,inspect);
    if (pending(env)) return 3;
    emacs_value feature=env->intern(env,"quiver-pgtk-native");
    env->funcall(env,env->intern(env,"provide"),1,&feature);
    return pending(env)?3:0;
}
