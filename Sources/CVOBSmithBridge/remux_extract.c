#include "vobsmith_bridge.h"

#include <dvdread/dvd_reader.h>
#include <dvdread/ifo_read.h>
#include <dvdread/ifo_types.h>

#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define DVD_SECTOR_SIZE 2048
#define REMUX_CHUNK_SECTORS 128

static int clamp_u8(int v) {
    if (v < 0) return 0;
    if (v > 255) return 255;
    return v;
}

static uint32_t ycbcr_to_rgb24(uint32_t entry) {
    int y  = (int)((entry >> 16) & 0xFF);
    int cr = (int)((entry >> 8) & 0xFF) - 128;
    int cb = (int)(entry & 0xFF) - 128;
    int r = clamp_u8((int)((double)y + 1.402 * (double)cr + 0.5));
    int g = clamp_u8((int)((double)y - 0.344136 * (double)cb - 0.714136 * (double)cr + 0.5));
    int b = clamp_u8((int)((double)y + 1.772 * (double)cb + 0.5));
    return ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
}

static void decode_lang_code(uint16_t code, char out[4]) {
    char c1 = (char)((code >> 8) & 0xFF);
    char c2 = (char)(code & 0xFF);
    if (c1 >= 'a' && c1 <= 'z' && c2 >= 'a' && c2 <= 'z') {
        out[0] = c1;
        out[1] = c2;
        out[2] = '\0';
        out[3] = '\0';
    } else if (c1 >= 'A' && c1 <= 'Z' && c2 >= 'A' && c2 <= 'Z') {
        out[0] = (char)(c1 - 'A' + 'a');
        out[1] = (char)(c2 - 'A' + 'a');
        out[2] = '\0';
        out[3] = '\0';
    } else {
        out[0] = '\0';
        out[1] = '\0';
        out[2] = '\0';
        out[3] = '\0';
    }
}

typedef struct {
    dvd_reader_t *dvd;
    ifo_handle_t *vmg;
    ifo_handle_t *vts;
    pgc_t *pgc;
    int title_set_nr;
    int start_cell;         /* 0-based inclusive */
    int end_cell_exclusive; /* 0-based exclusive */
    uint64_t total_sectors;
} remux_ctx_t;

static void remux_ctx_close(remux_ctx_t *ctx) {
    if (!ctx) return;
    if (ctx->vts) ifoClose(ctx->vts);
    if (ctx->vmg) ifoClose(ctx->vmg);
    if (ctx->dvd) DVDClose(ctx->dvd);
    memset(ctx, 0, sizeof(*ctx));
}

static int remux_ctx_open(
    remux_ctx_t *ctx,
    const char *dvd_path,
    int title_num,
    int start_chapter,
    int end_chapter
) {
    memset(ctx, 0, sizeof(*ctx));
    if (!dvd_path || dvd_path[0] == '\0' || title_num < 1) {
        return -1;
    }

    ctx->dvd = DVDOpen(dvd_path);
    if (!ctx->dvd) return -1;

    ctx->vmg = ifoOpen(ctx->dvd, 0);
    if (!ctx->vmg || !ctx->vmg->tt_srpt || title_num > ctx->vmg->tt_srpt->nr_of_srpts) {
        remux_ctx_close(ctx);
        return -1;
    }

    title_info_t tinfo = ctx->vmg->tt_srpt->title[title_num - 1];
    ctx->title_set_nr = tinfo.title_set_nr;

    ctx->vts = ifoOpen(ctx->dvd, tinfo.title_set_nr);
    if (!ctx->vts || !ctx->vts->vts_ptt_srpt || !ctx->vts->vts_pgcit) {
        remux_ctx_close(ctx);
        return -1;
    }

    if (tinfo.vts_ttn < 1 || tinfo.vts_ttn > ctx->vts->vts_ptt_srpt->nr_of_srpts) {
        remux_ctx_close(ctx);
        return -1;
    }

    ttu_t *ttu = &ctx->vts->vts_ptt_srpt->title[tinfo.vts_ttn - 1];
    if (ttu->nr_of_ptts < 1 || !ttu->ptt) {
        remux_ctx_close(ctx);
        return -1;
    }

    int pgcn = ttu->ptt[0].pgcn;
    if (pgcn < 1 || pgcn > ctx->vts->vts_pgcit->nr_of_pgci_srp) {
        remux_ctx_close(ctx);
        return -1;
    }

    pgc_t *pgc = ctx->vts->vts_pgcit->pgci_srp[pgcn - 1].pgc;
    if (!pgc || pgc->nr_of_cells < 1 || !pgc->cell_playback) {
        remux_ctx_close(ctx);
        return -1;
    }
    ctx->pgc = pgc;

    int start_cell = 0;
    int end_cell_exclusive = pgc->nr_of_cells;

    if (start_chapter > 0 || end_chapter > 0) {
        int s_ch = start_chapter > 0 ? start_chapter : 1;
        int e_ch = end_chapter > 0 ? end_chapter : ttu->nr_of_ptts;
        if (s_ch < 1) s_ch = 1;
        if (s_ch > ttu->nr_of_ptts) s_ch = ttu->nr_of_ptts;
        if (e_ch < s_ch) e_ch = s_ch;
        if (e_ch > ttu->nr_of_ptts) e_ch = ttu->nr_of_ptts;

        if (pgc->program_map && pgc->nr_of_programs > 0) {
            if (ttu->ptt[s_ch - 1].pgcn == pgcn) {
                int s_pgn = ttu->ptt[s_ch - 1].pgn;
                if (s_pgn >= 1 && s_pgn <= pgc->nr_of_programs) {
                    int c = (int)pgc->program_map[s_pgn - 1] - 1;
                    if (c >= 0 && c < pgc->nr_of_cells) {
                        start_cell = c;
                    }
                }
            }
            if (e_ch < ttu->nr_of_ptts && ttu->ptt[e_ch].pgcn == pgcn) {
                int next_pgn = ttu->ptt[e_ch].pgn;
                if (next_pgn >= 1 && next_pgn <= pgc->nr_of_programs) {
                    int c = (int)pgc->program_map[next_pgn - 1] - 1;
                    if (c > start_cell && c <= pgc->nr_of_cells) {
                        end_cell_exclusive = c;
                    }
                }
            }
        }
    }

    ctx->start_cell = start_cell;
    ctx->end_cell_exclusive = end_cell_exclusive;

    uint64_t total = 0;
    for (int i = start_cell; i < end_cell_exclusive; i++) {
        cell_playback_t *cp = &pgc->cell_playback[i];
        /* For multi-angle blocks (block_type == 1), keep only the first angle (block_mode == 1). */
        if (cp->block_type == 1 && cp->block_mode != 1) {
            continue;
        }
        if (cp->last_sector < cp->first_sector) {
            continue;
        }
        total += (uint64_t)(cp->last_sector - cp->first_sector) + 1;
    }

    if (total == 0) {
        remux_ctx_close(ctx);
        return -1;
    }

    ctx->total_sectors = total;
    return 0;
}

int vobsmith_get_remux_info(
    const char *dvd_path,
    int title_num,
    int start_chapter,
    int end_chapter,
    vobsmith_remux_info_t *out_info
) {
    if (!out_info) return -1;
    memset(out_info, 0, sizeof(*out_info));

    remux_ctx_t ctx;
    if (remux_ctx_open(&ctx, dvd_path, title_num, start_chapter, end_chapter) != 0) {
        return -1;
    }

    out_info->total_sectors = ctx.total_sectors;

    if (ctx.vts && ctx.vts->vtsi_mat) {
        int a_count = ctx.vts->vtsi_mat->nr_of_vts_audio_streams;
        if (a_count > 8) a_count = 8;
        out_info->audio_count = a_count;
        for (int i = 0; i < a_count; i++) {
            audio_attr_t attr = ctx.vts->vtsi_mat->vts_audio_attr[i];
            decode_lang_code(attr.lang_code, out_info->audio_langs[i]);
            if (attr.audio_format == 4) { /* DVD LPCM */
                out_info->audio_is_lpcm[i] = 1;
                switch (attr.quantization) {
                    case 1:  out_info->audio_bit_depth[i] = 20; break;
                    case 2:  out_info->audio_bit_depth[i] = 24; break;
                    default: out_info->audio_bit_depth[i] = 16; break;
                }
            }
        }

        int s_count = ctx.vts->vtsi_mat->nr_of_vts_subp_streams;
        if (s_count > 32) s_count = 32;
        out_info->subtitle_count = s_count;
        for (int i = 0; i < s_count; i++) {
            decode_lang_code(ctx.vts->vtsi_mat->vts_subp_attr[i].lang_code, out_info->subtitle_langs[i]);
        }
    }

    if (ctx.pgc) {
        int non_zero = 0;
        for (int i = 0; i < 16; i++) {
            out_info->palette[i] = ycbcr_to_rgb24(ctx.pgc->palette[i]);
            if (ctx.pgc->palette[i] != 0) non_zero = 1;
        }
        out_info->has_palette = non_zero;
    }

    remux_ctx_close(&ctx);
    return 0;
}

int vobsmith_stream_title_chapters(
    const char *dvd_path,
    int title_num,
    int start_chapter,
    int end_chapter,
    vobsmith_remux_write_cb_t write_cb,
    void *user_data
) {
    if (!write_cb) return -1;

    remux_ctx_t ctx;
    if (remux_ctx_open(&ctx, dvd_path, title_num, start_chapter, end_chapter) != 0) {
        return -1;
    }

    dvd_file_t *vob_file = DVDOpenFile(ctx.dvd, ctx.title_set_nr, DVD_READ_TITLE_VOBS);
    if (!vob_file) {
        remux_ctx_close(&ctx);
        return -1;
    }

    uint8_t *buf = (uint8_t *)malloc((size_t)REMUX_CHUNK_SECTORS * DVD_SECTOR_SIZE);
    if (!buf) {
        DVDCloseFile(vob_file);
        remux_ctx_close(&ctx);
        return -1;
    }

    uint64_t sectors_done = 0;
    int result = 0;

    for (int i = ctx.start_cell; i < ctx.end_cell_exclusive; i++) {
        cell_playback_t *cp = &ctx.pgc->cell_playback[i];
        if (cp->block_type == 1 && cp->block_mode != 1) {
            continue;
        }
        if (cp->last_sector < cp->first_sector) {
            continue;
        }

        uint32_t cur = cp->first_sector;
        uint32_t end = cp->last_sector;
        while (cur <= end) {
            uint32_t remaining = (end - cur) + 1;
            uint32_t chunk = remaining > REMUX_CHUNK_SECTORS ? REMUX_CHUNK_SECTORS : remaining;

            ssize_t read_blocks = DVDReadBlocks(vob_file, (int)cur, chunk, buf);
            if (read_blocks <= 0) {
                result = -1;
                goto cleanup;
            }

            sectors_done += (uint64_t)read_blocks;
            int cb_status = write_cb(
                user_data,
                buf,
                (size_t)read_blocks * DVD_SECTOR_SIZE,
                sectors_done,
                ctx.total_sectors
            );
            if (cb_status != 0) {
                result = 1; /* Aborted */
                goto cleanup;
            }

            cur += (uint32_t)read_blocks;
        }
    }

cleanup:
    free(buf);
    DVDCloseFile(vob_file);
    remux_ctx_close(&ctx);
    return result;
}
