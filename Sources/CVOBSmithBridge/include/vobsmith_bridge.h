#ifndef VOBSMITH_BRIDGE_H
#define VOBSMITH_BRIDGE_H

#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>
#include <mpv/stream_cb.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Registers the custom `vobsmith://` read-only stream protocol on an mpv instance.
/// URI format: `vobsmith://<1-based-title>?path=<filesystem-path-to-dvd-or-VIDEO_TS>`
/// Returns 0 on success or an mpv error code on failure.
int vobsmith_register_dvd_stream(mpv_handle *mpv);

/// Helper to create an OpenGL mpv_render_context using a CGL get_proc_address callback.
int vobsmith_create_gl_render_context(
    mpv_render_context **out_ctx,
    mpv_handle *mpv
);

/// Helper to render a frame into the currently bound OpenGL FBO.
void vobsmith_render_gl_frame(
    mpv_render_context *ctx,
    int fbo,
    int width,
    int height,
    int flip_y
);

/// Reads up to `max_bytes` from a 1-based DVD title starting at `start_fraction` (0.0..0.95)
/// of the title's logical sector range into `out_buf`.
/// Returns the number of bytes written, or -1 on error.
int64_t vobsmith_read_title_sample(
    const char *dvd_path,
    int title_num,
    double start_fraction,
    uint8_t *out_buf,
    size_t max_bytes
);

typedef struct {
    int title_index;
    int vts_number;
    int vts_ttn;
    uint32_t first_sector;
    uint32_t last_sector;
    uint64_t total_sectors;
    uint64_t cell_hash;
} vobsmith_title_layout_t;

/// Inspects VIDEO_TS.IFO and each VTS IFO to populate physical sector/cell metadata
/// for up to `max_entries` titles. Returns the number of entries populated, or -1 on error.
int vobsmith_inspect_dvd_layout(
    const char *dvd_path,
    vobsmith_title_layout_t *out_entries,
    int max_entries
);

/// Callback invoked for each decoded VobSub cue bitmap (8-bit grayscale: 0=black text, 255=white bg).
typedef void (*vobsmith_spu_callback_t)(
    void *user_data,
    double start_seconds,
    double end_seconds,
    int width,
    int height,
    const uint8_t *gray_pixels
);

/// Extracts and decodes all VobSub subtitle cues for a 1-based DVD title and 1-based subtitle track.
/// Returns the number of cues emitted, or -1 on error.
int vobsmith_extract_vobsub_cues(
    const char *dvd_path,
    int title_num,
    int subtitle_track_1based,
    vobsmith_spu_callback_t callback,
    void *user_data
);

typedef struct {
    uint64_t total_sectors;
    int audio_count;
    char audio_langs[8][4];
    int audio_is_lpcm[8];     /* 1 if DVD LPCM (audio_format == 4), 0 otherwise */
    int audio_bit_depth[8];   /* 16, 20, or 24 for LPCM tracks */
    int subtitle_count;
    char subtitle_langs[32][4];
    uint32_t palette[16]; /* 0x00RRGGBB converted from PGC YCbCr palette */
    int has_palette;
} vobsmith_remux_info_t;

/// Callback receiving chunks of raw decrypted MPEG-2 PS (VOB) bytes for lossless remuxing.
/// Return 0 to continue, non-zero to abort.
typedef int (*vobsmith_remux_write_cb_t)(
    void *user_data,
    const uint8_t *data,
    size_t len,
    uint64_t sectors_done,
    uint64_t total_sectors
);

/// Inspects remux metadata (total sectors for [start_chapter..end_chapter], IFO language codes,
/// and RGB VobSub palette) for a 1-based DVD title. Pass 0 for start/end_chapter to select full title.
/// Returns 0 on success, -1 on error.
int vobsmith_get_remux_info(
    const char *dvd_path,
    int title_num,
    int start_chapter,
    int end_chapter,
    vobsmith_remux_info_t *out_info
);

/// Streams decrypted MPEG-2 PS blocks for [start_chapter..end_chapter] (1-based inclusive;
/// 0 means full title) to `write_cb`. Returns 0 on success, 1 if aborted by callback, -1 on error.
int vobsmith_stream_title_chapters(
    const char *dvd_path,
    int title_num,
    int start_chapter,
    int end_chapter,
    vobsmith_remux_write_cb_t write_cb,
    void *user_data
);

#ifdef __cplusplus
}
#endif

#endif /* VOBSMITH_BRIDGE_H */
