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

#ifdef __cplusplus
}
#endif

#endif /* VOBSMITH_BRIDGE_H */
