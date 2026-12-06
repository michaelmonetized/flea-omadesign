#include <gio/gio.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    GMainLoop *loop;
    GDBusConnection *connection;
    const gchar *expected;
    gchar *request_path;
    gboolean done;
    int exit_code;
    guint sub_id;
    guint timeout_id;
} PortalState;

static void on_response(G_GNUC_UNUSED GDBusConnection *connection,
                        G_GNUC_UNUSED const gchar *sender,
                        G_GNUC_UNUSED const gchar *path,
                        G_GNUC_UNUSED const gchar *interface_name,
                        G_GNUC_UNUSED const gchar *signal_name,
                        GVariant *parameters,
                        gpointer user_data) {
    PortalState *state = (PortalState *)user_data;
    if (state->done) {
        return;
    }
    state->done = TRUE;
    state->exit_code = 1;

    gchar *answer = g_variant_print(parameters, TRUE);
    printf("%s\n", answer);
    fflush(stdout);
    g_free(answer);

    if (g_variant_is_of_type(parameters, G_VARIANT_TYPE("(ua{sv})"))) {
        guint32 response_code = 2;
        GVariant *results = NULL;
        g_variant_get(parameters, "(u@a{sv})", &response_code, &results);
        if (response_code == 0 && results != NULL) {
            GVariant *uris = g_variant_lookup_value(results, "uris", G_VARIANT_TYPE_STRING_ARRAY);
            if (uris != NULL) {
                gsize count = g_variant_n_children(uris);
                if (count > 0) {
                    if (state->expected == NULL) {
                        state->exit_code = 0;
                    } else {
                        gboolean exact = g_str_has_prefix(state->expected, "file://");
                        for (gsize i = 0; i < count; i++) {
                            const gchar *uri = NULL;
                            g_variant_get_child(uris, i, "&s", &uri);
                            if (uri != NULL && (exact ? g_strcmp0(uri, state->expected) == 0
                                                      : g_str_has_suffix(uri, state->expected))) {
                                state->exit_code = 0;
                                break;
                            }
                        }
                    }
                }
                g_variant_unref(uris);
            }
        }
        if (results != NULL) {
            g_variant_unref(results);
        }
    }

    if (state->loop != NULL) {
        g_main_loop_quit(state->loop);
    }
}

static gboolean on_timeout(gpointer user_data) {
    PortalState *state = (PortalState *)user_data;
    state->timeout_id = 0;
    if (state->done) {
        return G_SOURCE_REMOVE;
    }
    state->done = TRUE;
    state->exit_code = 1;
    fprintf(stderr, "portal: timed out waiting for Response\n");
    if (state->connection != NULL && state->request_path != NULL) {
        GVariant *closed = g_dbus_connection_call_sync(
            state->connection,
            "org.freedesktop.portal.Desktop",
            state->request_path,
            "org.freedesktop.portal.Request",
            "Close",
            NULL,
            NULL,
            G_DBUS_CALL_FLAGS_NONE,
            1000,
            NULL,
            NULL);
        if (closed != NULL) {
            g_variant_unref(closed);
        }
    }
    if (state->loop != NULL) {
        g_main_loop_quit(state->loop);
    }
    return G_SOURCE_REMOVE;
}

static guint parse_timeout_seconds(void) {
    const char *env = getenv("PORTAL_TIMEOUT_SECONDS");
    if (env == NULL || env[0] == '\0') {
        return 60;
    }
    char *end = NULL;
    unsigned long val = strtoul(env, &end, 10);
    if (end == env || *end != '\0' || val < 1 || val > 600) {
        return 60;
    }
    return (guint)val;
}

static gchar *sanitize_sender(const gchar *unique_name) {
    const gchar *src = (unique_name[0] == ':') ? unique_name + 1 : unique_name;
    gchar *out = g_strdup(src);
    for (gchar *p = out; *p != '\0'; p++) {
        if (*p == '.') {
            *p = '_';
        }
    }
    return out;
}

int main(int argc, char **argv) {
    if (argc < 2 || argc > 3) {
        fprintf(stderr, "Usage: %s <folder> [expected-uri-or-suffix]\n", argv[0]);
        return 2;
    }

    GError *error = NULL;
    GDBusConnection *connection = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
    if (connection == NULL) {
        fprintf(stderr, "%s\n", error != NULL ? error->message : "Failed to connect to session bus");
        g_clear_error(&error);
        return 1;
    }

    const gchar *unique_name = g_dbus_connection_get_unique_name(connection);
    if (unique_name == NULL || unique_name[0] == '\0') {
        fprintf(stderr, "Failed to obtain D-Bus unique connection name\n");
        g_object_unref(connection);
        return 1;
    }

    gchar *handle_token = g_strdup_printf("flea_oma_verify_%d", (int)getpid());
    gchar *sender_part = sanitize_sender(unique_name);
    gchar *expected_path = g_strdup_printf(
        "/org/freedesktop/portal/desktop/request/%s/%s", sender_part, handle_token);

    PortalState state = {
        .loop = g_main_loop_new(NULL, FALSE),
        .connection = connection,
        .expected = (argc == 3) ? argv[2] : NULL,
        .request_path = g_strdup(expected_path),
        .done = FALSE,
        .exit_code = 1,
        .sub_id = 0,
        .timeout_id = 0,
    };

    /* Subscribe before calling OpenFile to avoid missing an early Response signal. */
    state.sub_id = g_dbus_connection_signal_subscribe(
        connection,
        "org.freedesktop.portal.Desktop",
        "org.freedesktop.portal.Request",
        "Response",
        expected_path,
        NULL,
        G_DBUS_SIGNAL_FLAGS_NONE,
        on_response,
        &state,
        NULL);

    GVariantBuilder options;
    g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&options, "{sv}", "handle_token", g_variant_new_string(handle_token));
    g_variant_builder_add(&options, "{sv}", "modal", g_variant_new_boolean(FALSE));
    g_variant_builder_add(&options, "{sv}", "current_folder", g_variant_new_bytestring(argv[1]));

    GVariant *answer = g_dbus_connection_call_sync(
        connection,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.FileChooser",
        "OpenFile",
        g_variant_new("(ss@a{sv})", "", "Choose an Omadesign file", g_variant_builder_end(&options)),
        G_VARIANT_TYPE("(o)"),
        G_DBUS_CALL_FLAGS_NONE,
        30000,
        NULL,
        &error);

    if (answer == NULL) {
        fprintf(stderr, "%s\n", error != NULL ? error->message : "OpenFile call failed");
        g_clear_error(&error);
        if (state.sub_id != 0) {
            g_dbus_connection_signal_unsubscribe(connection, state.sub_id);
        }
        g_main_loop_unref(state.loop);
        g_free(state.request_path);
        g_free(expected_path);
        g_free(sender_part);
        g_free(handle_token);
        g_object_unref(connection);
        return 1;
    }

    const gchar *actual_path = NULL;
    g_variant_get(answer, "(&o)", &actual_path);
    printf("%s\n", actual_path);
    fflush(stdout);

    if (!state.done && g_strcmp0(actual_path, expected_path) != 0) {
        if (state.sub_id != 0) {
            g_dbus_connection_signal_unsubscribe(connection, state.sub_id);
        }
        g_free(state.request_path);
        state.request_path = g_strdup(actual_path);
        state.sub_id = g_dbus_connection_signal_subscribe(
            connection,
            "org.freedesktop.portal.Desktop",
            "org.freedesktop.portal.Request",
            "Response",
            actual_path,
            NULL,
            G_DBUS_SIGNAL_FLAGS_NONE,
            on_response,
            &state,
            NULL);
    }

    if (!state.done) {
        state.timeout_id = g_timeout_add_seconds(parse_timeout_seconds(), on_timeout, &state);
        g_main_loop_run(state.loop);
    }

    if (state.timeout_id != 0) {
        g_source_remove(state.timeout_id);
    }
    if (state.sub_id != 0) {
        g_dbus_connection_signal_unsubscribe(connection, state.sub_id);
    }
    g_main_loop_unref(state.loop);
    g_free(state.request_path);
    g_free(expected_path);
    g_free(sender_part);
    g_free(handle_token);
    g_variant_unref(answer);
    g_object_unref(connection);
    return state.exit_code;
}
