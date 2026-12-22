//! Metal GPU compute offload (macOS only):
//! - Fused BGRA → full-range BT.709 NV12 (`420f`) + 32×32 tile diff (`convert_and_diff`)
//! - Parallel ClearCodec text-vs-photo tile classification (`classify_tiles`)
//! - Parallel ClearCodec Layer-1 Residual BGR RLE wire encoding (`encode_clearcodec_rects`)
//!
//! Enabled by default on macOS; set `METAL_GPU=0` in `config.env` (or
//! `MACRDP_METAL_GPU=0` in the environment) to fall back to the CPU paths.
//! Any runtime failure transparently falls back to CPU so encoding never breaks.

#![cfg(target_os = "macos")]

use std::ffi::{c_char, c_void, CStr};
use std::ptr;
use std::sync::{Mutex, OnceLock};

use anyhow::{bail, Result};

use crate::refine::{TileGrid, TileRect, GLYPH_MAX_PIXELS};

#[repr(C)]
#[derive(Clone, Copy)]
struct TileClassifyParam {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    max_colors: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct ClearCodecRectParam {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    out_offset: u32,
}

const MSL_SHADER_SOURCE: &str = include_str!("metal_gpu.metal");

extern "C" {
    fn macrdp_metal_create(
        msl_src: *const c_char,
        msl_len: usize,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> *mut c_void;
    fn macrdp_metal_destroy(handle: *mut c_void);
    fn macrdp_metal_device_name(handle: *mut c_void, out_buf: *mut c_char, out_cap: usize);
    fn macrdp_metal_bgra_to_nv12_and_diff(
        handle: *mut c_void,
        cur_pb: *const c_void,
        prev_pb: *const c_void,
        tile_cols: u32,
        tile_rows: u32,
        skip_mask: *const u8,
        out_dirty: *mut u8,
        out_nv12_pb: *mut *const c_void,
    ) -> i32;
    fn macrdp_metal_classify_tiles(
        handle: *mut c_void,
        cur_pb: *const c_void,
        tiles: *const TileClassifyParam,
        num_tiles: usize,
        out_flags: *mut u8,
    ) -> i32;
    fn macrdp_metal_clearcodec_encode(
        handle: *mut c_void,
        cur_pb: *const c_void,
        rects: *const ClearCodecRectParam,
        num_rects: usize,
        total_out_cap: usize,
        out_data: *mut u8,
        out_lengths: *mut u32,
    ) -> i32;
    fn CFRelease(cf: *const c_void);
}

/// Owned, `+1`-retained full-range NV12 (`420f`) `CVPixelBufferRef` produced
/// from the Metal GPU pixel buffer pool. Released back to the pool on drop
/// (VideoToolbox retains it independently during `VTCompressionSessionEncodeFrame`).
pub struct MetalNv12Buffer {
    ptr: *const c_void,
}

impl MetalNv12Buffer {
    pub fn as_ptr(&self) -> *const c_void {
        self.ptr
    }
}

impl Drop for MetalNv12Buffer {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { CFRelease(self.ptr) };
        }
    }
}

unsafe impl Send for MetalNv12Buffer {}

/// Whether Metal GPU offload is enabled (`MACRDP_METAL_GPU`, default ON).
pub fn is_enabled() -> bool {
    !matches!(
        std::env::var("MACRDP_METAL_GPU").as_deref(),
        Ok("0") | Ok("false") | Ok("FALSE") | Ok("off") | Ok("OFF")
    )
}

struct MetalContext {
    handle: *mut c_void,
}

impl Drop for MetalContext {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe { macrdp_metal_destroy(self.handle) };
        }
    }
}

unsafe impl Send for MetalContext {}

static METAL_CTX: OnceLock<Option<Mutex<MetalContext>>> = OnceLock::new();

fn context() -> Option<&'static Mutex<MetalContext>> {
    if !is_enabled() {
        return None;
    }
    METAL_CTX
        .get_or_init(|| {
            let mut err_buf = [0 as c_char; 256];
            let handle = unsafe {
                macrdp_metal_create(
                    MSL_SHADER_SOURCE.as_ptr() as *const c_char,
                    MSL_SHADER_SOURCE.len(),
                    err_buf.as_mut_ptr(),
                    err_buf.len(),
                )
            };
            if handle.is_null() {
                let msg = unsafe { CStr::from_ptr(err_buf.as_ptr()) }.to_string_lossy();
                tracing::warn!(error = %msg, "Metal GPU init failed — falling back to CPU");
                return None;
            }
            let mut name_buf = [0 as c_char; 128];
            unsafe { macrdp_metal_device_name(handle, name_buf.as_mut_ptr(), name_buf.len()) };
            let name = unsafe { CStr::from_ptr(name_buf.as_ptr()) }.to_string_lossy();
            tracing::info!(
                device = %name,
                "Metal GPU compute enabled (NV12 conversion + tile diff + ClearCodec)"
            );
            Some(Mutex::new(MetalContext { handle }))
        })
        .as_ref()
}

/// Convert an IOSurface-backed BGRA `CVPixelBufferRef` to full-range BT.709
/// NV12 (`420f`) on the Metal GPU without locking or copying on CPU.
pub fn convert_bgra_to_nv12(cur_pb: *const c_void) -> Result<MetalNv12Buffer> {
    let Some(lock) = context() else {
        bail!("Metal GPU unavailable");
    };
    let guard = lock.lock().unwrap();
    let mut out_pb: *const c_void = ptr::null();
    let rc = unsafe {
        macrdp_metal_bgra_to_nv12_and_diff(
            guard.handle,
            cur_pb,
            ptr::null(),
            0,
            0,
            ptr::null(),
            ptr::null_mut(),
            &mut out_pb,
        )
    };
    if rc != 0 || out_pb.is_null() {
        bail!("macrdp_metal_bgra_to_nv12_and_diff(convert) failed: {rc}");
    }
    Ok(MetalNv12Buffer { ptr: out_pb })
}

/// Fused GPU BGRA → full-range BT.709 NV12 conversion + 32×32 tile diff against
/// `prev_pb` (skipping tiles set in `skip`). If `prev_pb` is null or has
/// different dimensions, converts to NV12 and marks all tiles changed.
pub fn convert_bgra_to_nv12_and_diff(
    cur_pb: *const c_void,
    prev_pb: Option<*const c_void>,
    width: u32,
    height: u32,
    skip: &TileGrid,
) -> Result<(MetalNv12Buffer, TileGrid)> {
    let Some(lock) = context() else {
        bail!("Metal GPU unavailable");
    };
    let mut grid = TileGrid::new(width, height);
    let (cols, rows) = grid.cols_rows();
    let tile_count = (cols * rows) as usize;

    let Some(prev_ptr) = prev_pb else {
        let nv12 = convert_bgra_to_nv12(cur_pb)?;
        grid.mark_all();
        return Ok((nv12, grid));
    };

    let skip_bytes: Option<Vec<u8>> = if skip.cols_rows() == (cols, rows) {
        let mut v = Vec::with_capacity(tile_count);
        for r in 0..rows {
            for c in 0..cols {
                v.push(u8::from(skip.is_set(c, r)));
            }
        }
        Some(v)
    } else {
        None
    };

    let mut dirty = vec![0u8; tile_count];
    let mut out_pb: *const c_void = ptr::null();
    let rc = {
        let guard = lock.lock().unwrap();
        unsafe {
            macrdp_metal_bgra_to_nv12_and_diff(
                guard.handle,
                cur_pb,
                prev_ptr,
                cols,
                rows,
                skip_bytes.as_ref().map_or(ptr::null(), |v| v.as_ptr()),
                dirty.as_mut_ptr(),
                &mut out_pb,
            )
        }
    };
    if rc == -5 {
        // `prev_pb` had different dimensions (e.g. right after live resize):
        // convert `cur_pb` alone and mark all tiles changed, matching CPU diff_frames.
        let nv12 = convert_bgra_to_nv12(cur_pb)?;
        grid.mark_all();
        return Ok((nv12, grid));
    }
    if rc != 0 || out_pb.is_null() {
        bail!("macrdp_metal_bgra_to_nv12_and_diff failed: {rc}");
    }
    grid.set_from_flags(&dirty);
    Ok((MetalNv12Buffer { ptr: out_pb }, grid))
}

/// GPU classification result for a tile: `Some(true)` = text-like, `Some(false)` = photo,
/// `None` = exceeded GPU hash table capacity (caller should fall back to CPU).
pub fn classify_text_tiles(
    cur_pb: *const c_void,
    rects: &[TileRect],
    color_share: usize,
) -> Result<Vec<Option<bool>>> {
    if rects.is_empty() {
        return Ok(Vec::new());
    }
    let Some(lock) = context() else {
        bail!("Metal GPU unavailable");
    };
    let params: Vec<TileClassifyParam> = rects
        .iter()
        .map(|r| TileClassifyParam {
            x: r.x,
            y: r.y,
            w: r.w,
            h: r.h,
            max_colors: ((usize::from(r.w) * usize::from(r.h)) / color_share) as u32,
        })
        .collect();
    let mut flags = vec![0u8; params.len()];
    let rc = {
        let guard = lock.lock().unwrap();
        unsafe {
            macrdp_metal_classify_tiles(
                guard.handle,
                cur_pb,
                params.as_ptr(),
                params.len(),
                flags.as_mut_ptr(),
            )
        }
    };
    if rc != 0 {
        bail!("macrdp_metal_classify_tiles failed: {rc}");
    }
    Ok(flags
        .into_iter()
        .map(|f| match f {
            1 => Some(true),
            0 => Some(false),
            _ => None,
        })
        .collect())
}

/// Encode a batch of text rectangles into ClearCodec Layer-1 (Residual BGR RLE)
/// wire streams on the Metal GPU directly from `cur_pb`'s IOSurface texture.
/// Every rectangle must have `w >= 1`, `1 <= h <= 64`, and `w * h > GLYPH_MAX_PIXELS`
/// (guaranteed for all `TileGrid::runs_larger_than(GLYPH_MAX_PIXELS, ...)` runs).
pub fn encode_clearcodec_rects(cur_pb: *const c_void, rects: &[TileRect]) -> Result<Vec<Vec<u8>>> {
    if rects.is_empty() {
        return Ok(Vec::new());
    }
    let Some(lock) = context() else {
        bail!("Metal GPU unavailable");
    };

    // Strict upper bound per rect: 14-byte header + 4 bytes/pixel worst-case RLE.
    let mut params = Vec::with_capacity(rects.len());
    let mut total_cap: usize = 0;
    for r in rects {
        if r.w == 0
            || r.h == 0
            || r.h > 64
            || u32::from(r.w) * u32::from(r.h) <= GLYPH_MAX_PIXELS
        {
            bail!(
                "rect {}x{} unsuitable for GPU ClearCodec residual encoder",
                r.w,
                r.h
            );
        }
        let max_bytes = 14usize + usize::from(r.w) * usize::from(r.h) * 4;
        let off = u32::try_from(total_cap).map_err(|_| anyhow::anyhow!("batch too large"))?;
        params.push(ClearCodecRectParam {
            x: r.x,
            y: r.y,
            w: r.w,
            h: r.h,
            out_offset: off,
        });
        total_cap = total_cap
            .checked_add(max_bytes)
            .ok_or_else(|| anyhow::anyhow!("batch buffer overflow"))?;
    }

    let mut out_data = vec![0u8; total_cap];
    let mut out_lengths = vec![0u32; params.len()];
    let rc = {
        let guard = lock.lock().unwrap();
        unsafe {
            macrdp_metal_clearcodec_encode(
                guard.handle,
                cur_pb,
                params.as_ptr(),
                params.len(),
                total_cap,
                out_data.as_mut_ptr(),
                out_lengths.as_mut_ptr(),
            )
        }
    };
    if rc != 0 {
        bail!("macrdp_metal_clearcodec_encode failed: {rc}");
    }

    let mut result = Vec::with_capacity(params.len());
    for (p, &len) in params.iter().zip(&out_lengths) {
        let start = p.out_offset as usize;
        let end = start + len as usize;
        if len < 14 || end > out_data.len() {
            bail!("GPU ClearCodec returned invalid length {len}");
        }
        result.push(out_data[start..end].to_vec());
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::refine::{copy_rect, diff_frames, is_text_like, COLOR_SHARE, SCALED_COLOR_SHARE};
    use ironrdp_graphics::clearcodec::{ClearCodecDecoder, ClearCodecEncoder};

    extern "C" {
        fn macrdp_metal_test_create_bgra_pb(width: u32, height: u32) -> *const c_void;
        fn CVPixelBufferLockBaseAddress(pb: *const c_void, flags: u64) -> i32;
        fn CVPixelBufferUnlockBaseAddress(pb: *const c_void, flags: u64) -> i32;
        fn CVPixelBufferGetBaseAddress(pb: *const c_void) -> *mut c_void;
        fn CVPixelBufferGetBytesPerRow(pb: *const c_void) -> usize;
        fn CVPixelBufferGetBaseAddressOfPlane(pb: *const c_void, plane: usize) -> *mut c_void;
        fn CVPixelBufferGetBytesPerRowOfPlane(pb: *const c_void, plane: usize) -> usize;
        fn CVPixelBufferGetWidthOfPlane(pb: *const c_void, plane: usize) -> usize;
        fn CVPixelBufferGetHeightOfPlane(pb: *const c_void, plane: usize) -> usize;
    }

    struct TestPb(*const c_void);
    impl TestPb {
        fn new_bgra(w: u32, h: u32, fill: impl FnMut(usize, usize) -> [u8; 4]) -> (Self, Vec<u8>, usize) {
            let pb = unsafe { macrdp_metal_test_create_bgra_pb(w, h) };
            assert!(!pb.is_null(), "failed to create IOSurface BGRA CVPixelBuffer");
            let mut fill = fill;
            let (copy, stride) = unsafe {
                assert_eq!(CVPixelBufferLockBaseAddress(pb, 0), 0);
                let base = CVPixelBufferGetBaseAddress(pb) as *mut u8;
                let stride = CVPixelBufferGetBytesPerRow(pb);
                let slice = std::slice::from_raw_parts_mut(base, stride * h as usize);
                for y in 0..h as usize {
                    for x in 0..w as usize {
                        let px = fill(x, y);
                        let off = y * stride + x * 4;
                        slice[off..off + 4].copy_from_slice(&px);
                    }
                }
                let copy = slice.to_vec();
                CVPixelBufferUnlockBaseAddress(pb, 0);
                (copy, stride)
            };
            (Self(pb), copy, stride)
        }
    }
    impl Drop for TestPb {
        fn drop(&mut self) {
            unsafe { CFRelease(self.0) };
        }
    }

    #[test]
    fn metal_nv12_and_diff_matches_cpu_even_and_odd_dims() {
        // Test both standard even dims and the user's real odd-height 2550x1353 ratio (scaled down).
        for &(w, h) in &[(160u32, 96u32), (255u32, 135u32)] {
            let (prev_pb, prev_buf, stride) = TestPb::new_bgra(w, h, |x, y| {
                [((x * 3) & 0xFF) as u8, ((y * 5) & 0xFF) as u8, (((x + y) * 7) & 0xFF) as u8, 255]
            });
            let (cur_pb, cur_buf, stride2) = TestPb::new_bgra(w, h, |x, y| {
                if (x >= 40 && x < 70 && y >= 35 && y < 60) || (x == w as usize - 1 && y == h as usize - 1) {
                    [10, 200, 240, 255]
                } else {
                    [((x * 3) & 0xFF) as u8, ((y * 5) & 0xFF) as u8, (((x + y) * 7) & 0xFF) as u8, 255]
                }
            });
            assert_eq!(stride, stride2);

            let skip = TileGrid::new(w, h);
            let (nv12, gpu_grid) =
                convert_bgra_to_nv12_and_diff(cur_pb.0, Some(prev_pb.0), w, h, &skip)
                    .expect("Metal convert_and_diff");

            // 1. Tile diff must match CPU diff_frames bit-for-bit!
            let cpu_grid = diff_frames(Some(&prev_buf), &cur_buf, stride, w, h, Some(&skip));
            assert_eq!(gpu_grid.rects(), cpu_grid.rects(), "diff mismatch for {w}x{h}");

            // 2. NV12 Y & CbCr planes must match scalar BT.709 full-range within +/-1!
            let mut ref_y = vec![0u8; (w * h) as usize];
            let mut ref_uv = vec![0u8; ((w / 2) * 2 * (h / 2)) as usize];
            crate::videotoolbox::bgra_to_nv12_full_range_ref(
                &cur_buf,
                stride,
                w as usize,
                h as usize,
                &mut ref_y,
                w as usize,
                &mut ref_uv,
                (w / 2) as usize * 2,
            );

            unsafe {
                assert_eq!(CVPixelBufferLockBaseAddress(nv12.as_ptr(), 1), 0);
                let y_base = CVPixelBufferGetBaseAddressOfPlane(nv12.as_ptr(), 0) as *const u8;
                let y_stride = CVPixelBufferGetBytesPerRowOfPlane(nv12.as_ptr(), 0);
                let uv_base = CVPixelBufferGetBaseAddressOfPlane(nv12.as_ptr(), 1) as *const u8;
                let uv_stride = CVPixelBufferGetBytesPerRowOfPlane(nv12.as_ptr(), 1);
                let uv_w = CVPixelBufferGetWidthOfPlane(nv12.as_ptr(), 1);
                let uv_h = CVPixelBufferGetHeightOfPlane(nv12.as_ptr(), 1);

                let mut max_y_err = 0i32;
                for y in 0..h as usize {
                    let row = std::slice::from_raw_parts(y_base.add(y * y_stride), w as usize);
                    for x in 0..w as usize {
                        let d = (i32::from(row[x]) - i32::from(ref_y[y * w as usize + x])).abs();
                        max_y_err = max_y_err.max(d);
                    }
                }
                let mut max_uv_err = 0i32;
                let cmp_uv_w = uv_w.min((w / 2) as usize);
                let cmp_uv_h = uv_h.min((h / 2) as usize);
                for cy in 0..cmp_uv_h {
                    let row = std::slice::from_raw_parts(uv_base.add(cy * uv_stride), cmp_uv_w * 2);
                    for cx in 0..cmp_uv_w * 2 {
                        let d = (i32::from(row[cx]) - i32::from(ref_uv[cy * ((w / 2) as usize * 2) + cx])).abs();
                        max_uv_err = max_uv_err.max(d);
                    }
                }
                CVPixelBufferUnlockBaseAddress(nv12.as_ptr(), 1);

                assert!(max_y_err <= 1, "Y max error {max_y_err} > 1 for {w}x{h}");
                assert!(max_uv_err <= 1, "UV max error {max_uv_err} > 1 for {w}x{h}");
            }
        }
    }

    #[test]
    fn metal_classify_and_clearcodec_match_cpu_bit_for_bit() {
        let (w, h) = (256u32, 96u32);
        // Mix of solid UI background, crisp text-like stripes, and noisy photo region.
        let (pb, bgra, stride) = TestPb::new_bgra(w, h, |x, y| {
            if x >= 128 && y >= 32 && y < 64 {
                // High-entropy photo tile: distinct color almost every pixel.
                let v = ((x * 73 + y * 139 + (x * y)) & 0xFFFF) as u32;
                [(v & 0xFF) as u8, ((v >> 4) & 0xFF) as u8, ((v * 3) & 0xFF) as u8, 255]
            } else if (x % 7 == 0) && (y % 5 == 0) {
                [20, 20, 20, 255] // dark text pixel
            } else if y < 32 {
                [255, 255, 255, 255] // solid white band across rows (tests cross-row run merge!)
            } else {
                [245, 245, 240, 255] // light editor background
            }
        });

        let grid = TileGrid::new(w, h);
        let (cols, rows) = grid.cols_rows();
        let mut all_tiles = Vec::new();
        for r in 0..rows {
            for c in 0..cols {
                all_tiles.push(grid.tile_rect(c, r));
            }
        }

        // 1. Verify classify_text_tiles matches CPU is_text_like on both COLOR_SHARE & SCALED_COLOR_SHARE!
        for share in [COLOR_SHARE, SCALED_COLOR_SHARE] {
            let gpu_flags = classify_text_tiles(pb.0, &all_tiles, share).expect("GPU classify");
            for (rect, flag) in all_tiles.iter().zip(&gpu_flags) {
                let cpu = is_text_like(&bgra, stride, *rect, share);
                assert_eq!(
                    *flag,
                    Some(cpu),
                    "classify mismatch for {rect:?} at share={share}"
                );
            }
        }

        // 2. Verify encode_clearcodec_rects matches CPU ClearCodecEncoder BYTE-FOR-BYTE
        //    AND round-trips losslessly through ClearCodecDecoder!
        let test_rects = vec![
            TileRect { x: 0, y: 0, w: 128, h: 32 },   // solid white (cross-row merge to 1 run of 4096!)
            TileRect { x: 0, y: 32, w: 128, h: 32 },  // text pattern (many runs + boundary merges)
            TileRect { x: 64, y: 64, w: 192, h: 32 }, // mixed run lengths including > 255
        ];
        let gpu_encoded = encode_clearcodec_rects(pb.0, &test_rects).expect("GPU ClearCodec");
        let mut decoder = ClearCodecDecoder::new();
        for (rect, gpu_bytes) in test_rects.iter().zip(&gpu_encoded) {
            let mut cpu_enc = ClearCodecEncoder::new();
            let px = copy_rect(&bgra, stride, *rect);
            let cpu_bytes = cpu_enc.encode(&px, rect.w, rect.h);
            assert_eq!(
                gpu_bytes, &cpu_bytes,
                "GPU ClearCodec wire bytes differ from CPU ClearCodecEncoder for {rect:?}"
            );
            let decoded = decoder
                .decode(gpu_bytes, rect.w, rect.h)
                .expect("ClearCodecDecoder failed on GPU stream");
            assert_eq!(decoded, px, "ClearCodec round-trip pixels differ for {rect:?}");
        }
    }

    #[test]
    fn metal_take_refine_chunk_matches_cpu_end_to_end() {
        let (w, h) = (320u32, 160u32);
        let (pb, bgra, stride) = TestPb::new_bgra(w, h, |x, y| {
            if (x >= 96 && x < 192) && (y >= 32 && y < 96) {
                // Photo block in the middle
                let v = ((x * 97 + y * 53 + x * y * 3) & 0xFFFF) as u32;
                [(v & 0xFF) as u8, ((v >> 3) & 0xFF) as u8, ((v * 5) & 0xFF) as u8, 255]
            } else if (x % 9 == 0) && (y % 4 == 0) {
                [30, 40, 210, 255]
            } else {
                [250, 250, 250, 255]
            }
        });

        let mut cpu_pending = TileGrid::new(w, h);
        cpu_pending.mark_all();
        let mut gpu_pending = cpu_pending.clone();

        let mut cpu_chunk = crate::refine::take_refine_chunk(&mut cpu_pending, &bgra, stride, COLOR_SHARE);
        let mut gpu_chunk =
            crate::refine::take_refine_chunk_gpu(&mut gpu_pending, pb.0, COLOR_SHARE)
                .expect("take_refine_chunk_gpu");
        crate::refine::stamp_clear_seq(&mut cpu_chunk.tiles, 7);
        crate::refine::stamp_clear_seq(&mut gpu_chunk.tiles, 7);

        assert_eq!(gpu_chunk.total, cpu_chunk.total);
        assert_eq!(gpu_chunk.picked, cpu_chunk.picked);
        assert_eq!(gpu_chunk.tiles, cpu_chunk.tiles);
        assert_eq!(gpu_pending.rects(), cpu_pending.rects());
    }
}
