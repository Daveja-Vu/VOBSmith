#include "vobsmith_bridge.h"

#include <dvdread/dvd_reader.h>
#include <dvdread/ifo_read.h>
#include <dvdread/ifo_types.h>

#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdio.h>

#define DVD_SECTOR_SIZE 2048
#define READAHEAD_SECTORS 64

typedef struct {
    uint32_t first_sector;
    uint32_t sector_count;
    uint64_t logical_start_sector;
} vobsmith_cell_range_t;

typedef struct {
    dvd_reader_t *dvd;
    ifo_handle_t *vmg;
    ifo_handle_t *vts;
    dvd_file_t *vob_file;

    vobsmith_cell_range_t *cells;
    int cell_count;
    uint64_t total_sectors;
    int64_t current_offset;

    /* Simple sector read-ahead cache */
    uint8_t *cache_buf;
    uint32_t cache_phys_start;
    uint32_t cache_sector_count;
} vobsmith_dvd_stream_t;

static void vobsmith_stream_free(vobsmith_dvd_stream_t *s) {
    if (!s) return;
    if (s->cache_buf) free(s->cache_buf);
    if (s->cells) free(s->cells);
    if (s->vob_file) DVDCloseFile(s->vob_file);
    if (s->vts) ifoClose(s->vts);
    if (s->vmg) ifoClose(s->vmg);
    if (s->dvd) DVDClose(s->dvd);
    free(s);
}

static int64_t vobsmith_size_fn(void *cookie) {
    vobsmith_dvd_stream_t *s = (vobsmith_dvd_stream_t *)cookie;
    if (!s) return MPV_ERROR_UNSUPPORTED;
    return (int64_t)(s->total_sectors * (uint64_t)DVD_SECTOR_SIZE);
}

static int64_t vobsmith_seek_fn(void *cookie, int64_t offset) {
    vobsmith_dvd_stream_t *s = (vobsmith_dvd_stream_t *)cookie;
    if (!s) return MPV_ERROR_GENERIC;
    int64_t total_bytes = (int64_t)(s->total_sectors * (uint64_t)DVD_SECTOR_SIZE);
    if (offset < 0) offset = 0;
    if (offset > total_bytes) offset = total_bytes;
    s->current_offset = offset;
    return s->current_offset;
}

static int find_cell_for_logical_sector(const vobsmith_dvd_stream_t *s, uint64_t logical_sector) {
    int lo = 0;
    int hi = s->cell_count - 1;
    while (lo <= hi) {
        int mid = lo + (hi - lo) / 2;
        uint64_t start = s->cells[mid].logical_start_sector;
        uint64_t end = start + s->cells[mid].sector_count;
        if (logical_sector < start) {
            hi = mid - 1;
        } else if (logical_sector >= end) {
            lo = mid + 1;
        } else {
            return mid;
        }
    }
    return -1;
}

static int64_t vobsmith_read_fn(void *cookie, char *buf, uint64_t nbytes) {
    vobsmith_dvd_stream_t *s = (vobsmith_dvd_stream_t *)cookie;
    if (!s || !buf) return -1;

    int64_t total_bytes = (int64_t)(s->total_sectors * (uint64_t)DVD_SECTOR_SIZE);
    if (s->current_offset >= total_bytes) {
        return 0; /* EOF */
    }

    uint64_t remaining_file = (uint64_t)(total_bytes - s->current_offset);
    if (nbytes > remaining_file) {
        nbytes = remaining_file;
    }

    uint64_t total_read = 0;
    while (total_read < nbytes) {
        uint64_t logical_sector = (uint64_t)s->current_offset / DVD_SECTOR_SIZE;
        uint32_t offset_in_sector = (uint32_t)((uint64_t)s->current_offset % DVD_SECTOR_SIZE);

        int cell_idx = find_cell_for_logical_sector(s, logical_sector);
        if (cell_idx < 0) {
            break;
        }

        const vobsmith_cell_range_t *cell = &s->cells[cell_idx];
        uint32_t sector_in_cell = (uint32_t)(logical_sector - cell->logical_start_sector);
        uint32_t phys_sector = cell->first_sector + sector_in_cell;
        uint32_t sectors_left_in_cell = cell->sector_count - sector_in_cell;

        /* Check if phys_sector is already in our read-ahead cache */
        if (s->cache_sector_count == 0 ||
            phys_sector < s->cache_phys_start ||
            phys_sector >= s->cache_phys_start + s->cache_sector_count) {
            uint32_t to_read = sectors_left_in_cell;
            if (to_read > READAHEAD_SECTORS) {
                to_read = READAHEAD_SECTORS;
            }
            ssize_t read_blocks = DVDReadBlocks(s->vob_file, (int)phys_sector, to_read, s->cache_buf);
            if (read_blocks <= 0) {
                return total_read > 0 ? (int64_t)total_read : -1;
            }
            s->cache_phys_start = phys_sector;
            s->cache_sector_count = (uint32_t)read_blocks;
        }

        uint32_t cache_index = phys_sector - s->cache_phys_start;
        uint32_t avail_sectors = s->cache_sector_count - cache_index;
        if (avail_sectors > sectors_left_in_cell) {
            avail_sectors = sectors_left_in_cell;
        }

        uint64_t avail_bytes = ((uint64_t)avail_sectors * DVD_SECTOR_SIZE) - offset_in_sector;
        uint64_t want = nbytes - total_read;
        uint64_t copy_len = want < avail_bytes ? want : avail_bytes;

        memcpy(
            buf + total_read,
            s->cache_buf + ((uint64_t)cache_index * DVD_SECTOR_SIZE) + offset_in_sector,
            (size_t)copy_len
        );

        total_read += copy_len;
        s->current_offset += (int64_t)copy_len;
    }

    return (int64_t)total_read;
}

static void vobsmith_close_fn(void *cookie) {
    vobsmith_stream_free((vobsmith_dvd_stream_t *)cookie);
}

static vobsmith_dvd_stream_t *vobsmith_open_title_stream(const char *dvd_path, int title_num) {
    if (!dvd_path || dvd_path[0] == '\0' || title_num < 1) {
        return NULL;
    }

    vobsmith_dvd_stream_t *s = (vobsmith_dvd_stream_t *)calloc(1, sizeof(vobsmith_dvd_stream_t));
    if (!s) return NULL;

    s->dvd = DVDOpen(dvd_path);
    if (!s->dvd) {
        vobsmith_stream_free(s);
        return NULL;
    }

    s->vmg = ifoOpen(s->dvd, 0);
    if (!s->vmg || !s->vmg->tt_srpt) {
        vobsmith_stream_free(s);
        return NULL;
    }

    if (title_num > s->vmg->tt_srpt->nr_of_srpts) {
        vobsmith_stream_free(s);
        return NULL;
    }

    title_info_t tinfo = s->vmg->tt_srpt->title[title_num - 1];
    s->vts = ifoOpen(s->dvd, tinfo.title_set_nr);
    if (!s->vts || !s->vts->vts_ptt_srpt || !s->vts->vts_pgcit) {
        vobsmith_stream_free(s);
        return NULL;
    }

    if (tinfo.vts_ttn < 1 || tinfo.vts_ttn > s->vts->vts_ptt_srpt->nr_of_srpts) {
        vobsmith_stream_free(s);
        return NULL;
    }

    ttu_t *ttu = &s->vts->vts_ptt_srpt->title[tinfo.vts_ttn - 1];
    if (ttu->nr_of_ptts < 1 || !ttu->ptt) {
        vobsmith_stream_free(s);
        return NULL;
    }

    int pgcn = ttu->ptt[0].pgcn;
    if (pgcn < 1 || pgcn > s->vts->vts_pgcit->nr_of_pgci_srp) {
        vobsmith_stream_free(s);
        return NULL;
    }

    pgc_t *pgc = s->vts->vts_pgcit->pgci_srp[pgcn - 1].pgc;
    if (!pgc || pgc->nr_of_cells < 1 || !pgc->cell_playback) {
        vobsmith_stream_free(s);
        return NULL;
    }

    s->vob_file = DVDOpenFile(s->dvd, tinfo.title_set_nr, DVD_READ_TITLE_VOBS);
    if (!s->vob_file) {
        vobsmith_stream_free(s);
        return NULL;
    }

    s->cells = (vobsmith_cell_range_t *)calloc((size_t)pgc->nr_of_cells, sizeof(vobsmith_cell_range_t));
    if (!s->cells) {
        vobsmith_stream_free(s);
        return NULL;
    }

    uint64_t logical_cursor = 0;
    int out_count = 0;
    for (int i = 0; i < pgc->nr_of_cells; i++) {
        cell_playback_t *cp = &pgc->cell_playback[i];
        /* For multi-angle blocks (block_type == 1), keep only the first angle (block_mode == 1). */
        if (cp->block_type == 1 && cp->block_mode != 1) {
            continue;
        }
        if (cp->last_sector < cp->first_sector) {
            continue;
        }
        uint32_t count = (cp->last_sector - cp->first_sector) + 1;
        s->cells[out_count].first_sector = cp->first_sector;
        s->cells[out_count].sector_count = count;
        s->cells[out_count].logical_start_sector = logical_cursor;
        logical_cursor += count;
        out_count++;
    }

    if (out_count == 0 || logical_cursor == 0) {
        vobsmith_stream_free(s);
        return NULL;
    }

    s->cell_count = out_count;
    s->total_sectors = logical_cursor;
    s->current_offset = 0;

    s->cache_buf = (uint8_t *)malloc((size_t)READAHEAD_SECTORS * DVD_SECTOR_SIZE);
    if (!s->cache_buf) {
        vobsmith_stream_free(s);
        return NULL;
    }

    return s;
}

static int vobsmith_open_fn(void *user_data, char *uri, mpv_stream_cb_info *info) {
    (void)user_data;
    if (!uri || !info) return MPV_ERROR_LOADING_FAILED;

    /* Expected format: vobsmith://<1-based-title>?path=<dvd_path> */
    const char *prefix = "vobsmith://";
    if (strncmp(uri, prefix, strlen(prefix)) != 0) {
        return MPV_ERROR_LOADING_FAILED;
    }

    const char *p = uri + strlen(prefix);
    int title_num = atoi(p);
    const char *path_marker = strstr(p, "?path=");
    if (title_num < 1 || !path_marker) {
        return MPV_ERROR_LOADING_FAILED;
    }
    const char *dvd_path = path_marker + strlen("?path=");
    if (dvd_path[0] == '\0') {
        return MPV_ERROR_LOADING_FAILED;
    }

    vobsmith_dvd_stream_t *s = vobsmith_open_title_stream(dvd_path, title_num);
    if (!s) {
        return MPV_ERROR_LOADING_FAILED;
    }

    info->cookie = s;
    info->read_fn = vobsmith_read_fn;
    info->seek_fn = vobsmith_seek_fn;
    info->size_fn = vobsmith_size_fn;
    info->close_fn = vobsmith_close_fn;
    return 0;
}

int64_t vobsmith_read_title_sample(
    const char *dvd_path,
    int title_num,
    double start_fraction,
    uint8_t *out_buf,
    size_t max_bytes
) {
    if (!dvd_path || !out_buf || max_bytes == 0) return -1;
    vobsmith_dvd_stream_t *s = vobsmith_open_title_stream(dvd_path, title_num);
    if (!s) return -1;

    if (start_fraction < 0.0) start_fraction = 0.0;
    if (start_fraction > 0.95) start_fraction = 0.95;

    uint64_t start_sector = (uint64_t)((double)s->total_sectors * start_fraction);
    s->current_offset = (int64_t)(start_sector * (uint64_t)DVD_SECTOR_SIZE);

    int64_t got = vobsmith_read_fn(s, (char *)out_buf, (uint64_t)max_bytes);
    vobsmith_stream_free(s);
    return got;
}

int vobsmith_inspect_dvd_layout(
    const char *dvd_path,
    vobsmith_title_layout_t *out_entries,
    int max_entries
) {
    if (!dvd_path || !out_entries || max_entries <= 0) return -1;

    dvd_reader_t *dvd = DVDOpen(dvd_path);
    if (!dvd) return -1;

    ifo_handle_t *vmg = ifoOpen(dvd, 0);
    if (!vmg || !vmg->tt_srpt) {
        if (vmg) ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    int total = vmg->tt_srpt->nr_of_srpts;
    if (total > max_entries) total = max_entries;

    for (int i = 0; i < total; i++) {
        title_info_t ti = vmg->tt_srpt->title[i];
        vobsmith_title_layout_t *e = &out_entries[i];
        memset(e, 0, sizeof(*e));
        e->title_index = i + 1;
        e->vts_number = ti.title_set_nr;
        e->vts_ttn = ti.vts_ttn;

        ifo_handle_t *vts = ifoOpen(dvd, ti.title_set_nr);
        if (!vts || !vts->vts_ptt_srpt || !vts->vts_pgcit) {
            if (vts) ifoClose(vts);
            continue;
        }
        if (ti.vts_ttn < 1 || ti.vts_ttn > vts->vts_ptt_srpt->nr_of_srpts) {
            ifoClose(vts);
            continue;
        }
        ttu_t *ttu = &vts->vts_ptt_srpt->title[ti.vts_ttn - 1];
        if (ttu->nr_of_ptts < 1 || !ttu->ptt) {
            ifoClose(vts);
            continue;
        }
        int pgcn = ttu->ptt[0].pgcn;
        if (pgcn < 1 || pgcn > vts->vts_pgcit->nr_of_pgci_srp) {
            ifoClose(vts);
            continue;
        }
        pgc_t *pgc = vts->vts_pgcit->pgci_srp[pgcn - 1].pgc;
        if (!pgc || pgc->nr_of_cells < 1 || !pgc->cell_playback) {
            ifoClose(vts);
            continue;
        }

        uint64_t hash = 1469598103934665603ULL;
        int first = 1;
        for (int c = 0; c < pgc->nr_of_cells; c++) {
            cell_playback_t *cp = &pgc->cell_playback[c];
            if (cp->block_type == 1 && cp->block_mode != 1) continue;
            if (cp->last_sector < cp->first_sector) continue;
            if (first) {
                e->first_sector = cp->first_sector;
                first = 0;
            }
            e->last_sector = cp->last_sector;
            e->total_sectors += (uint64_t)(cp->last_sector - cp->first_sector + 1);
            hash ^= (uint64_t)cp->first_sector;
            hash *= 1099511628211ULL;
            hash ^= (uint64_t)cp->last_sector;
            hash *= 1099511628211ULL;
        }
        e->cell_hash = hash;
        ifoClose(vts);
    }

    ifoClose(vmg);
    DVDClose(dvd);
    return total;
}

int vobsmith_register_dvd_stream(mpv_handle *mpv) {
    if (!mpv) return MPV_ERROR_INVALID_PARAMETER;
    return mpv_stream_cb_add_ro(mpv, "vobsmith", NULL, vobsmith_open_fn);
}

static void *vobsmith_get_proc_address(void *ctx, const char *name) {
    (void)ctx;
    void *handle = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL);
    if (!handle) return NULL;
    return dlsym(handle, name);
}

int vobsmith_create_gl_render_context(
    mpv_render_context **out_ctx,
    mpv_handle *mpv
) {
    if (!out_ctx || !mpv) return MPV_ERROR_INVALID_PARAMETER;

    mpv_opengl_init_params gl_init = {
        .get_proc_address = vobsmith_get_proc_address,
        .get_proc_address_ctx = NULL,
    };
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_OPENGL },
        { MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };
    return mpv_render_context_create(out_ctx, mpv, params);
}

void vobsmith_render_gl_frame(
    mpv_render_context *ctx,
    int fbo,
    int width,
    int height,
    int flip_y
) {
    if (!ctx) return;
    mpv_opengl_fbo mpfbo = {
        .fbo = fbo,
        .w = width,
        .h = height,
        .internal_format = 0
    };
    int flip = flip_y ? 1 : 0;
    int block_for_target_time = 0;
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_OPENGL_FBO, &mpfbo },
        { MPV_RENDER_PARAM_FLIP_Y, &flip },
        { MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target_time },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };
    mpv_render_context_render(ctx, params);
}
