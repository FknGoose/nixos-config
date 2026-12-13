/* Centered live preview for voice-input.
 *
 * Runs as a layer-shell overlay, reads "status<TAB>text" lines from stdin and
 * exits on EOF (the daemon closes our stdin to hide the window). No keyboard
 * interactivity: the Niri hotkeys stay in charge.
 */

#include <gdk/gdk.h>
#include <gtk-layer-shell.h>
#include <gtk/gtk.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static GtkWidget *status_label;
static GtkWidget *text_view;
static GtkTextBuffer *text_buffer;
static GtkTextMark *end_mark;
static gboolean scroll_to_end(gpointer data);

static char *load_css(void) {
    const char *path = getenv("VOICE_OVERLAY_CSS");
    char *css = NULL;
    if (path != NULL && *path != '\0') {
        g_file_get_contents(path, &css, NULL, NULL);
    }
    return css;
}

static void set_content(const char *line) {
    char *copy = g_strdup(line);
    char *text = copy;
    char *tab = strchr(copy, '\t');
    if (tab != NULL) {
        *tab = '\0';
        text = tab + 1;
        char *status = g_strdup_printf("❯ %s", copy);
        gtk_label_set_text(GTK_LABEL(status_label), status);
        g_free(status);
    }

    gtk_text_buffer_set_text(text_buffer, text, -1);
    GtkTextIter end;
    gtk_text_buffer_get_end_iter(text_buffer, &end);
    gtk_text_buffer_move_mark(text_buffer, end_mark, &end);
    g_idle_add(scroll_to_end, NULL);
    g_free(copy);
}

static gboolean scroll_to_end(gpointer data) {
    (void)data;
    gtk_text_view_scroll_to_mark(GTK_TEXT_VIEW(text_view), end_mark, 0.0,
                                 FALSE, 0.0, 1.0);
    return G_SOURCE_REMOVE;
}

static gboolean on_stdin(GIOChannel *channel, GIOCondition condition, gpointer data) {
    (void)data;

    for (;;) {
        gchar *line = NULL;
        gsize length = 0;
        GIOStatus status = g_io_channel_read_line(channel, &line, &length, NULL, NULL);
        if (status == G_IO_STATUS_AGAIN) {
            break;
        }
        if (status == G_IO_STATUS_EOF) {
            gtk_main_quit();
            return FALSE;
        }
        if (status != G_IO_STATUS_NORMAL) {
            return TRUE;
        }
        while (length > 0 && (line[length - 1] == '\n' || line[length - 1] == '\r')) {
            line[--length] = '\0';
        }
        set_content(line);
        g_free(line);
    }

    if ((condition & G_IO_HUP) != 0) {
        gtk_main_quit();
        return FALSE;
    }
    return TRUE;
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);

    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_widget_set_name(window, "voice-overlay");
    gtk_layer_init_for_window(GTK_WINDOW(window));
    gtk_layer_set_namespace(GTK_WINDOW(window), "voice-overlay");
    gtk_layer_set_layer(GTK_WINDOW(window), GTK_LAYER_SHELL_LAYER_OVERLAY);
    gtk_layer_set_keyboard_mode(GTK_WINDOW(window),
                                GTK_LAYER_SHELL_KEYBOARD_MODE_NONE);
    gtk_layer_set_exclusive_zone(GTK_WINDOW(window), -1);

    // No anchors: wlr-layer-shell centers an unanchored surface on the
    // monitor that currently has focus. Anchoring/margins based on
    // gdk_display_get_primary_monitor() would misplace it on Wayland, where
    // there is no primary monitor.
    const int overlay_width = 720;
    const int overlay_height = 280;
    gtk_window_set_default_size(GTK_WINDOW(window), overlay_width, overlay_height);
    gtk_widget_set_size_request(window, overlay_width, overlay_height);
    gtk_window_set_resizable(GTK_WINDOW(window), FALSE);

    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_container_set_border_width(GTK_CONTAINER(box), 10);

    status_label = gtk_label_new("Listening…");
    gtk_label_set_xalign(GTK_LABEL(status_label), 0.0);
    gtk_label_set_ellipsize(GTK_LABEL(status_label), PANGO_ELLIPSIZE_END);
    gtk_box_pack_start(GTK_BOX(box), status_label, FALSE, FALSE, 0);

    text_buffer = gtk_text_buffer_new(NULL);
    GtkTextIter initial_end;
    gtk_text_buffer_get_end_iter(text_buffer, &initial_end);
    end_mark = gtk_text_buffer_create_mark(text_buffer, "voice-end", &initial_end, FALSE);
    text_view = gtk_text_view_new_with_buffer(text_buffer);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(text_view), GTK_WRAP_WORD_CHAR);
    gtk_text_view_set_editable(GTK_TEXT_VIEW(text_view), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(text_view), FALSE);
    gtk_text_view_set_left_margin(GTK_TEXT_VIEW(text_view), 2);
    gtk_text_view_set_right_margin(GTK_TEXT_VIEW(text_view), 2);
    gtk_text_view_set_top_margin(GTK_TEXT_VIEW(text_view), 2);
    gtk_text_view_set_bottom_margin(GTK_TEXT_VIEW(text_view), 2);

    GtkWidget *scroll = gtk_scrolled_window_new(NULL, NULL);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll),
                                   GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_widget_set_size_request(scroll, overlay_width - 20, overlay_height - 50);
    gtk_widget_set_hexpand(scroll, TRUE);
    gtk_widget_set_vexpand(scroll, TRUE);
    gtk_container_add(GTK_CONTAINER(scroll), text_view);
    gtk_box_pack_start(GTK_BOX(box), scroll, TRUE, TRUE, 0);
    gtk_container_add(GTK_CONTAINER(window), box);

    char *css = load_css();
    if (css == NULL) {
        g_printerr("voice-overlay: VOICE_OVERLAY_CSS is not set\n");
        return 1;
    }

    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_data(provider, css, -1, NULL);
    gtk_style_context_add_provider_for_screen(
        gdk_screen_get_default(), GTK_STYLE_PROVIDER(provider),
        GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_free(css);

    g_signal_connect(window, "destroy", G_CALLBACK(gtk_main_quit), NULL);
    gtk_widget_show_all(window);

    GIOChannel *channel = g_io_channel_unix_new(0);
    g_io_channel_set_encoding(channel, NULL, NULL);
    g_io_channel_set_flags(channel,
                           g_io_channel_get_flags(channel) | G_IO_FLAG_NONBLOCK, NULL);
    g_io_add_watch(channel, G_IO_IN | G_IO_HUP, on_stdin, NULL);

    gtk_main();
    return 0;
}