#include "include/dovo_platform/dovo_platform_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

struct _DovoPlatformPlugin {
  GObject parent_instance;
  FlPluginRegistrar* registrar;
  FlMethodChannel* files_channel;
  FlMethodChannel* window_channel;
  FlMethodChannel* drop_channel;
  gulong state_handler_id;
  GtkWindow* observed_window;
};

G_DEFINE_TYPE(DovoPlatformPlugin, dovo_platform_plugin, g_object_get_type())

static GtkWindow* get_window(DovoPlatformPlugin* self) {
  FlView* view = fl_plugin_registrar_get_view(self->registrar);
  if (!view) return nullptr;
  GtkWidget* toplevel = gtk_widget_get_toplevel(GTK_WIDGET(view));
  if (!GTK_IS_WINDOW(toplevel)) return nullptr;
  return GTK_WINDOW(toplevel);
}

static gboolean on_window_state_event(GtkWidget* /*widget*/,
                                      GdkEventWindowState* event,
                                      gpointer user_data) {
  DovoPlatformPlugin* self = DOVO_PLATFORM_PLUGIN(user_data);
  if ((event->changed_mask & GDK_WINDOW_STATE_FULLSCREEN) != 0 &&
      self->window_channel != nullptr) {
    gboolean fs =
        (event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN) != 0;
    g_autoptr(FlValue) arg = fl_value_new_bool(fs);
    fl_method_channel_invoke_method(self->window_channel,
                                    "onFullscreenChanged", arg, nullptr,
                                    nullptr, nullptr);
  }
  return FALSE;
}

static gboolean on_drag_motion(GtkWidget* /*widget*/, GdkDragContext* context,
                               gint x, gint y, guint time, gpointer user_data) {
  DovoPlatformPlugin* self = DOVO_PLATFORM_PLUGIN(user_data);
  gdk_drag_status(context, GDK_ACTION_COPY, time);
  if (self->drop_channel != nullptr) {
    g_autoptr(FlValue) arg = fl_value_new_list();
    fl_value_append_take(arg, fl_value_new_float(static_cast<double>(x)));
    fl_value_append_take(arg, fl_value_new_float(static_cast<double>(y)));
    fl_method_channel_invoke_method(self->drop_channel, "updated", arg,
                                    nullptr, nullptr, nullptr);
  }
  return TRUE;
}

static void on_drag_leave(GtkWidget* /*widget*/, GdkDragContext* /*context*/,
                          guint /*time*/, gpointer user_data) {
  DovoPlatformPlugin* self = DOVO_PLATFORM_PLUGIN(user_data);
  if (self->drop_channel != nullptr) {
    fl_method_channel_invoke_method(self->drop_channel, "exited", nullptr,
                                    nullptr, nullptr, nullptr);
  }
}

static void on_drag_data_received(GtkWidget* /*widget*/,
                                  GdkDragContext* context, gint x, gint y,
                                  GtkSelectionData* data, guint /*info*/,
                                  guint time, gpointer user_data) {
  DovoPlatformPlugin* self = DOVO_PLATFORM_PLUGIN(user_data);
  gboolean success = FALSE;
  gchar** uris = gtk_selection_data_get_uris(data);
  if (uris != nullptr) {
    g_autoptr(FlValue) paths = fl_value_new_list();
    for (gint i = 0; uris[i] != nullptr; ++i) {
      g_autofree gchar* filename = g_filename_from_uri(uris[i], nullptr, nullptr);
      if (filename != nullptr) {
        fl_value_append_take(paths, fl_value_new_string(filename));
      }
    }
    g_strfreev(uris);
    if (fl_value_get_length(paths) > 0 && self->drop_channel != nullptr) {
      g_autoptr(FlValue) payload = fl_value_new_map();
      fl_value_set_string_take(payload, "x",
                               fl_value_new_float(static_cast<double>(x)));
      fl_value_set_string_take(payload, "y",
                               fl_value_new_float(static_cast<double>(y)));
      fl_value_set_string_take(payload, "paths", fl_value_ref(paths));
      fl_method_channel_invoke_method(self->drop_channel, "dropped", payload,
                                      nullptr, nullptr, nullptr);
      success = TRUE;
    }
  }
  gtk_drag_finish(context, success, FALSE, time);
}

static void handle_files_call(DovoPlatformPlugin* self, FlMethodCall* call) {
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  GtkWindow* window = get_window(self);

  if (g_strcmp0(method, "openFiles") == 0) {
    gboolean multiple = TRUE;
    const gchar* label = "Files";
    if (fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* m = fl_value_lookup_string(args, "multiple");
      if (m && fl_value_get_type(m) == FL_VALUE_TYPE_BOOL) {
        multiple = fl_value_get_bool(m);
      }
      FlValue* l = fl_value_lookup_string(args, "label");
      if (l && fl_value_get_type(l) == FL_VALUE_TYPE_STRING) {
        label = fl_value_get_string(l);
      }
    }

    GtkFileChooserNative* native = gtk_file_chooser_native_new(
        "Open", window, GTK_FILE_CHOOSER_ACTION_OPEN, "_Open", "_Cancel");
    GtkFileChooser* chooser = GTK_FILE_CHOOSER(native);
    gtk_file_chooser_set_select_multiple(chooser, multiple);

    if (fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* exts = fl_value_lookup_string(args, "extensions");
      if (exts && fl_value_get_type(exts) == FL_VALUE_TYPE_LIST &&
          fl_value_get_length(exts) > 0) {
        GtkFileFilter* filter = gtk_file_filter_new();
        gtk_file_filter_set_name(filter, label);
        for (size_t i = 0; i < fl_value_get_length(exts); ++i) {
          FlValue* item = fl_value_get_list_value(exts, i);
          if (item && fl_value_get_type(item) == FL_VALUE_TYPE_STRING) {
            g_autofree gchar* pattern =
                g_strdup_printf("*.%s", fl_value_get_string(item));
            gtk_file_filter_add_pattern(filter, pattern);
          }
        }
        gtk_file_chooser_add_filter(chooser, filter);
        GtkFileFilter* all = gtk_file_filter_new();
        gtk_file_filter_set_name(all, "All files");
        gtk_file_filter_add_pattern(all, "*");
        gtk_file_chooser_add_filter(chooser, all);
      }
    }

    g_autoptr(FlValue) result_list = fl_value_new_list();
    if (gtk_native_dialog_run(GTK_NATIVE_DIALOG(native)) == GTK_RESPONSE_ACCEPT) {
      GSList* filenames = gtk_file_chooser_get_filenames(chooser);
      for (GSList* node = filenames; node != nullptr; node = node->next) {
        gchar* path = static_cast<gchar*>(node->data);
        if (path != nullptr) {
          fl_value_append_take(result_list, fl_value_new_string(path));
          g_free(path);
        }
      }
      g_slist_free(filenames);
    }
    g_object_unref(native);
    fl_method_call_respond_success(call, result_list, nullptr);
    return;
  }

  if (g_strcmp0(method, "getSaveLocation") == 0) {
    GtkFileChooserNative* native = gtk_file_chooser_native_new(
        "Save", window, GTK_FILE_CHOOSER_ACTION_SAVE, "_Save", "_Cancel");
    GtkFileChooser* chooser = GTK_FILE_CHOOSER(native);
    gtk_file_chooser_set_do_overwrite_confirmation(chooser, TRUE);
    if (fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* name = fl_value_lookup_string(args, "suggestedName");
      if (name && fl_value_get_type(name) == FL_VALUE_TYPE_STRING) {
        gtk_file_chooser_set_current_name(chooser, fl_value_get_string(name));
      }
    }
    g_autoptr(FlValue) response_val = nullptr;
    if (gtk_native_dialog_run(GTK_NATIVE_DIALOG(native)) == GTK_RESPONSE_ACCEPT) {
      g_autofree gchar* filename = gtk_file_chooser_get_filename(chooser);
      if (filename != nullptr) {
        response_val = fl_value_new_string(filename);
      }
    }
    g_object_unref(native);
    fl_method_call_respond_success(call, response_val, nullptr);
    return;
  }

  if (g_strcmp0(method, "getDirectoryPath") == 0) {
    GtkFileChooserNative* native = gtk_file_chooser_native_new(
        "Select Folder", window, GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER,
        "_Select", "_Cancel");
    g_autoptr(FlValue) response_val = nullptr;
    if (gtk_native_dialog_run(GTK_NATIVE_DIALOG(native)) == GTK_RESPONSE_ACCEPT) {
      g_autofree gchar* filename =
          gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(native));
      if (filename != nullptr) {
        response_val = fl_value_new_string(filename);
      }
    }
    g_object_unref(native);
    fl_method_call_respond_success(call, response_val, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(call, nullptr);
}

static void handle_window_call(DovoPlatformPlugin* self, FlMethodCall* call) {
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  GtkWindow* window = get_window(self);

  if (!window) {
    if (g_strcmp0(method, "isMaximized") == 0) {
      g_autoptr(FlValue) res = fl_value_new_bool(FALSE);
      fl_method_call_respond_success(call, res, nullptr);
    } else {
      fl_method_call_respond_success(call, nullptr, nullptr);
    }
    return;
  }

  if (g_strcmp0(method, "ensureInitialized") == 0) {
    double width = 1120.0;
    double height = 700.0;
    double min_w = 480.0;
    double min_h = 320.0;
    gboolean center = TRUE;
    gboolean hidden_bar = TRUE;
    const gchar* title = "Dovo";

    if (fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* v = nullptr;
      if ((v = fl_value_lookup_string(args, "width")) &&
          fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT) {
        width = fl_value_get_float(v);
      }
      if ((v = fl_value_lookup_string(args, "height")) &&
          fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT) {
        height = fl_value_get_float(v);
      }
      if ((v = fl_value_lookup_string(args, "minWidth")) &&
          fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT) {
        min_w = fl_value_get_float(v);
      }
      if ((v = fl_value_lookup_string(args, "minHeight")) &&
          fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT) {
        min_h = fl_value_get_float(v);
      }
      if ((v = fl_value_lookup_string(args, "center")) &&
          fl_value_get_type(v) == FL_VALUE_TYPE_BOOL) {
        center = fl_value_get_bool(v);
      }
      if ((v = fl_value_lookup_string(args, "hiddenTitleBar")) &&
          fl_value_get_type(v) == FL_VALUE_TYPE_BOOL) {
        hidden_bar = fl_value_get_bool(v);
      }
      if ((v = fl_value_lookup_string(args, "title")) &&
          fl_value_get_type(v) == FL_VALUE_TYPE_STRING) {
        title = fl_value_get_string(v);
      }
    }

    gtk_window_set_title(window, title);
    GdkGeometry geom{};
    geom.min_width = static_cast<gint>(min_w);
    geom.min_height = static_cast<gint>(min_h);
    gtk_window_set_geometry_hints(window, nullptr, &geom, GDK_HINT_MIN_SIZE);
    gtk_window_resize(window, static_cast<gint>(width),
                      static_cast<gint>(height));
    if (center) {
      gtk_window_set_position(window, GTK_WIN_POS_CENTER);
    }
    if (hidden_bar) {
      gtk_window_set_decorated(window, FALSE);
    }

    if (self->observed_window != window) {
      if (self->observed_window && self->state_handler_id != 0) {
        g_signal_handler_disconnect(self->observed_window,
                                    self->state_handler_id);
      }
      self->observed_window = window;
      self->state_handler_id = g_signal_connect(
          window, "window-state-event", G_CALLBACK(on_window_state_event), self);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "showAndFocus") == 0) {
    gtk_widget_show(GTK_WIDGET(window));
    gtk_window_present(window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "setFullScreen") == 0) {
    gboolean fs =
        fl_value_get_type(args) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(args);
    if (fs) {
      gtk_window_fullscreen(window);
    } else {
      gtk_window_unfullscreen(window);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "setAlwaysOnTop") == 0) {
    gboolean pinned =
        fl_value_get_type(args) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(args);
    gtk_window_set_keep_above(window, pinned);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "startDragging") == 0) {
    GdkWindow* gdk_win = gtk_widget_get_window(GTK_WIDGET(window));
    if (gdk_win) {
      GdkDisplay* display = gdk_window_get_display(gdk_win);
      GdkSeat* seat = gdk_display_get_default_seat(display);
      GdkDevice* pointer = seat ? gdk_seat_get_pointer(seat) : nullptr;
      if (pointer) {
        gint root_x = 0;
        gint root_y = 0;
        gdk_device_get_position(pointer, nullptr, &root_x, &root_y);
        gtk_window_begin_move_drag(window, GDK_BUTTON_PRIMARY, root_x, root_y,
                                   gtk_get_current_event_time());
      }
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "minimize") == 0) {
    gtk_window_iconify(window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "isMaximized") == 0) {
    g_autoptr(FlValue) res =
        fl_value_new_bool(gtk_window_is_maximized(window));
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  if (g_strcmp0(method, "maximize") == 0) {
    gtk_window_maximize(window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "unmaximize") == 0) {
    gtk_window_unmaximize(window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "close") == 0) {
    gtk_window_close(window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(call, nullptr);
}

static void on_method_call(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data) {
  DovoPlatformPlugin* self = DOVO_PLATFORM_PLUGIN(user_data);
  if (channel == self->files_channel) {
    handle_files_call(self, call);
  } else if (channel == self->window_channel) {
    handle_window_call(self, call);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
  }
}

static void dovo_platform_plugin_dispose(GObject* object) {
  DovoPlatformPlugin* self = DOVO_PLATFORM_PLUGIN(object);
  if (self->observed_window && self->state_handler_id != 0) {
    g_signal_handler_disconnect(self->observed_window, self->state_handler_id);
    self->state_handler_id = 0;
  }
  g_clear_object(&self->files_channel);
  g_clear_object(&self->window_channel);
  g_clear_object(&self->drop_channel);
  G_OBJECT_CLASS(dovo_platform_plugin_parent_class)->dispose(object);
}

static void dovo_platform_plugin_class_init(DovoPlatformPluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = dovo_platform_plugin_dispose;
}

static void dovo_platform_plugin_init(DovoPlatformPlugin* self) {}

void dovo_platform_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  DovoPlatformPlugin* plugin = DOVO_PLATFORM_PLUGIN(
      g_object_new(dovo_platform_plugin_get_type(), nullptr));
  plugin->registrar = registrar;

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);

  plugin->files_channel = fl_method_channel_new(
      messenger, "dovo/platform_files", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      plugin->files_channel, on_method_call, g_object_ref(plugin),
      g_object_unref);

  plugin->window_channel = fl_method_channel_new(
      messenger, "dovo/platform_window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      plugin->window_channel, on_method_call, g_object_ref(plugin),
      g_object_unref);

  plugin->drop_channel = fl_method_channel_new(
      messenger, "dovo/platform_drop", FL_METHOD_CODEC(codec));

  FlView* view = fl_plugin_registrar_get_view(registrar);
  if (view != nullptr) {
    GtkWidget* widget = GTK_WIDGET(view);
    GtkTargetEntry targets[] = {
        {const_cast<gchar*>("text/uri-list"), 0, 0},
    };
    gtk_drag_dest_set(widget, GTK_DEST_DEFAULT_ALL, targets, 1,
                      GDK_ACTION_COPY);
    g_signal_connect(widget, "drag-motion", G_CALLBACK(on_drag_motion), plugin);
    g_signal_connect(widget, "drag-leave", G_CALLBACK(on_drag_leave), plugin);
    g_signal_connect(widget, "drag-data-received",
                     G_CALLBACK(on_drag_data_received), plugin);
  }

  g_object_unref(plugin);
}
