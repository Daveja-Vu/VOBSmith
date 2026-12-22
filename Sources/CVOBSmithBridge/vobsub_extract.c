#include "vobsmith_bridge.h"

#include <dvdread/dvd_reader.h>
#include <dvdread/ifo_read.h>
#include <dvdread/ifo_types.h>
#include <dvdread/nav_read.h>

#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdio.h>

#define DVD_SECTOR_SIZE 2048
#define EXTRACT_CHUNK_SECTORS 64
#define MAX_SPU_SIZE 65536

static inline uint16_t rd16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static inline uint64_t parse_pes_pts(const uint8_t *p) {
    uint64_t pts = 0;
    pts |= ((uint64_t)(p[0] & 0x0E)) << 29;
    pts |= ((uint64_t)p[1]) << 22;
    pts |= ((uint64_t)(p[2] & 0xFE)) << 14;
    pts |= ((uint64_t)p[3]) << 7;
    pts |= ((uint64_t)(p[4] & 0xFE)) >> 1;
    return pts;
}

typedef struct {
    const uint8_t *buf;
    size_t len;
    size_t byte_pos;
    int high_nibble; /* 1 = next nibble is high 4 bits, 0 = low 4 bits */
} nibble_reader_t;

static inline int read_nibble(nibble_reader_t *r) {
    if (r->byte_pos >= r->len) return -1;
    uint8_t b = r->buf[r->byte_pos];
    if (r->high_nibble) {
        r->high_nibble = 0;
        return (b >> 4) & 0x0F;
    } else {
        r->high_nibble = 1;
        r->byte_pos++;
        return b & 0x0F;
    }
}

static inline void align_byte(nibble_reader_t *r) {
    if (!r->high_nibble) {
        r->high_nibble = 1;
        r->byte_pos++;
    }
}

static void decode_rle_field(
    const uint8_t *spu,
    size_t spu_len,
    size_t offset,
    uint8_t *idx_buf,
    int width,
    int height,
    int start_y
) {
    if (offset >= spu_len || width <= 0 || height <= 0) return;
    nibble_reader_t r = { spu, spu_len, offset, 1 };

    for (int y = start_y; y < height; y += 2) {
        int x = 0;
        while (x < width) {
            int n1 = read_nibble(&r);
            if (n1 < 0) return;
            int code = n1;
            int run = 0;
            int color = 0;

            if (code >= 4) {
                /* 4-bit code: 2 bits run (1..3), 2 bits color */
                run = code >> 2;
                color = code & 3;
            } else {
                int n2 = read_nibble(&r);
                if (n2 < 0) return;
                code = (code << 4) | n2;
                if (code >= 16) {
                    /* 8-bit code: 4 bits run (4..15), 2 bits color */
                    run = code >> 2;
                    color = code & 3;
                } else {
                    int n3 = read_nibble(&r);
                    if (n3 < 0) return;
                    code = (code << 4) | n3;
                    if (code >= 64) {
                        /* 12-bit code: 6 bits run (16..63), 2 bits color */
                        run = code >> 2;
                        color = code & 3;
                    } else {
                        int n4 = read_nibble(&r);
                        if (n4 < 0) return;
                        code = (code << 4) | n4;
                        /* 16-bit code: 8 bits run (0 = rest of line, 64..255), 2 bits color */
                        run = code >> 2;
                        color = code & 3;
                        if (run == 0) {
                            run = width - x;
                        }
                    }
                }
            }

            if (run <= 0) run = width - x;
            int end_x = x + run;
            if (end_x > width) end_x = width;
            uint8_t *row = idx_buf + (size_t)y * (size_t)width;
            for (int px = x; px < end_x; px++) {
                row[px] = (uint8_t)color;
            }
            x = end_x;
        }
        align_byte(&r);
    }
}

static void decode_and_emit_spu(
    const uint8_t *spu,
    size_t spu_len,
    double base_time_sec,
    const uint32_t palette[16],
    vobsmith_spu_callback_t callback,
    void *user_data,
    int *emitted_count
) {
    if (spu_len < 6) return;
    uint16_t dcsqt = rd16(spu + 2);
    if (dcsqt < 4 || dcsqt >= spu_len) return;

    int has_start = 0, has_stop = 0;
    uint16_t start_stm = 0, stop_stm = 0;
    uint8_t color_idx[4] = {0, 1, 2, 3};
    uint8_t alpha[4] = {0, 15, 15, 15};
    int x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    int has_area = 0, has_pxa = 0;
    uint16_t top_off = 0, bot_off = 0;

    size_t pos = dcsqt;
    int guard = 0;
    while (pos + 4 <= spu_len && guard++ < 64) {
        uint16_t stm = rd16(spu + pos);
        uint16_t next = rd16(spu + pos + 2);
        size_t cmd_pos = pos + 4;

        while (cmd_pos < spu_len) {
            uint8_t cmd = spu[cmd_pos++];
            if (cmd == 0xFF) break;
            switch (cmd) {
                case 0x00: /* FSTA_DSP (forced start) */
                case 0x01: /* STA_DSP */
                    if (!has_start) { has_start = 1; start_stm = stm; }
                    break;
                case 0x02: /* STP_DSP */
                    if (!has_stop) { has_stop = 1; stop_stm = stm; }
                    break;
                case 0x03: /* SET_COLOR */
                    if (cmd_pos + 2 > spu_len) goto done_dcsqt;
                    color_idx[3] = (spu[cmd_pos] >> 4) & 0x0F;
                    color_idx[2] = spu[cmd_pos] & 0x0F;
                    color_idx[1] = (spu[cmd_pos + 1] >> 4) & 0x0F;
                    color_idx[0] = spu[cmd_pos + 1] & 0x0F;
                    cmd_pos += 2;
                    break;
                case 0x04: /* SET_CONTR */
                    if (cmd_pos + 2 > spu_len) goto done_dcsqt;
                    alpha[3] = (spu[cmd_pos] >> 4) & 0x0F;
                    alpha[2] = spu[cmd_pos] & 0x0F;
                    alpha[1] = (spu[cmd_pos + 1] >> 4) & 0x0F;
                    alpha[0] = spu[cmd_pos + 1] & 0x0F;
                    cmd_pos += 2;
                    break;
                case 0x05: /* SET_DAREA */
                    if (cmd_pos + 6 > spu_len) goto done_dcsqt;
                    x1 = ((int)spu[cmd_pos] << 4) | (spu[cmd_pos + 1] >> 4);
                    x2 = (((int)(spu[cmd_pos + 1] & 0x0F)) << 8) | spu[cmd_pos + 2];
                    y1 = ((int)spu[cmd_pos + 3] << 4) | (spu[cmd_pos + 4] >> 4);
                    y2 = (((int)(spu[cmd_pos + 4] & 0x0F)) << 8) | spu[cmd_pos + 5];
                    has_area = 1;
                    cmd_pos += 6;
                    break;
                case 0x06: /* SET_DSPXA */
                    if (cmd_pos + 4 > spu_len) goto done_dcsqt;
                    top_off = rd16(spu + cmd_pos);
                    bot_off = rd16(spu + cmd_pos + 2);
                    has_pxa = 1;
                    cmd_pos += 4;
                    break;
                case 0x07: /* CHG_COLCON */
                    if (cmd_pos + 2 > spu_len) goto done_dcsqt;
                    {
                        uint16_t ext_len = rd16(spu + cmd_pos);
                        cmd_pos += (size_t)ext_len;
                    }
                    break;
                default:
                    goto done_dcsqt;
            }
        }

        if (next == pos || next >= spu_len) break;
        pos = next;
    }

done_dcsqt:
    if (!has_area || !has_pxa) return;
    int width = x2 - x1 + 1;
    int height = y2 - y1 + 1;
    if (width < 4 || height < 4 || width > 1920 || height > 1080) return;

    size_t npix = (size_t)width * (size_t)height;
    uint8_t *idx_buf = (uint8_t *)calloc(npix, 1);
    uint8_t *gray_buf = (uint8_t *)malloc(npix);
    if (!idx_buf || !gray_buf) {
        free(idx_buf);
        free(gray_buf);
        return;
    }

    decode_rle_field(spu, spu_len, top_off, idx_buf, width, height, 0);
    decode_rle_field(spu, spu_len, bot_off, idx_buf, width, height, 1);

    /* Count pixel usage per 2-bit index to distinguish text fill from outline/background */
    size_t hist[4] = {0, 0, 0, 0};
    for (size_t i = 0; i < npix; i++) {
        hist[idx_buf[i] & 3]++;
    }

    /* Map 2-bit colors to crisp dark-on-white grayscale for Apple Vision OCR.
       In standard DVD VobSub:
         - alpha == 0 is transparent background -> 255 (white)
         - highest luminance visible color is the glyph fill -> 0 (black)
         - darker visible colors (black outlines / shadows) -> light gray (210) or mid-gray
           so thick outlines don't merge adjacent letters together.
       If all visible colors are dark (rare dark-text subtitles), treat all visible as black. */
    int max_y = -1;
    int min_y = 256;
    int visible_colors = 0;
    int lum[4] = {0, 0, 0, 0};
    for (int k = 0; k < 4; k++) {
        if (alpha[k] > 0 && hist[k] > 0) {
            uint32_t entry = palette[color_idx[k] & 0x0F];
            int y = (int)((entry >> 16) & 0xFF);
            lum[k] = y;
            if (y > max_y) max_y = y;
            if (y < min_y) min_y = y;
            visible_colors++;
        }
    }

    if (visible_colors == 0) {
        free(idx_buf);
        free(gray_buf);
        return;
    }

    uint8_t lut[4] = {255, 255, 255, 255};
    for (int k = 0; k < 4; k++) {
        if (alpha[k] == 0) {
            lut[k] = 255;
        } else if (visible_colors == 1 || (max_y - min_y) < 35) {
            /* Single visible color (or uniform brightness): render all opaque pixels as dark text */
            lut[k] = (uint8_t)(255 - (alpha[k] * 255) / 15);
        } else {
            /* Multi-tone subtitle (fill + outline + antialias):
               brightest color = glyph fill (black), darkest = outline (faint gray/white) */
            double norm = (double)(lum[k] - min_y) / (double)(max_y - min_y);
            if (norm >= 0.55) {
                /* Glyph body or bright antialias */
                int darkness = (int)(norm * ((double)alpha[k] / 15.0) * 255.0);
                if (darkness > 255) darkness = 255;
                lut[k] = (uint8_t)(255 - darkness);
            } else {
                /* Outline / drop shadow -> keep very light so letters stay crisp and separated */
                lut[k] = 240;
            }
        }
    }

    /* Crop tightly to non-white pixels so empty margins don't waste OCR area */
    int min_x = width, max_x = -1, min_yy = height, max_yy = -1;
    for (int y = 0; y < height; y++) {
        const uint8_t *irow = idx_buf + (size_t)y * (size_t)width;
        uint8_t *grow = gray_buf + (size_t)y * (size_t)width;
        for (int x = 0; x < width; x++) {
            uint8_t g = lut[irow[x] & 3];
            grow[x] = g;
            if (g < 220) {
                if (x < min_x) min_x = x;
                if (x > max_x) max_x = x;
                if (y < min_yy) min_yy = y;
                if (y > max_yy) max_yy = y;
            }
        }
    }

    if (max_x > min_x && max_yy > min_yy) {
        int cw = max_x - min_x + 1;
        int ch = max_yy - min_yy + 1;
        uint8_t *cropped = (uint8_t *)malloc((size_t)cw * (size_t)ch);
        if (cropped) {
            for (int y = 0; y < ch; y++) {
                memcpy(
                    cropped + (size_t)y * (size_t)cw,
                    gray_buf + (size_t)(min_yy + y) * (size_t)width + min_x,
                    (size_t)cw
                );
            }
            double start_sec = base_time_sec + ((double)start_stm * 1024.0 / 90000.0);
            double end_sec = has_stop
                ? (base_time_sec + ((double)stop_stm * 1024.0 / 90000.0))
                : (start_sec + 4.0);
            if (end_sec <= start_sec + 0.1) {
                end_sec = start_sec + 2.5;
            }
            callback(user_data, start_sec, end_sec, cw, ch, cropped);
            (*emitted_count)++;
            free(cropped);
        }
    }

    free(idx_buf);
    free(gray_buf);
}

int vobsmith_extract_vobsub_cues(
    const char *dvd_path,
    int title_num,
    int subtitle_track_1based,
    vobsmith_spu_callback_t callback,
    void *user_data
) {
    if (!dvd_path || title_num < 1 || subtitle_track_1based < 1 || !callback) return -1;

    dvd_reader_t *dvd = DVDOpen(dvd_path);
    if (!dvd) return -1;

    ifo_handle_t *vmg = ifoOpen(dvd, 0);
    if (!vmg || !vmg->tt_srpt || title_num > vmg->tt_srpt->nr_of_srpts) {
        if (vmg) ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    title_info_t tinfo = vmg->tt_srpt->title[title_num - 1];
    ifo_handle_t *vts = ifoOpen(dvd, tinfo.title_set_nr);
    if (!vts || !vts->vts_ptt_srpt || !vts->vts_pgcit ||
        tinfo.vts_ttn < 1 || tinfo.vts_ttn > vts->vts_ptt_srpt->nr_of_srpts) {
        if (vts) ifoClose(vts);
        ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    ttu_t *ttu = &vts->vts_ptt_srpt->title[tinfo.vts_ttn - 1];
    if (ttu->nr_of_ptts < 1 || !ttu->ptt) {
        ifoClose(vts);
        ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    int pgcn = ttu->ptt[0].pgcn;
    if (pgcn < 1 || pgcn > vts->vts_pgcit->nr_of_pgci_srp) {
        ifoClose(vts);
        ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    pgc_t *pgc = vts->vts_pgcit->pgci_srp[pgcn - 1].pgc;
    if (!pgc || pgc->nr_of_cells < 1 || !pgc->cell_playback) {
        ifoClose(vts);
        ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    /* Resolve physical VobSub substream ID (0x20..0x3F) from PGC subp_control */
    int track_idx = subtitle_track_1based - 1;
    uint8_t target_substream = (uint8_t)(0x20 + (track_idx & 0x1F));
    if (track_idx < 32) {
        uint32_t ctrl = pgc->subp_control[track_idx];
        if (ctrl & 0x80000000U) {
            int is_wide = (vts->vtsi_mat && vts->vtsi_mat->vts_video_attr.display_aspect_ratio == 3);
            uint8_t sid = is_wide ? (uint8_t)((ctrl >> 16) & 0x1F) : (uint8_t)((ctrl >> 24) & 0x1F);
            target_substream = (uint8_t)(0x20 + sid);
        }
    }

    dvd_file_t *vob = DVDOpenFile(dvd, tinfo.title_set_nr, DVD_READ_TITLE_VOBS);
    if (!vob) {
        ifoClose(vts);
        ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    uint8_t *chunk = (uint8_t *)malloc((size_t)EXTRACT_CHUNK_SECTORS * DVD_SECTOR_SIZE);
    uint8_t *spu_buf = (uint8_t *)malloc(MAX_SPU_SIZE);
    if (!chunk || !spu_buf) {
        free(chunk);
        free(spu_buf);
        DVDCloseFile(vob);
        ifoClose(vts);
        ifoClose(vmg);
        DVDClose(dvd);
        return -1;
    }

    size_t spu_pos = 0;
    size_t spu_expected = 0;
    double spu_base_sec = 0.0;

    /* Track continuous title time across cell/VOBU PTS discontinuities using PCI NAV packs */
    double elapsed_sec = 0.0;
    uint32_t cur_vobu_s_ptm = 0;
    int have_vobu_ptm = 0;
    int emitted = 0;

    for (int c = 0; c < pgc->nr_of_cells; c++) {
        cell_playback_t *cp = &pgc->cell_playback[c];
        if (cp->block_type == 1 && cp->block_mode != 1) continue;
        if (cp->last_sector < cp->first_sector) continue;

        uint32_t sec = cp->first_sector;
        uint32_t end_sec = cp->last_sector;
        while (sec <= end_sec) {
            uint32_t to_read = (end_sec - sec) + 1;
            if (to_read > EXTRACT_CHUNK_SECTORS) to_read = EXTRACT_CHUNK_SECTORS;
            ssize_t got = DVDReadBlocks(vob, (int)sec, to_read, chunk);
            if (got <= 0) break;

            for (ssize_t b = 0; b < got; b++) {
                const uint8_t *s = chunk + (size_t)b * DVD_SECTOR_SIZE;
                /* Verify MPEG-2 PS pack header 00 00 01 BA */
                if (s[0] != 0x00 || s[1] != 0x00 || s[2] != 0x01 || s[3] != 0xBA) continue;

                /* NAV pack PCI at offset 0x26 (00 00 01 BF) updates title timeline */
                if (s[0x26] == 0x00 && s[0x27] == 0x00 && s[0x28] == 0x01 && s[0x29] == 0xBF) {
                    pci_t pci;
                    navRead_PCI(&pci, (uint8_t *)(s + 0x2D));
                    if (have_vobu_ptm) {
                        uint32_t prev_end = cur_vobu_s_ptm;
                        /* Accumulate duration of previous VOBU if sequential, else add previous VOBU length */
                        (void)prev_end;
                    }
                    if (pci.pci_gi.vobu_e_ptm > pci.pci_gi.vobu_s_ptm) {
                        if (!have_vobu_ptm) {
                            cur_vobu_s_ptm = pci.pci_gi.vobu_s_ptm;
                            have_vobu_ptm = 1;
                        } else {
                            /* Check if PTS jumped backward or forward discontinuously */
                            if (pci.pci_gi.vobu_s_ptm < cur_vobu_s_ptm ||
                                (pci.pci_gi.vobu_s_ptm - cur_vobu_s_ptm) > 900000) {
                                /* Discontinuity: keep elapsed_sec as-is, reset base PTM */
                                cur_vobu_s_ptm = pci.pci_gi.vobu_s_ptm;
                            } else {
                                elapsed_sec += (double)(pci.pci_gi.vobu_s_ptm - cur_vobu_s_ptm) / 90000.0;
                                cur_vobu_s_ptm = pci.pci_gi.vobu_s_ptm;
                            }
                        }
                    }
                    continue;
                }

                /* Parse PES header right after pack header */
                size_t pack_stuffing = s[13] & 0x07;
                size_t pes_off = 14 + pack_stuffing;
                if (pes_off + 9 >= DVD_SECTOR_SIZE) continue;
                if (s[pes_off] != 0x00 || s[pes_off + 1] != 0x00 ||
                    s[pes_off + 2] != 0x01 || s[pes_off + 3] != 0xBD) {
                    continue;
                }

                uint16_t pes_len = rd16(s + pes_off + 4);
                size_t pes_end = pes_off + 6 + pes_len;
                if (pes_end > DVD_SECTOR_SIZE) pes_end = DVD_SECTOR_SIZE;

                uint8_t pts_flags = s[pes_off + 7];
                uint8_t hdr_len = s[pes_off + 8];
                size_t payload_off = pes_off + 9 + hdr_len;
                if (payload_off + 1 >= pes_end) continue;

                uint8_t substream = s[payload_off];
                if (substream != target_substream) continue;

                int has_pts = (pts_flags & 0x80) != 0 && hdr_len >= 5;
                uint64_t pts_ticks = has_pts ? parse_pes_pts(s + pes_off + 9) : 0;

                const uint8_t *data = s + payload_off + 1;
                size_t data_len = pes_end - (payload_off + 1);
                if (data_len == 0) continue;

                if (spu_pos == 0) {
                    if (data_len < 4) continue;
                    spu_expected = rd16(data);
                    if (spu_expected < 6 || spu_expected > MAX_SPU_SIZE) {
                        spu_expected = 0;
                        continue;
                    }
                    if (has_pts && have_vobu_ptm && pts_ticks >= cur_vobu_s_ptm &&
                        (pts_ticks - cur_vobu_s_ptm) < 900000) {
                        spu_base_sec = elapsed_sec + (double)(pts_ticks - cur_vobu_s_ptm) / 90000.0;
                    } else {
                        spu_base_sec = elapsed_sec;
                    }
                }

                size_t copy_len = data_len;
                if (spu_pos + copy_len > spu_expected) {
                    copy_len = spu_expected - spu_pos;
                }
                memcpy(spu_buf + spu_pos, data, copy_len);
                spu_pos += copy_len;

                if (spu_pos >= spu_expected && spu_expected > 0) {
                    decode_and_emit_spu(
                        spu_buf,
                        spu_expected,
                        spu_base_sec,
                        pgc->palette,
                        callback,
                        user_data,
                        &emitted
                    );
                    spu_pos = 0;
                    spu_expected = 0;
                }
            }

            sec += (uint32_t)got;
        }
    }

    free(chunk);
    free(spu_buf);
    DVDCloseFile(vob);
    ifoClose(vts);
    ifoClose(vmg);
    DVDClose(dvd);
    return emitted;
}
