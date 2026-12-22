#include <metal_stdlib>
using namespace metal;

struct BgraNv12DiffParams {
    uint width;
    uint height;
    uint uv_width;
    uint uv_height;
    uint tile_cols;
    uint tile_rows;
    uint do_diff;
    uint has_skip;
};

struct TileClassifyParam {
    ushort x;
    ushort y;
    ushort w;
    ushort h;
    uint max_colors;
};

struct ClearCodecRectParam {
    ushort x;
    ushort y;
    ushort w;
    ushort h;
    uint out_offset;
};

static inline uint tile_edge(uint idx, uint size, uint count) {
    return (idx * size) / count;
}

static inline uint tile_of(uint pos, uint size, uint count) {
    uint c = (pos * count) / max(size, 1u);
    if (c >= count) c = count - 1u;
    while (c + 1u < count && tile_edge(c + 1u, size, count) <= pos) c++;
    while (c > 0u && tile_edge(c, size, count) > pos) c--;
    return c;
}

static inline uchar4 float4_to_u8(float4 v) {
    return uchar4(
        uchar(rint(clamp(v.r, 0.0f, 1.0f) * 255.0f)),
        uchar(rint(clamp(v.g, 0.0f, 1.0f) * 255.0f)),
        uchar(rint(clamp(v.b, 0.0f, 1.0f) * 255.0f)),
        uchar(rint(clamp(v.a, 0.0f, 1.0f) * 255.0f))
    );
}

static inline void check_pixel_diff(
    float4 cur,
    texture2d<float, access::read> prev_bgra,
    uint x,
    uint y,
    constant BgraNv12DiffParams &p,
    device const uchar *skip_mask,
    device atomic_uint *out_dirty
) {
    uint col = tile_of(x, p.width, p.tile_cols);
    uint row = tile_of(y, p.height, p.tile_rows);
    uint tidx = row * p.tile_cols + col;
    if (p.has_skip != 0u && skip_mask[tidx] != 0u) {
        return;
    }
    if (atomic_load_explicit(&out_dirty[tidx], memory_order_relaxed) != 0u) {
        return;
    }
    float4 prev = prev_bgra.read(uint2(x, y));
    if (any(float4_to_u8(cur) != float4_to_u8(prev))) {
        atomic_store_explicit(&out_dirty[tidx], 1u, memory_order_relaxed);
    }
}

// Kernel 1: Fused BGRA -> full-range BT.709 NV12 + 32x32 tile diff.
// Dispatched with 1 thread per 2x2 pixel block: gid = (cx, cy).
kernel void bgra_to_nv12_and_diff(
    texture2d<float, access::read> cur_bgra [[texture(0)]],
    texture2d<float, access::read> prev_bgra [[texture(1)]],
    texture2d<float, access::write> out_y [[texture(2)]],
    texture2d<float, access::write> out_uv [[texture(3)]],
    constant BgraNv12DiffParams &p [[buffer(0)]],
    device const uchar *skip_mask [[buffer(1)]],
    device atomic_uint *out_dirty [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint x0 = gid.x * 2u;
    uint y0 = gid.y * 2u;
    if (x0 >= p.width || y0 >= p.height) {
        return;
    }
    uint x1 = min(x0 + 1u, p.width - 1u);
    uint y1 = min(y0 + 1u, p.height - 1u);

    float4 p00 = cur_bgra.read(uint2(x0, y0));
    float4 p10 = (x0 + 1u < p.width) ? cur_bgra.read(uint2(x1, y0)) : p00;
    float4 p01 = (y0 + 1u < p.height) ? cur_bgra.read(uint2(x0, y1)) : p00;
    float4 p11 = (x0 + 1u < p.width && y0 + 1u < p.height)
        ? cur_bgra.read(uint2(x1, y1))
        : ((x0 + 1u < p.width) ? p10 : p01);

    const float KR = 0.2126f;
    const float KG = 0.7152f;
    const float KB = 0.0722f;

    float3 rgb00 = p00.rgb * 255.0f;
    float y00 = rint(clamp(KR * rgb00.r + KG * rgb00.g + KB * rgb00.b, 0.0f, 255.0f));
    out_y.write(float4(y00 / 255.0f, 0.0f, 0.0f, 1.0f), uint2(x0, y0));

    if (x0 + 1u < p.width) {
        float3 rgb10 = p10.rgb * 255.0f;
        float y10 = rint(clamp(KR * rgb10.r + KG * rgb10.g + KB * rgb10.b, 0.0f, 255.0f));
        out_y.write(float4(y10 / 255.0f, 0.0f, 0.0f, 1.0f), uint2(x1, y0));
    }
    if (y0 + 1u < p.height) {
        float3 rgb01 = p01.rgb * 255.0f;
        float y01 = rint(clamp(KR * rgb01.r + KG * rgb01.g + KB * rgb01.b, 0.0f, 255.0f));
        out_y.write(float4(y01 / 255.0f, 0.0f, 0.0f, 1.0f), uint2(x0, y1));
    }
    if (x0 + 1u < p.width && y0 + 1u < p.height) {
        float3 rgb11 = p11.rgb * 255.0f;
        float y11 = rint(clamp(KR * rgb11.r + KG * rgb11.g + KB * rgb11.b, 0.0f, 255.0f));
        out_y.write(float4(y11 / 255.0f, 0.0f, 0.0f, 1.0f), uint2(x1, y1));
    }

    if (gid.x < p.uv_width && gid.y < p.uv_height) {
        float3 avg = (p00.rgb + p10.rgb + p01.rgb + p11.rgb) * (255.0f * 0.25f);
        float luma = KR * avg.r + KG * avg.g + KB * avg.b;
        float cb = rint(clamp((avg.b - luma) / 1.8556f + 128.0f, 0.0f, 255.0f));
        float cr = rint(clamp((avg.r - luma) / 1.5748f + 128.0f, 0.0f, 255.0f));
        out_uv.write(float4(cb / 255.0f, cr / 255.0f, 0.0f, 1.0f), gid);
    }

    if (p.do_diff != 0u) {
        check_pixel_diff(p00, prev_bgra, x0, y0, p, skip_mask, out_dirty);
        if (x0 + 1u < p.width) {
            check_pixel_diff(p10, prev_bgra, x1, y0, p, skip_mask, out_dirty);
        }
        if (y0 + 1u < p.height) {
            check_pixel_diff(p01, prev_bgra, x0, y1, p, skip_mask, out_dirty);
        }
        if (x0 + 1u < p.width && y0 + 1u < p.height) {
            check_pixel_diff(p11, prev_bgra, x1, y1, p, skip_mask, out_dirty);
        }
    }
}

// Kernel 2: Parallel distinct-24-bit-color counter per tile (ClearCodec text vs photo).
// 1 threadgroup of 64 threads per tile.
// Output flags: 1 = text-like (distinct <= max_colors), 0 = photo, 2 = CPU fallback.
kernel void classify_text_tiles(
    texture2d<float, access::read> cur_bgra [[texture(0)]],
    device const TileClassifyParam *tiles [[buffer(0)]],
    device uchar *out_flags [[buffer(1)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]]
) {
    TileClassifyParam tile = tiles[tgid];
    if (tile.max_colors >= 1024u) {
        if (tid == 0u) {
            out_flags[tgid] = 2u;
        }
        return;
    }

    threadgroup atomic_uint table[2048];
    threadgroup atomic_uint distinct_count;

    for (uint i = tid; i < 2048u; i += 64u) {
        atomic_store_explicit(&table[i], 0xFFFFFFFFu, memory_order_relaxed);
    }
    if (tid == 0u) {
        atomic_store_explicit(&distinct_count, 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint w = uint(tile.w);
    uint h = uint(tile.h);
    uint total = w * h;
    uint last_c = 0xFFFFFFFFu;

    for (uint idx = tid; idx < total; idx += 64u) {
        if (atomic_load_explicit(&distinct_count, memory_order_relaxed) > tile.max_colors) {
            break;
        }
        uint px_x = uint(tile.x) + (idx % w);
        uint px_y = uint(tile.y) + (idx / w);
        float4 f = cur_bgra.read(uint2(px_x, px_y));
        uint r = uint(rint(clamp(f.r, 0.0f, 1.0f) * 255.0f));
        uint g = uint(rint(clamp(f.g, 0.0f, 1.0f) * 255.0f));
        uint b = uint(rint(clamp(f.b, 0.0f, 1.0f) * 255.0f));
        uint c = b | (g << 8) | (r << 16);
        if (c == last_c) {
            continue;
        }
        last_c = c;

        uint slot = ((c * 0x9E3779B1u) >> 8) & 2047u;
        for (uint probe = 0u; probe < 2048u; probe++) {
            uint cur = atomic_load_explicit(&table[slot], memory_order_relaxed);
            if (cur == c) {
                break;
            }
            if (cur == 0xFFFFFFFFu) {
                uint expected = 0xFFFFFFFFu;
                while (!atomic_compare_exchange_weak_explicit(
                    &table[slot], &expected, c,
                    memory_order_relaxed, memory_order_relaxed)) {
                    if (expected != 0xFFFFFFFFu) {
                        break;
                    }
                }
                if (expected == 0xFFFFFFFFu) {
                    atomic_fetch_add_explicit(&distinct_count, 1u, memory_order_relaxed);
                    break;
                }
                if (expected == c) {
                    break;
                }
            }
            slot = (slot + 1u) & 2047u;
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0u) {
        uint cnt = atomic_load_explicit(&distinct_count, memory_order_relaxed);
        out_flags[tgid] = (cnt <= tile.max_colors) ? 1u : 0u;
    }
}

static inline uint read_bgr24(texture2d<float, access::read> tex, uint x, uint y) {
    float4 f = tex.read(uint2(x, y));
    uint r = uint(rint(clamp(f.r, 0.0f, 1.0f) * 255.0f));
    uint g = uint(rint(clamp(f.g, 0.0f, 1.0f) * 255.0f));
    uint b = uint(rint(clamp(f.b, 0.0f, 1.0f) * 255.0f));
    return b | (g << 8) | (r << 16);
}

static inline uint rle_seg_bytes(uint len) {
    if (len < 0xFFu) return 4u;
    if (len < 0xFFFFu) return 6u;
    return 10u;
}

static inline uint emit_rle_seg(device uchar *out_data, uint dst, uint c, uint len) {
    out_data[dst + 0u] = uchar(c & 0xFFu);
    out_data[dst + 1u] = uchar((c >> 8) & 0xFFu);
    out_data[dst + 2u] = uchar((c >> 16) & 0xFFu);
    if (len < 0xFFu) {
        out_data[dst + 3u] = uchar(len);
        return dst + 4u;
    } else if (len < 0xFFFFu) {
        out_data[dst + 3u] = 0xFFu;
        out_data[dst + 4u] = uchar(len & 0xFFu);
        out_data[dst + 5u] = uchar((len >> 8) & 0xFFu);
        return dst + 6u;
    } else {
        out_data[dst + 3u] = 0xFFu;
        out_data[dst + 4u] = 0xFFu;
        out_data[dst + 5u] = 0xFFu;
        out_data[dst + 6u] = uchar(len & 0xFFu);
        out_data[dst + 7u] = uchar((len >> 8) & 0xFFu);
        out_data[dst + 8u] = uchar((len >> 16) & 0xFFu);
        out_data[dst + 9u] = uchar((len >> 24) & 0xFFu);
        return dst + 10u;
    }
}

// Kernel 3: ClearCodec Layer-1 Residual BGR RLE wire encoder (MS-RDPEGFX 2.2.4.1.1.1).
// 1 threadgroup of 64 threads per rectangle (requires rect.h in 1..64 and rect.w >= 1).
// Performs exact cross-row run merging so wire output is byte-identical to
// ironrdp_graphics::clearcodec::ClearCodecEncoder for rects with area > 1024 px.
kernel void clearcodec_encode_rects(
    texture2d<float, access::read> cur_bgra [[texture(0)]],
    device const ClearCodecRectParam *rects [[buffer(0)]],
    device uchar *out_data [[buffer(1)]],
    device uint *out_lengths [[buffer(2)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]]
) {
    ClearCodecRectParam rect = rects[tgid];
    uint w = uint(rect.w);
    uint h = uint(rect.h);
    if (w == 0u || h == 0u || h > 64u) {
        if (tid == 0u) {
            out_lengths[tgid] = 0u;
        }
        return;
    }

    threadgroup uint first_color[64];
    threadgroup uint first_len[64];
    threadgroup uint last_color[64];
    threadgroup uint last_len[64];
    threadgroup uint num_runs[64];
    threadgroup uint raw_bytes[64];
    threadgroup uint skip_first[64];
    threadgroup uint last_extra[64];
    threadgroup uint row_out_offset[64];

    // Pass 1: Each thread scans one row of the rectangle in parallel.
    if (tid < h) {
        uint y = uint(rect.y) + tid;
        uint cur_c = read_bgr24(cur_bgra, uint(rect.x), y);
        uint run_len = 1u;
        uint runs = 0u;
        uint bytes = 0u;

        for (uint col = 1u; col < w; col++) {
            uint c = read_bgr24(cur_bgra, uint(rect.x) + col, y);
            if (c == cur_c) {
                run_len++;
            } else {
                if (runs == 0u) {
                    first_color[tid] = cur_c;
                    first_len[tid] = run_len;
                }
                bytes += rle_seg_bytes(run_len);
                runs++;
                cur_c = c;
                run_len = 1u;
            }
        }
        if (runs == 0u) {
            first_color[tid] = cur_c;
            first_len[tid] = run_len;
        }
        last_color[tid] = cur_c;
        last_len[tid] = run_len;
        bytes += rle_seg_bytes(run_len);
        runs++;

        num_runs[tid] = runs;
        raw_bytes[tid] = bytes;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Cross-row merge + prefix sum + ClearCodec 14-byte header (thread 0).
    if (tid == 0u) {
        skip_first[0] = 0u;
        last_extra[0] = 0u;
        uint owner = 0u;
        uint owner_color = last_color[0];

        for (uint r = 1u; r < h; r++) {
            last_extra[r] = 0u;
            if (first_color[r] == owner_color) {
                skip_first[r] = 1u;
                last_extra[owner] += first_len[r];
                if (num_runs[r] > 1u) {
                    owner = r;
                    owner_color = last_color[r];
                }
            } else {
                skip_first[r] = 0u;
                owner = r;
                owner_color = last_color[r];
            }
        }

        uint off = 0u;
        for (uint r = 0u; r < h; r++) {
            row_out_offset[r] = off;
            uint b = raw_bytes[r];
            if (skip_first[r] != 0u) {
                b -= rle_seg_bytes(first_len[r]);
            }
            if (last_extra[r] != 0u) {
                b = b - rle_seg_bytes(last_len[r]) + rle_seg_bytes(last_len[r] + last_extra[r]);
            }
            off += b;
        }

        uint base = rect.out_offset;
        // flags=0, seq=0 (stamped later by stamp_clear_seq)
        out_data[base + 0u] = 0u;
        out_data[base + 1u] = 0u;
        // residualByteCount (LE u32)
        out_data[base + 2u] = uchar(off & 0xFFu);
        out_data[base + 3u] = uchar((off >> 8) & 0xFFu);
        out_data[base + 4u] = uchar((off >> 16) & 0xFFu);
        out_data[base + 5u] = uchar((off >> 24) & 0xFFu);
        // bandsByteCount = 0, subcodecByteCount = 0
        for (uint k = 6u; k < 14u; k++) {
            out_data[base + k] = 0u;
        }
        out_lengths[tgid] = 14u + off;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Pass 2: Each thread emits its row's final RLE segments in parallel.
    if (tid < h) {
        if (skip_first[tid] != 0u && num_runs[tid] == 1u) {
            return;
        }
        uint dst = rect.out_offset + 14u + row_out_offset[tid];
        uint y = uint(rect.y) + tid;
        uint cur_c = read_bgr24(cur_bgra, uint(rect.x), y);
        uint run_len = 1u;
        uint run_idx = 0u;

        for (uint col = 1u; col < w; col++) {
            uint c = read_bgr24(cur_bgra, uint(rect.x) + col, y);
            if (c == cur_c) {
                run_len++;
            } else {
                if (!(run_idx == 0u && skip_first[tid] != 0u)) {
                    dst = emit_rle_seg(out_data, dst, cur_c, run_len);
                }
                run_idx++;
                cur_c = c;
                run_len = 1u;
            }
        }
        emit_rle_seg(out_data, dst, cur_c, run_len + last_extra[tid]);
    }
}
