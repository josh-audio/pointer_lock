#include "include/pointer_lock/pointer_lock_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <gdk/gdkwayland.h>
#include <gtk/gtk.h>
#include <wayland-client.h>

#include <algorithm>
#include <cstring>
#include <string>

#include "pointer-constraints-unstable-v1-client-protocol.h"
#include "pointer_lock_plugin_private.h"
#include "relative-pointer-unstable-v1-client-protocol.h"

#define POINTER_LOCK_PLUGIN(obj) \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), pointer_lock_plugin_get_type(), \
                              PointerLockPlugin))

class LinuxPointerLockSession;

struct _PointerLockPlugin
{
    GObject parent_instance;
    FlPluginRegistrar* registrar;
    GdkPoint initial_pointer_pos;
    bool cursor_visible;
    bool has_saved_cursor;
    GdkCursor* saved_cursor;
    FlEventChannel* session_event_channel;
    LinuxPointerLockSession* session;
};

// Reusable functions

GdkWindow* get_gdk_window(FlPluginRegistrar* registrar)
{
    FlView* fl_view = fl_plugin_registrar_get_view(registrar);
    if (!fl_view)
    {
        return nullptr;
    }
    return gtk_widget_get_window(GTK_WIDGET(fl_view));
}

FlMethodResponse* success_response()
{
    g_autoptr(FlValue) result = fl_value_new_null();
    return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

FlValue* point_value(const double x, const double y)
{
    double values[2] = {x, y};
    return fl_value_new_float_list(values, 2);
}

FlMethodResponse* point_response(const double x, const double y)
{
    g_autoptr(FlValue) result = point_value(x, y);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

FlMethodResponse* bool_response(const bool value)
{
    g_autoptr(FlValue) result = fl_value_new_bool(value);
    return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

static FlMethodResponse* error_response(const char* code)
{
    return FL_METHOD_RESPONSE(
        fl_method_error_response_new(code, nullptr, nullptr));
}

FlMethodResponse* no_window_error_response()
{
    return error_response("No window");
}

FlMethodResponse* no_pointer_error_response()
{
    return error_response("No pointer");
}

GdkPoint get_pointer_position_on_screen(GdkDisplay* gdk_display)
{
    GdkSeat* gdk_seat = gdk_display_get_default_seat(gdk_display);
    GdkDevice* gdk_pointer = gdk_seat_get_pointer(gdk_seat);
    if (!gdk_pointer)
    {
        return {0, 0};
    }
    int x, y;
    gdk_device_get_position(gdk_pointer, nullptr, &x, &y);
    return {x, y};
}

bool is_wayland_backend(PointerLockPlugin* plugin)
{
    GdkWindow* gdk_window = get_gdk_window(plugin->registrar);
    if (!gdk_window)
    {
        return false;
    }

    GdkDisplay* gdk_display = gdk_window_get_display(gdk_window);
    return GDK_IS_WAYLAND_DISPLAY(gdk_display);
}

GtkWidget* get_flutter_event_widget(GtkWidget* fl_view)
{
    if (!GTK_IS_CONTAINER(fl_view))
    {
        return fl_view;
    }

    GList* children = gtk_container_get_children(GTK_CONTAINER(fl_view));
    GtkWidget* event_widget = children
        ? GTK_WIDGET(children->data)
        : fl_view;
    g_list_free(children);
    return event_widget;
}

// End reusable functions

static void end_active_session(
    PointerLockPlugin* plugin,
    bool send_end_of_stream = false);

class LinuxPointerLockSession
{
public:
    virtual ~LinuxPointerLockSession() = default;
    virtual void send_end_of_stream() {}
};

class WaylandPointerLockSession final : public LinuxPointerLockSession
{
public:
    static WaylandPointerLockSession* create(
        PointerLockPlugin* plugin,
        FlEventChannel* event_channel,
        const bool unlock_on_pointer_up,
        std::string* error_message)
    {
        auto* session = new WaylandPointerLockSession(
            plugin, event_channel, unlock_on_pointer_up);
        if (!session->initialize(error_message))
        {
            delete session;
            return nullptr;
        }
        return session;
    }

    ~WaylandPointerLockSession() override
    {
        cleanup();
    }

    void send_end_of_stream() override
    {
        if (ended_)
        {
            return;
        }

        ended_ = true;
        g_autoptr(GError) error = nullptr;
        if (!fl_event_channel_send_end_of_stream(
                event_channel_, nullptr, &error))
        {
            g_warning(
                "Failed to end pointer lock event stream: %s",
                error->message);
        }
    }

private:
    struct WaylandGlobals
    {
        zwp_relative_pointer_manager_v1* relative_pointer_manager = nullptr;
        zwp_pointer_constraints_v1* pointer_constraints = nullptr;
    };

    PointerLockPlugin* plugin_;
    FlEventChannel* event_channel_;
    bool unlock_on_pointer_up_;
    bool ended_ = false;
    GtkWidget* fl_view_ = nullptr;
    GtkWidget* event_widget_ = nullptr;
    gulong event_handler_id_ = 0;
    wl_display* wl_display_ = nullptr;
    wl_registry* registry_ = nullptr;
    zwp_relative_pointer_manager_v1* relative_pointer_manager_ = nullptr;
    zwp_relative_pointer_v1* relative_pointer_ = nullptr;
    zwp_pointer_constraints_v1* pointer_constraints_ = nullptr;
    zwp_locked_pointer_v1* locked_pointer_ = nullptr;

    WaylandPointerLockSession(
        PointerLockPlugin* plugin,
        FlEventChannel* event_channel,
        const bool unlock_on_pointer_up)
        : plugin_(plugin),
          event_channel_(event_channel),
          unlock_on_pointer_up_(unlock_on_pointer_up)
    {
    }

    bool initialize(std::string* error_message)
    {
        fl_view_ = GTK_WIDGET(fl_plugin_registrar_get_view(plugin_->registrar));
        event_widget_ = fl_view_ ? get_flutter_event_widget(fl_view_) : nullptr;
        if (event_widget_)
        {
            g_object_ref(event_widget_);
        }
        GdkWindow* gdk_window = get_gdk_window(plugin_->registrar);
        if (!fl_view_ || !event_widget_ || !gdk_window)
        {
            *error_message = "No Flutter view is available for pointer lock.";
            return false;
        }

        GdkDisplay* gdk_display = gdk_window_get_display(gdk_window);
        if (!GDK_IS_WAYLAND_DISPLAY(gdk_display))
        {
            *error_message = "The active GTK backend is not Wayland.";
            return false;
        }

        wl_display_ = gdk_wayland_display_get_wl_display(gdk_display);
        wl_surface* wl_surface = gdk_wayland_window_get_wl_surface(gdk_window);
        GdkSeat* gdk_seat = gdk_display_get_default_seat(gdk_display);
        GdkDevice* gdk_pointer = gdk_seat_get_pointer(gdk_seat);
        if (!gdk_pointer)
        {
            *error_message = "Could not get a Wayland pointer device.";
            return false;
        }
        wl_pointer* wl_pointer = gdk_wayland_device_get_wl_pointer(gdk_pointer);

        if (!wl_display_ || !wl_surface || !wl_pointer)
        {
            *error_message =
                "Could not get Wayland display, surface, or pointer.";
            return false;
        }

        if (!bind_globals(error_message))
        {
            return false;
        }

        relative_pointer_ =
            zwp_relative_pointer_manager_v1_get_relative_pointer(
                relative_pointer_manager_, wl_pointer);
        if (!relative_pointer_)
        {
            *error_message = "Could not create a Wayland relative pointer.";
            return false;
        }
        zwp_relative_pointer_v1_add_listener(
            relative_pointer_, &relative_pointer_listener, this);

        locked_pointer_ = zwp_pointer_constraints_v1_lock_pointer(
            pointer_constraints_,
            wl_surface,
            wl_pointer,
            nullptr,
            ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);
        if (!locked_pointer_)
        {
            *error_message = "Could not request a Wayland pointer lock.";
            return false;
        }
        zwp_locked_pointer_v1_add_listener(
            locked_pointer_, &locked_pointer_listener, this);
        set_cursor_position_hint(gdk_window, gdk_pointer);
        wl_surface_commit(wl_surface);
        wl_display_flush(wl_display_);

        if (unlock_on_pointer_up_)
        {
            gtk_widget_add_events(event_widget_, GDK_BUTTON_RELEASE_MASK);
            event_handler_id_ = g_signal_connect(
                event_widget_,
                "event",
                G_CALLBACK(event_cb),
                this);
        }

        return true;
    }

    bool bind_globals(std::string* error_message)
    {
        WaylandGlobals globals;
        registry_ = wl_display_get_registry(wl_display_);
        if (!registry_)
        {
            *error_message = "Could not create a Wayland registry.";
            return false;
        }

        static const wl_registry_listener registry_listener = {
            registry_global_cb,
            registry_global_remove_cb,
        };
        wl_registry_add_listener(registry_, &registry_listener, &globals);

        if (wl_display_roundtrip(wl_display_) < 0)
        {
            *error_message = "Could not query Wayland globals.";
            return false;
        }

        relative_pointer_manager_ = globals.relative_pointer_manager;
        pointer_constraints_ = globals.pointer_constraints;

        if (!relative_pointer_manager_ || !pointer_constraints_)
        {
            *error_message =
                "The compositor does not support the required Wayland "
                "relative-pointer and pointer-constraints protocols.";
            return false;
        }

        return true;
    }

    void set_cursor_position_hint(GdkWindow* gdk_window, GdkDevice* gdk_pointer)
    {
        gdouble x = 0;
        gdouble y = 0;
        gdk_window_get_device_position_double(
            gdk_window, gdk_pointer, &x, &y, nullptr);
        zwp_locked_pointer_v1_set_cursor_position_hint(
            locked_pointer_, wl_fixed_from_double(x), wl_fixed_from_double(y));
    }

    void send_delta(const double dx, const double dy)
    {
        if (ended_)
        {
            return;
        }

        g_autoptr(FlValue) event = point_value(dx, dy);
        g_autoptr(GError) error = nullptr;
        if (!fl_event_channel_send(event_channel_, event, nullptr, &error))
        {
            g_warning("Failed to send pointer lock event: %s", error->message);
        }
    }

    void cleanup()
    {
        if (event_handler_id_ != 0 && event_widget_)
        {
            g_signal_handler_disconnect(event_widget_, event_handler_id_);
            event_handler_id_ = 0;
        }
        g_clear_object(&event_widget_);

        if (locked_pointer_)
        {
            zwp_locked_pointer_v1_destroy(locked_pointer_);
            locked_pointer_ = nullptr;
        }
        if (relative_pointer_)
        {
            zwp_relative_pointer_v1_destroy(relative_pointer_);
            relative_pointer_ = nullptr;
        }
        if (pointer_constraints_)
        {
            zwp_pointer_constraints_v1_destroy(pointer_constraints_);
            pointer_constraints_ = nullptr;
        }
        if (relative_pointer_manager_)
        {
            zwp_relative_pointer_manager_v1_destroy(relative_pointer_manager_);
            relative_pointer_manager_ = nullptr;
        }
        if (registry_)
        {
            wl_registry_destroy(registry_);
            registry_ = nullptr;
        }
        if (wl_display_)
        {
            wl_display_flush(wl_display_);
        }
    }

    static void registry_global_cb(
        void* data,
        wl_registry* registry,
        const uint32_t name,
        const char* interface,
        const uint32_t version)
    {
        auto* globals = static_cast<WaylandGlobals*>(data);
        if (strcmp(interface, zwp_relative_pointer_manager_v1_interface.name) ==
            0)
        {
            globals->relative_pointer_manager =
                static_cast<zwp_relative_pointer_manager_v1*>(
                    wl_registry_bind(
                        registry,
                        name,
                        &zwp_relative_pointer_manager_v1_interface,
                        std::min(version, 1u)));
        }
        else if (strcmp(interface, zwp_pointer_constraints_v1_interface.name) ==
                 0)
        {
            globals->pointer_constraints =
                static_cast<zwp_pointer_constraints_v1*>(
                    wl_registry_bind(
                        registry,
                        name,
                        &zwp_pointer_constraints_v1_interface,
                        std::min(version, 1u)));
        }
    }

    static void registry_global_remove_cb(
        void* data,
        wl_registry* registry,
        const uint32_t name)
    {
    }

    static void relative_motion_cb(
        void* data,
        zwp_relative_pointer_v1* relative_pointer,
        const uint32_t utime_hi,
        const uint32_t utime_lo,
        const wl_fixed_t dx,
        const wl_fixed_t dy,
        const wl_fixed_t dx_unaccel,
        const wl_fixed_t dy_unaccel)
    {
        auto* session = static_cast<WaylandPointerLockSession*>(data);
        session->send_delta(wl_fixed_to_double(dx), wl_fixed_to_double(dy));
    }

    static void locked_cb(
        void* data,
        zwp_locked_pointer_v1* locked_pointer)
    {
    }

    static void unlocked_cb(
        void* data,
        zwp_locked_pointer_v1* locked_pointer)
    {
        auto* session = static_cast<WaylandPointerLockSession*>(data);
        end_active_session(session->plugin_, true);
    }

    static gboolean event_cb(
        GtkWidget* widget,
        GdkEvent* event,
        gpointer data)
    {
        auto* session = static_cast<WaylandPointerLockSession*>(data);
        if (gdk_event_get_event_type(event) == GDK_BUTTON_RELEASE &&
            session->unlock_on_pointer_up_)
        {
            end_active_session(session->plugin_, true);
        }
        return FALSE;
    }

    static const zwp_relative_pointer_v1_listener relative_pointer_listener;
    static const zwp_locked_pointer_v1_listener locked_pointer_listener;
};

const zwp_relative_pointer_v1_listener
    WaylandPointerLockSession::relative_pointer_listener = {
        WaylandPointerLockSession::relative_motion_cb,
};

const zwp_locked_pointer_v1_listener
    WaylandPointerLockSession::locked_pointer_listener = {
        WaylandPointerLockSession::locked_cb,
        WaylandPointerLockSession::unlocked_cb,
};

static void end_active_session(
    PointerLockPlugin* plugin,
    const bool send_end_of_stream)
{
    LinuxPointerLockSession* session = plugin->session;
    if (!session)
    {
        return;
    }

    if (send_end_of_stream)
    {
        session->send_end_of_stream();
    }

    delete session;
    plugin->session = nullptr;
}

G_DEFINE_TYPE(PointerLockPlugin, pointer_lock_plugin, g_object_get_type())

// Called when a method call is received from Flutter.
static void pointer_lock_plugin_handle_method_call(
    PointerLockPlugin* self, FlMethodCall* method_call)
{
    g_autoptr(FlMethodResponse) response = nullptr;

    const gchar* method = fl_method_call_get_name(method_call);

    if (strcmp(method, "flutterRestart") == 0)
    {
        end_active_session(self);
        set_pointer_visible(self, true);
        set_pointer_locked(self, false);
        response = success_response();
    }
    else if (strcmp(method, "hidePointer") == 0)
    {
        response = set_pointer_visible(self, false);
    }
    else if (strcmp(method, "showPointer") == 0)
    {
        response = set_pointer_visible(self, true);
    }
    else if (strcmp(method, "lockPointer") == 0)
    {
        response = set_pointer_locked(self, true);
    }
    else if (strcmp(method, "unlockPointer") == 0)
    {
        response = set_pointer_locked(self, false);
    }
    else if (strcmp(method, "lastPointerDelta") == 0)
    {
        response = last_pointer_delta(self);
    }
    else if (strcmp(method, "pointerPositionOnScreen") == 0)
    {
        response = pointer_position_on_screen(self);
    }
    else if (strcmp(method, "linuxUseNativeSession") == 0)
    {
        response = bool_response(is_wayland_backend(self));
    }
    else
    {
        response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    }

    fl_method_call_respond(method_call, response, nullptr);
}

FlMethodResponse* pointer_position_on_screen(const PointerLockPlugin* plugin)
{
    GdkWindow* gdk_window = get_gdk_window(plugin->registrar);
    if (!gdk_window)
    {
        return no_window_error_response();
    }
    GdkDisplay* gdk_display = gdk_window_get_display(gdk_window);
    GdkPoint pos = get_pointer_position_on_screen(gdk_display);
    return point_response(pos.x, pos.y);
}

FlMethodResponse* last_pointer_delta(const PointerLockPlugin* plugin)
{
    GdkWindow* gdk_window = get_gdk_window(plugin->registrar);
    if (!gdk_window)
    {
        return no_window_error_response();
    }
    GdkDisplay* gdk_display = gdk_window_get_display(gdk_window);
    GdkPoint new_pointer_pos = get_pointer_position_on_screen(gdk_display);
    GdkScreen* gdk_screen = gdk_display_get_default_screen(gdk_display);
    GdkSeat* gdk_seat = gdk_display_get_default_seat(gdk_display);
    GdkDevice* gdk_pointer = gdk_seat_get_pointer(gdk_seat);
    int initial_x = plugin->initial_pointer_pos.x;
    int initial_y = plugin->initial_pointer_pos.y;
    gdk_device_warp(gdk_pointer, gdk_screen, initial_x, initial_y);
    return point_response(new_pointer_pos.x - initial_x,
                          new_pointer_pos.y - initial_y);
}

FlMethodResponse* set_pointer_visible(PointerLockPlugin* plugin, bool visible)
{
    GdkWindow* gdk_window = get_gdk_window(plugin->registrar);
    if (!gdk_window)
    {
        return no_window_error_response();
    }
    const bool was_visible = plugin->cursor_visible;
    plugin->cursor_visible = visible;
    if (visible)
    {
        gdk_window_set_cursor(
            gdk_window,
            plugin->has_saved_cursor ? plugin->saved_cursor : nullptr);
        plugin->has_saved_cursor = false;
        g_clear_object(&plugin->saved_cursor);
    }
    else
    {
        if (was_visible)
        {
            g_clear_object(&plugin->saved_cursor);
            plugin->saved_cursor = gdk_window_get_cursor(gdk_window);
            if (plugin->saved_cursor)
            {
                g_object_ref(plugin->saved_cursor);
            }
            plugin->has_saved_cursor = true;
        }

        GdkDisplay* gdk_display = gdk_window_get_display(gdk_window);
        GdkCursor* gdk_cursor =
            gdk_cursor_new_for_display(gdk_display, GDK_BLANK_CURSOR);
        gdk_window_set_cursor(gdk_window, gdk_cursor);
        g_object_unref(gdk_cursor);
    }
    return success_response();
}

FlMethodResponse* set_pointer_locked(PointerLockPlugin* plugin, bool locked)
{
    GdkWindow* gdk_window = get_gdk_window(plugin->registrar);
    if (!gdk_window)
    {
        return no_window_error_response();
    }
    GdkDisplay* gdk_display = gdk_window_get_display(gdk_window);
    if (locked)
    {
        plugin->initial_pointer_pos = get_pointer_position_on_screen(gdk_display);
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
        gdk_pointer_ungrab(GDK_CURRENT_TIME);
#pragma GCC diagnostic pop

        GdkCursor* gdk_cursor =
            gdk_cursor_new_for_display(gdk_display, GDK_BLANK_CURSOR);
        auto gdk_event_mask = static_cast<GdkEventMask>(
            GDK_POINTER_MOTION_MASK | GDK_BUTTON_PRESS_MASK |
            GDK_BUTTON_RELEASE_MASK | GDK_ENTER_NOTIFY_MASK |
            GDK_LEAVE_NOTIFY_MASK);
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
        GdkGrabStatus result = gdk_pointer_grab(
            gdk_window,
            TRUE,
            gdk_event_mask,
            gdk_window,
            gdk_cursor,
            GDK_CURRENT_TIME);
#pragma GCC diagnostic pop
        g_object_unref(gdk_cursor);
        if (result != GDK_GRAB_SUCCESS)
        {
            return error_response("gdk_pointer_grab failed");
        }
    }
    else
    {
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
        gdk_pointer_ungrab(GDK_CURRENT_TIME);
#pragma GCC diagnostic pop
    }
    return success_response();
}

static bool parse_unlock_on_pointer_up(FlValue* args)
{
    return args && fl_value_get_type(args) == FL_VALUE_TYPE_BOOL &&
        fl_value_get_bool(args);
}

static void send_stream_error(
    FlEventChannel* channel,
    const char* code,
    const std::string& message)
{
    g_autoptr(GError) error = nullptr;
    if (!fl_event_channel_send_error(
            channel, code, message.c_str(), nullptr, nullptr, &error))
    {
        g_warning(
            "Failed to send pointer lock stream error: %s",
            error ? error->message : "unknown error");
    }
    g_clear_error(&error);
    if (!fl_event_channel_send_end_of_stream(channel, nullptr, &error))
    {
        g_warning(
            "Failed to end pointer lock error stream: %s",
            error ? error->message : "unknown error");
    }
}

static FlMethodErrorResponse* session_listen_cb(
    FlEventChannel* channel,
    FlValue* args,
    gpointer user_data)
{
    auto* plugin = POINTER_LOCK_PLUGIN(user_data);
    end_active_session(plugin);

    const bool unlock_on_pointer_up = parse_unlock_on_pointer_up(args);
    std::string error_message;
    plugin->session = WaylandPointerLockSession::create(
        plugin, channel, unlock_on_pointer_up, &error_message);
    if (!plugin->session)
    {
        send_stream_error(
            channel,
            "unsupported_wayland_pointer_lock",
            error_message);
    }

    return nullptr;
}

static FlMethodErrorResponse* session_cancel_cb(
    FlEventChannel* channel,
    FlValue* args,
    gpointer user_data)
{
    auto* plugin = POINTER_LOCK_PLUGIN(user_data);
    end_active_session(plugin);
    return nullptr;
}

static void pointer_lock_plugin_dispose(GObject* object)
{
    auto* plugin = POINTER_LOCK_PLUGIN(object);
    end_active_session(plugin);
    g_clear_object(&plugin->saved_cursor);
    g_clear_object(&plugin->session_event_channel);
    g_clear_object(&plugin->registrar);
    G_OBJECT_CLASS(pointer_lock_plugin_parent_class)->dispose(object);
}

static void pointer_lock_plugin_class_init(PointerLockPluginClass* klass)
{
    G_OBJECT_CLASS(klass)->dispose = pointer_lock_plugin_dispose;
}

static void pointer_lock_plugin_init(PointerLockPlugin* self)
{
    self->cursor_visible = true;
    self->has_saved_cursor = false;
    self->saved_cursor = nullptr;
    self->initial_pointer_pos.x = 0;
    self->initial_pointer_pos.y = 0;
    self->session_event_channel = nullptr;
    self->session = nullptr;
}

static void method_call_cb(
    FlMethodChannel* channel,
    FlMethodCall* method_call,
    gpointer user_data)
{
    PointerLockPlugin* plugin = POINTER_LOCK_PLUGIN(user_data);
    pointer_lock_plugin_handle_method_call(plugin, method_call);
}

void pointer_lock_plugin_register_with_registrar(FlPluginRegistrar* registrar)
{
    PointerLockPlugin* plugin = POINTER_LOCK_PLUGIN(
        g_object_new(pointer_lock_plugin_get_type(), nullptr));
    plugin->registrar = FL_PLUGIN_REGISTRAR(g_object_ref(registrar));

    FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();

    g_autoptr(FlMethodChannel) method_channel =
        fl_method_channel_new(
            messenger,
            "pointer_lock",
            FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(
        method_channel,
        method_call_cb,
        g_object_ref(plugin),
        g_object_unref);

    plugin->session_event_channel =
        fl_event_channel_new(
            messenger,
            "pointer_lock_session",
            FL_METHOD_CODEC(codec));
    fl_event_channel_set_stream_handlers(
        plugin->session_event_channel,
        session_listen_cb,
        session_cancel_cb,
        plugin,
        nullptr);

    g_object_unref(plugin);
}
