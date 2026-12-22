/*
 * acreetion-video.c - AcreetionOS plymouth boot splash plugin
 *
 * Plays the animated AcreetionOS boot logo as a small looping VP9 WebM
 * video instead of shipping hundreds of PNG frames. The frames version of
 * this theme was 370 MB of RGB PNGs for 1080p/1440p/4K; the three video
 * loops are a few MB total, and the decoder is already on the system (VLC's
 * vpx plugin and ffmpeg both read VP9). VP9/yuv420p is deliberate: VLC with
 * its default plugins has no H.264 (avcodec) decoder and no I444 converter,
 * so an H.264 or yuv444p loop shows "Codec not supported" or a black video.
 *
 * Layout on boot, same rule as the script theme it replaces:
 *   read the pixel display size, take the short edge, boolean-check
 *   1080 / 1440 / 2160 -> pick video/<short-edge>.webm and blit it 1:1
 *   centred on black; no match -> cover-scale (crop) the 1080 video, the
 *   old fallback behaviour.
 *
 * Rendering goes straight from libswscale into plymouth's ARGB32 pixel
 * buffer (BGRA bytes, alpha forced opaque) - no PNG encode/decode and no
 * per-resolution frame files.
 */
#include <limits.h>
#include <math.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libswscale/swscale.h>

#include <ply-boot-splash-plugin.h>
#include <ply-event-loop.h>
#include <ply-key-file.h>
#include <ply-list.h>
#include <ply-pixel-buffer.h>
#include <ply-pixel-display.h>
#include <ply-trigger.h>

#define PLUGIN_GROUP "acreetion-video"
#define FALLBACK_HEIGHT 1080

#ifndef MAX
#define MAX(a, b) ((a) > (b) ? (a) : (b))
#endif
#ifndef MIN
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#endif

typedef struct
{
        AVFormatContext *format;
        AVCodecContext  *codec;
        AVStream        *stream;
        int              stream_index;
        AVPacket        *packet;
        AVFrame         *frame;
        struct SwsContext *sws;
        uint8_t         *bgra;       /* out_w x out_h, BGRA bytes              */
        int              in_width;
        int              in_height;
        int              out_width;
        int              out_height;
        double           frame_interval;
        bool             draining;
        bool             opened;
} video_player_t;

typedef struct
{
        ply_boot_splash_plugin_t *plugin;
        ply_pixel_display_t      *display;
        unsigned long             width;
        unsigned long             height;
} display_entry_t;

struct _ply_boot_splash_plugin
{
        char           *video_dir;
        ply_list_t     *displays;
        ply_event_loop_t *loop;
        bool            timeout_armed;
        video_player_t  video;
};

static void
log_msg (const char *fmt, ...)
{
        va_list args;

        va_start (args, fmt);
        fprintf (stderr, "acreetion-video: ");
        vfprintf (stderr, fmt, args);
        fprintf (stderr, "\n");
        va_end (args);
}

static void
video_close (video_player_t *v)
{
        if (v->sws != NULL)
                sws_freeContext (v->sws);
        if (v->frame != NULL)
                av_frame_free (&v->frame);
        if (v->packet != NULL)
                av_packet_free (&v->packet);
        if (v->codec != NULL)
                avcodec_free_context (&v->codec);
        if (v->format != NULL)
                avformat_close_input (&v->format);
        free (v->bgra);
        memset (v, 0, sizeof (*v));
}

static bool
video_open (video_player_t *v, const char *path)
{
        const AVCodec *decoder = NULL;
        AVRational rate;

        memset (v, 0, sizeof (*v));

        if (avformat_open_input (&v->format, path, NULL, NULL) < 0)
                return false;

        if (avformat_find_stream_info (v->format, NULL) < 0)
                return false;

        v->stream_index = av_find_best_stream (v->format, AVMEDIA_TYPE_VIDEO,
                                               -1, -1, &decoder, 0);
        if (v->stream_index < 0 || decoder == NULL)
                return false;

        v->stream = v->format->streams[v->stream_index];
        v->codec = avcodec_alloc_context3 (decoder);
        if (v->codec == NULL)
                return false;

        if (avcodec_parameters_to_context (v->codec, v->stream->codecpar) < 0)
                return false;
        if (avcodec_open2 (v->codec, decoder, NULL) < 0)
                return false;

        v->packet = av_packet_alloc ();
        v->frame = av_frame_alloc ();
        if (v->packet == NULL || v->frame == NULL)
                return false;

        v->in_width = v->codec->width;
        v->in_height = v->codec->height;

        /* the generator writes 50/3 fps (60 ms per gif frame); trust the
         * container so a regenerated video with different timing still plays
         * at its own speed instead of drifting */
        rate = av_guess_frame_rate (v->format, v->stream, NULL);
        if (rate.num > 0 && rate.den > 0)
                v->frame_interval = (double) rate.den / (double) rate.num;
        else
                v->frame_interval = 0.06;

        v->opened = true;
        return true;
}

static bool
video_setup_output (video_player_t *v, int out_width, int out_height)
{
        if (v->sws != NULL)
                sws_freeContext (v->sws);
        v->sws = sws_getContext (v->in_width, v->in_height, v->codec->pix_fmt,
                                 out_width, out_height, AV_PIX_FMT_BGRA,
                                 SWS_BILINEAR, NULL, NULL, NULL);
        if (v->sws == NULL)
                return false;

        free (v->bgra);
        if (posix_memalign ((void **) &v->bgra, 64,
                            (size_t) out_width * (size_t) out_height * 4) != 0)
        {
                v->bgra = NULL;
                return false;
        }
        memset (v->bgra, 0, (size_t) out_width * (size_t) out_height * 4);
        v->out_width = out_width;
        v->out_height = out_height;
        return true;
}

static bool
video_next_frame (video_player_t *v)
{
        for (;;)
        {
                int ret = avcodec_receive_frame (v->codec, v->frame);

                if (ret == 0)
                {
                        uint8_t *dst[4] = { v->bgra, NULL, NULL, NULL };
                        int dst_linesize[4] = { v->out_width * 4, 0, 0, 0 };
                        uint32_t *pixels = (uint32_t *) v->bgra;
                        size_t count = (size_t) v->out_width * (size_t) v->out_height;
                        size_t i;

                        sws_scale (v->sws,
                                   (const uint8_t * const *) v->frame->data,
                                   v->frame->linesize, 0, v->in_height,
                                   dst, dst_linesize);
                        /* swscale BGRA leaves alpha undefined-ish; force it
                         * opaque so the pixel buffer blit is a straight copy */
                        for (i = 0; i < count; i++)
                                pixels[i] |= 0xFF000000u;
                        return true;
                }

                if (ret == AVERROR (EAGAIN))
                {
                        int read_ret;

                        if (v->draining)
                        {
                                if (av_seek_frame (v->format, v->stream_index, 0,
                                                   AVSEEK_FLAG_BACKWARD) < 0)
                                        return false;
                                avcodec_flush_buffers (v->codec);
                                v->draining = false;
                                continue;
                        }

                        read_ret = av_read_frame (v->format, v->packet);
                        if (read_ret == AVERROR_EOF)
                        {
                                v->draining = true;
                                avcodec_send_packet (v->codec, NULL);
                                continue;
                        }
                        if (read_ret < 0)
                                return false;

                        if (v->packet->stream_index == v->stream_index)
                        {
                                int send_ret = avcodec_send_packet (v->codec, v->packet);
                                av_packet_unref (v->packet);
                                if (send_ret < 0 && send_ret != AVERROR (EAGAIN))
                                        return false;
                        }
                        else
                        {
                                av_packet_unref (v->packet);
                        }
                        continue;
                }

                if (ret == AVERROR_EOF)
                {
                        /* end of loop: rewind and flush, then keep going */
                        if (av_seek_frame (v->format, v->stream_index, 0,
                                           AVSEEK_FLAG_BACKWARD) < 0)
                                return false;
                        avcodec_flush_buffers (v->codec);
                        v->draining = false;
                        continue;
                }

                return false;
        }
}

static void
request_redraw (ply_boot_splash_plugin_t *plugin)
{
        ply_list_node_t *node;

        for (node = ply_list_get_first_node (plugin->displays);
             node != NULL;
             node = ply_list_get_next_node (plugin->displays, node))
        {
                display_entry_t *entry = ply_list_node_get_data (node);
                ply_pixel_display_draw_area (entry->display, 0, 0,
                                             entry->width, entry->height);
        }
}

static void
on_draw (void                *user_data,
         ply_pixel_buffer_t  *buffer,
         int                  x,
         int                  y,
         int                  width,
         int                  height,
         ply_pixel_display_t *display)
{
        display_entry_t *entry = user_data;
        ply_boot_splash_plugin_t *plugin = entry->plugin;
        ply_rectangle_t area;
        long frame_x, frame_y;
        long x0, y0, x1, y1;
        video_player_t *v = &plugin->video;

        /* background is always black so panels whose aspect ratio is wider
         * than the square artwork just get black sides */
        area.x = x;
        area.y = y;
        area.width = width;
        area.height = height;
        ply_pixel_buffer_fill_with_color (buffer, &area, 0.0, 0.0, 0.0, 1.0);

        if (v->bgra == NULL || v->out_width <= 0 || v->out_height <= 0)
                return;

        frame_x = ((long) entry->width - v->out_width) / 2;
        frame_y = ((long) entry->height - v->out_height) / 2;

        x0 = MAX (frame_x, (long) x);
        y0 = MAX (frame_y, (long) y);
        x1 = MIN (frame_x + v->out_width, (long) x + width);
        y1 = MIN (frame_y + v->out_height, (long) y + height);
        if (x1 <= x0 || y1 <= y0)
                return;

        area.x = x0;
        area.y = y0;
        area.width = (unsigned long) (x1 - x0);
        area.height = (unsigned long) (y1 - y0);

        {
                const uint32_t *src = (const uint32_t *) v->bgra
                                      + (size_t) (y0 - frame_y) * v->out_width
                                      + (size_t) (x0 - frame_x);
                ply_pixel_buffer_fill_with_argb32_data (buffer, &area,
                                                        (uint32_t *) src);
        }
}

static void
on_timeout (void *user_data, ply_event_loop_t *loop)
{
        ply_boot_splash_plugin_t *plugin = user_data;

        plugin->timeout_armed = false;

        if (!video_next_frame (&plugin->video))
                log_msg ("could not decode next frame");

        request_redraw (plugin);

        if (plugin->loop != NULL)
        {
                ply_event_loop_watch_for_timeout (plugin->loop,
                                                  plugin->video.frame_interval,
                                                  on_timeout, plugin);
                plugin->timeout_armed = true;
        }
}

static ply_boot_splash_plugin_t *
create_plugin (ply_key_file_t *key_file)
{
        ply_boot_splash_plugin_t *plugin;
        char *value;

        plugin = calloc (1, sizeof (*plugin));
        if (plugin == NULL)
                return NULL;

        plugin->displays = ply_list_new ();

        value = ply_key_file_get_value (key_file, PLUGIN_GROUP, "VideoDir");
        if (value != NULL)
                plugin->video_dir = value;
        else
                plugin->video_dir = strdup ("/usr/share/plymouth/themes/acreetion/video");

        return plugin;
}

static void
destroy_plugin (ply_boot_splash_plugin_t *plugin)
{
        if (plugin == NULL)
                return;

        video_close (&plugin->video);
        if (plugin->displays != NULL)
        {
                while (ply_list_get_length (plugin->displays) > 0)
                {
                        ply_list_node_t *node = ply_list_get_first_node (plugin->displays);
                        display_entry_t *entry = ply_list_node_get_data (node);
                        ply_list_remove_node (plugin->displays, node);
                        free (entry);
                }
                ply_list_free (plugin->displays);
        }
        free (plugin->video_dir);
        free (plugin);
}

static void
set_keyboard (ply_boot_splash_plugin_t *plugin, ply_keyboard_t *keyboard)
{
        (void) plugin;
        (void) keyboard;
}

static void
unset_keyboard (ply_boot_splash_plugin_t *plugin, ply_keyboard_t *keyboard)
{
        (void) plugin;
        (void) keyboard;
}

static void
add_pixel_display (ply_boot_splash_plugin_t *plugin,
                   ply_pixel_display_t      *display)
{
        display_entry_t *entry = calloc (1, sizeof (*entry));
        if (entry == NULL)
                return;

        entry->plugin = plugin;
        entry->display = display;
        entry->width = ply_pixel_display_get_width (display);
        entry->height = ply_pixel_display_get_height (display);

        ply_pixel_display_set_draw_handler (display, on_draw, entry);
        ply_list_append_data (plugin->displays, entry);
}

static void
remove_pixel_display (ply_boot_splash_plugin_t *plugin,
                      ply_pixel_display_t      *display)
{
        ply_list_node_t *node;

        for (node = ply_list_get_first_node (plugin->displays);
             node != NULL;
             node = ply_list_get_next_node (plugin->displays, node))
        {
                display_entry_t *entry = ply_list_node_get_data (node);
                if (entry->display == display)
                {
                        ply_list_remove_node (plugin->displays, node);
                        free (entry);
                        return;
                }
        }
}

static bool
show_splash_screen (ply_boot_splash_plugin_t *plugin,
                    ply_event_loop_t         *loop,
                    ply_buffer_t             *boot_buffer,
                    ply_boot_splash_mode_t    mode)
{
        ply_list_node_t *node;
        display_entry_t *first;
        unsigned long short_edge;
        int height;
        int out_width, out_height;
        char path[PATH_MAX];
        bool native = true;

        (void) boot_buffer;
        (void) mode;

        node = ply_list_get_first_node (plugin->displays);
        if (node == NULL)
                return false;
        first = ply_list_node_get_data (node);

        plugin->loop = loop;

        if (!plugin->video.opened)
        {
                short_edge = MIN (first->width, first->height);

                if (short_edge == 1080)
                        height = 1080;
                else if (short_edge == 1440)
                        height = 1440;
                else if (short_edge == 2160)
                        height = 2160;
                else
                {
                        height = FALLBACK_HEIGHT;
                        native = false;
                }

                snprintf (path, sizeof (path), "%s/%d.webm",
                          plugin->video_dir, height);

                if (!video_open (&plugin->video, path))
                {
                        log_msg ("could not open %s", path);
                        return false;
                }

                if (native)
                {
                        /* native height match: use the video's own dimensions
                         * 1:1. Square videos center on the panel with black
                         * sides; widescreen 16:9 loops fill 16:9 panels and
                         * center with black sides on 18:9/21:9 panels. */
                        out_width = plugin->video.in_width;
                        out_height = plugin->video.in_height;
                }
                else
                {
                        /* unknown resolution: cover-scale (crop) the 1080
                         * video, matching the old splash fallback */
                        double scale = MAX ((double) first->width / plugin->video.in_width,
                                            (double) first->height / plugin->video.in_height);
                        out_width = (int) (plugin->video.in_width * scale);
                        out_height = (int) (plugin->video.in_height * scale);
                }

                if (!video_setup_output (&plugin->video, out_width, out_height))
                {
                        log_msg ("could not set up scaling for %dx%d", out_width, out_height);
                        return false;
                }

                if (!video_next_frame (&plugin->video))
                {
                        log_msg ("could not decode first frame of %s", path);
                        return false;
                }
        }

        request_redraw (plugin);

        if (!plugin->timeout_armed)
        {
                ply_event_loop_watch_for_timeout (loop,
                                                  plugin->video.frame_interval,
                                                  on_timeout, plugin);
                plugin->timeout_armed = true;
        }

        return true;
}

static void
hide_splash_screen (ply_boot_splash_plugin_t *plugin, ply_event_loop_t *loop)
{
        if (plugin->timeout_armed)
        {
                ply_event_loop_stop_watching_for_timeout (loop, on_timeout, plugin);
                plugin->timeout_armed = false;
        }
        plugin->loop = NULL;
}

static void
on_boot_progress (ply_boot_splash_plugin_t *plugin,
                  double                    duration,
                  double                    fraction_done)
{
        (void) plugin;
        (void) duration;
        (void) fraction_done;
}

static void
on_root_mounted (ply_boot_splash_plugin_t *plugin)
{
        (void) plugin;
}

static void
update_status (ply_boot_splash_plugin_t *plugin, const char *status)
{
        (void) plugin;
        (void) status;
}

static void
system_update (ply_boot_splash_plugin_t *plugin, int progress)
{
        (void) plugin;
        (void) progress;
}

static void
display_message (ply_boot_splash_plugin_t *plugin, const char *message)
{
        (void) plugin;
        (void) message;
}

static void
hide_message (ply_boot_splash_plugin_t *plugin, const char *message)
{
        (void) plugin;
        (void) message;
}

static void
display_normal (ply_boot_splash_plugin_t *plugin)
{
        (void) plugin;
}

static void
display_password (ply_boot_splash_plugin_t *plugin,
                  const char               *prompt,
                  int                       bullets)
{
        (void) plugin;
        (void) prompt;
        (void) bullets;
}

static void
display_question (ply_boot_splash_plugin_t *plugin,
                  const char               *prompt,
                  const char               *entry_text)
{
        (void) plugin;
        (void) prompt;
        (void) entry_text;
}

static void
display_prompt (ply_boot_splash_plugin_t *plugin,
                const char               *prompt,
                const char               *entry_text,
                bool                      is_secret)
{
        (void) plugin;
        (void) prompt;
        (void) entry_text;
        (void) is_secret;
}

static bool
validate_input (ply_boot_splash_plugin_t *plugin,
                const char               *entry_text,
                const char               *add_text)
{
        (void) plugin;
        (void) entry_text;
        (void) add_text;
        return true;
}

static void
become_idle (ply_boot_splash_plugin_t *plugin, ply_trigger_t *idle_trigger)
{
        (void) plugin;
        ply_trigger_pull (idle_trigger, NULL);
}

static ply_boot_splash_plugin_interface_t plugin_interface =
{
        .create_plugin         = create_plugin,
        .destroy_plugin        = destroy_plugin,
        .set_keyboard          = set_keyboard,
        .unset_keyboard        = unset_keyboard,
        .add_pixel_display     = add_pixel_display,
        .remove_pixel_display  = remove_pixel_display,
        .add_text_display      = NULL,
        .remove_text_display   = NULL,
        .show_splash_screen    = show_splash_screen,
        .system_update         = system_update,
        .update_status         = update_status,
        .on_boot_output        = NULL,
        .on_boot_progress      = on_boot_progress,
        .on_root_mounted       = on_root_mounted,
        .hide_splash_screen    = hide_splash_screen,
        .display_message       = display_message,
        .hide_message          = hide_message,
        .display_normal        = display_normal,
        .display_password      = display_password,
        .display_question      = display_question,
        .become_idle           = become_idle,
        .display_prompt        = display_prompt,
        .validate_input        = validate_input,
};

__attribute__ ((visibility ("default")))
ply_boot_splash_plugin_interface_t *
ply_boot_splash_plugin_get_interface (void)
{
        return &plugin_interface;
}
