// Metal GPU compute offload for macrdp on Apple Silicon / macOS.
// Shader source lives in src/metal_gpu.metal and is passed in by Rust via
// `include_str!("metal_gpu.metal")`.
//
// Compiled on macOS only (see build.rs) with `-fobjc-arc`. Every C entrypoint
// wraps its body in `@autoreleasepool` so calling from plain Rust threads
// never accumulates autoreleased Metal objects.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t uv_width;
    uint32_t uv_height;
    uint32_t tile_cols;
    uint32_t tile_rows;
    uint32_t do_diff;
    uint32_t has_skip;
} BgraNv12DiffParams;

typedef struct {
    uint16_t x;
    uint16_t y;
    uint16_t w;
    uint16_t h;
    uint32_t max_colors;
} TileClassifyParam;

typedef struct {
    uint16_t x;
    uint16_t y;
    uint16_t w;
    uint16_t h;
    uint32_t out_offset;
} ClearCodecRectParam;

@interface MacrdpMetalContext : NSObject {
@public
    id<MTLBuffer> _dirtyBuf;
    id<MTLBuffer> _skipBuf;
    id<MTLBuffer> _tileRectsBuf;
    id<MTLBuffer> _tileFlagsBuf;
    id<MTLBuffer> _ccRectsBuf;
    id<MTLBuffer> _ccOutLenBuf;
    id<MTLBuffer> _ccOutDataBuf;
}
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLComputePipelineState> nv12DiffPipe;
@property (nonatomic, strong) id<MTLComputePipelineState> classifyPipe;
@property (nonatomic, strong) id<MTLComputePipelineState> clearCodecPipe;
@property (nonatomic, assign) CVMetalTextureCacheRef texCache;
@property (nonatomic, assign) CVPixelBufferPoolRef nv12Pool;
@property (nonatomic, assign) uint32_t poolWidth;
@property (nonatomic, assign) uint32_t poolHeight;
@end

@implementation MacrdpMetalContext
- (void)dealloc {
    if (_nv12Pool) {
        CVPixelBufferPoolRelease(_nv12Pool);
        _nv12Pool = NULL;
    }
    if (_texCache) {
        CFRelease(_texCache);
        _texCache = NULL;
    }
}
@end

static id<MTLBuffer> ensure_shared_buffer(id<MTLDevice> dev, id<MTLBuffer> __strong *slot, size_t min_bytes) {
    if (min_bytes == 0) min_bytes = 64;
    if (*slot && (*slot).length >= min_bytes) {
        return *slot;
    }
    size_t alloc = (min_bytes + 4095) & ~(size_t)4095;
    id<MTLBuffer> buf = [dev newBufferWithLength:alloc options:MTLResourceStorageModeShared];
    *slot = buf;
    return buf;
}

static BOOL ensure_nv12_pool(MacrdpMetalContext *ctx, uint32_t width, uint32_t height) {
    if (ctx.nv12Pool && ctx.poolWidth == width && ctx.poolHeight == height) {
        return YES;
    }
    if (ctx.nv12Pool) {
        CVPixelBufferPoolRelease(ctx.nv12Pool);
        ctx.nv12Pool = NULL;
    }
    NSDictionary *poolAttrs = @{
        (id)kCVPixelBufferPoolMinimumBufferCountKey: @3,
    };
    NSDictionary *pbAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (id)kCVPixelBufferWidthKey: @(width),
        (id)kCVPixelBufferHeightKey: @(height),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferPoolRef pool = NULL;
    CVReturn ret = CVPixelBufferPoolCreate(
        kCFAllocatorDefault,
        (__bridge CFDictionaryRef)poolAttrs,
        (__bridge CFDictionaryRef)pbAttrs,
        &pool
    );
    if (ret != kCVReturnSuccess || !pool) {
        return NO;
    }
    ctx.nv12Pool = pool;
    ctx.poolWidth = width;
    ctx.poolHeight = height;
    return YES;
}

// ---- C ABI exported to src/metal_gpu.rs -------------------------------------

void *macrdp_metal_create(const char *msl_src, size_t msl_len, char *err_buf, size_t err_cap) {
    @autoreleasepool {
        if (!msl_src || msl_len == 0) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "empty MSL source");
            return NULL;
        }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "MTLCreateSystemDefaultDevice returned nil");
            return NULL;
        }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        if (!queue) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "newCommandQueue returned nil");
            return NULL;
        }
        NSString *src = [[NSString alloc] initWithBytes:msl_src length:msl_len encoding:NSUTF8StringEncoding];
        if (!src) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "MSL source invalid UTF-8");
            return NULL;
        }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            if (err_buf && err_cap > 0) {
                snprintf(err_buf, err_cap, "MSL compile failed: %s",
                         err ? err.localizedDescription.UTF8String : "unknown");
            }
            return NULL;
        }
        id<MTLFunction> fNv12 = [lib newFunctionWithName:@"bgra_to_nv12_and_diff"];
        id<MTLFunction> fCls  = [lib newFunctionWithName:@"classify_text_tiles"];
        id<MTLFunction> fCc   = [lib newFunctionWithName:@"clearcodec_encode_rects"];
        if (!fNv12 || !fCls || !fCc) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "missing MSL kernel function");
            return NULL;
        }
        id<MTLComputePipelineState> pNv12 = [dev newComputePipelineStateWithFunction:fNv12 error:&err];
        if (!pNv12) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "nv12 pipe: %s", err.localizedDescription.UTF8String);
            return NULL;
        }
        id<MTLComputePipelineState> pCls = [dev newComputePipelineStateWithFunction:fCls error:&err];
        if (!pCls) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "classify pipe: %s", err.localizedDescription.UTF8String);
            return NULL;
        }
        id<MTLComputePipelineState> pCc = [dev newComputePipelineStateWithFunction:fCc error:&err];
        if (!pCc) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "clearcodec pipe: %s", err.localizedDescription.UTF8String);
            return NULL;
        }

        CVMetalTextureCacheRef cache = NULL;
        CVReturn cret = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, dev, NULL, &cache);
        if (cret != kCVReturnSuccess || !cache) {
            if (err_buf && err_cap > 0) snprintf(err_buf, err_cap, "CVMetalTextureCacheCreate failed: %d", (int)cret);
            return NULL;
        }

        MacrdpMetalContext *ctx = [MacrdpMetalContext new];
        ctx.device = dev;
        ctx.queue = queue;
        ctx.nv12DiffPipe = pNv12;
        ctx.classifyPipe = pCls;
        ctx.clearCodecPipe = pCc;
        ctx.texCache = cache;
        return (__bridge_retained void *)ctx;
    }
}

void macrdp_metal_destroy(void *handle) {
    @autoreleasepool {
        if (handle) {
            MacrdpMetalContext *ctx = (__bridge_transfer MacrdpMetalContext *)handle;
            (void)ctx;
        }
    }
}

void macrdp_metal_device_name(void *handle, char *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (!handle || !out_buf || out_cap == 0) return;
        MacrdpMetalContext *ctx = (__bridge MacrdpMetalContext *)handle;
        const char *name = ctx.device.name.UTF8String;
        snprintf(out_buf, out_cap, "%s", name ? name : "unknown");
    }
}

int32_t macrdp_metal_bgra_to_nv12_and_diff(
    void *handle,
    CVPixelBufferRef cur_pb,
    CVPixelBufferRef prev_pb,
    uint32_t tile_cols,
    uint32_t tile_rows,
    const uint8_t *skip_mask,
    uint8_t *out_dirty,
    CVPixelBufferRef *out_nv12_pb
) {
    @autoreleasepool {
        if (!handle || !cur_pb || !out_nv12_pb) return -1;
        *out_nv12_pb = NULL;

        MacrdpMetalContext *ctx = (__bridge MacrdpMetalContext *)handle;
        size_t w = CVPixelBufferGetWidth(cur_pb);
        size_t h = CVPixelBufferGetHeight(cur_pb);
        if (w == 0 || h == 0 || w > 16384 || h > 16384) return -2;
        if (CVPixelBufferGetPixelFormatType(cur_pb) != kCVPixelFormatType_32BGRA) return -3;
        if (!CVPixelBufferGetIOSurface(cur_pb)) return -4;

        BOOL do_diff = (prev_pb != NULL && out_dirty != NULL && tile_cols > 0 && tile_rows > 0);
        if (do_diff) {
            if (CVPixelBufferGetWidth(prev_pb) != w
                || CVPixelBufferGetHeight(prev_pb) != h
                || CVPixelBufferGetPixelFormatType(prev_pb) != kCVPixelFormatType_32BGRA
                || !CVPixelBufferGetIOSurface(prev_pb)) {
                return -5;
            }
        }

        if (!ensure_nv12_pool(ctx, (uint32_t)w, (uint32_t)h)) return -6;

        CVPixelBufferRef nv12 = NULL;
        CVReturn pret = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, ctx.nv12Pool, &nv12);
        if (pret != kCVReturnSuccess || !nv12) return -7;

        CVBufferSetAttachment(nv12, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(nv12, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(nv12, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);

        CVMetalTextureRef curTexRef = NULL;
        CVMetalTextureRef prevTexRef = NULL;
        CVMetalTextureRef yTexRef = NULL;
        CVMetalTextureRef uvTexRef = NULL;

        size_t uvW = CVPixelBufferGetWidthOfPlane(nv12, 1);
        size_t uvH = CVPixelBufferGetHeightOfPlane(nv12, 1);

        CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, ctx.texCache, cur_pb, NULL,
            MTLPixelFormatBGRA8Unorm, w, h, 0, &curTexRef);
        CVReturn r2 = do_diff
            ? CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, ctx.texCache, prev_pb, NULL,
                MTLPixelFormatBGRA8Unorm, w, h, 0, &prevTexRef)
            : kCVReturnSuccess;
        CVReturn r3 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, ctx.texCache, nv12, NULL,
            MTLPixelFormatR8Unorm, w, h, 0, &yTexRef);
        CVReturn r4 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, ctx.texCache, nv12, NULL,
            MTLPixelFormatRG8Unorm, uvW, uvH, 1, &uvTexRef);

        if (r1 != kCVReturnSuccess || r2 != kCVReturnSuccess || r3 != kCVReturnSuccess || r4 != kCVReturnSuccess
            || !curTexRef || (do_diff && !prevTexRef) || !yTexRef || !uvTexRef) {
            if (curTexRef) CFRelease(curTexRef);
            if (prevTexRef) CFRelease(prevTexRef);
            if (yTexRef) CFRelease(yTexRef);
            if (uvTexRef) CFRelease(uvTexRef);
            CFRelease(nv12);
            return -8;
        }

        id<MTLTexture> curTex  = CVMetalTextureGetTexture(curTexRef);
        id<MTLTexture> prevTex = do_diff ? CVMetalTextureGetTexture(prevTexRef) : curTex;
        id<MTLTexture> yTex    = CVMetalTextureGetTexture(yTexRef);
        id<MTLTexture> uvTex   = CVMetalTextureGetTexture(uvTexRef);

        size_t tileCount = do_diff ? ((size_t)tile_cols * (size_t)tile_rows) : 1;
        id<MTLBuffer> dirtyBuf = ensure_shared_buffer(ctx.device, &ctx->_dirtyBuf, tileCount * sizeof(uint32_t));
        id<MTLBuffer> skipBuf  = ensure_shared_buffer(ctx.device, &ctx->_skipBuf, tileCount * sizeof(uint8_t));
        if (!dirtyBuf || !skipBuf) {
            CFRelease(curTexRef);
            if (prevTexRef) CFRelease(prevTexRef);
            CFRelease(yTexRef);
            CFRelease(uvTexRef);
            CFRelease(nv12);
            return -9;
        }

        if (do_diff) {
            memset(dirtyBuf.contents, 0, tileCount * sizeof(uint32_t));
            if (skip_mask) {
                memcpy(skipBuf.contents, skip_mask, tileCount);
            }
        }

        BgraNv12DiffParams params;
        params.width = (uint32_t)w;
        params.height = (uint32_t)h;
        params.uv_width = (uint32_t)uvW;
        params.uv_height = (uint32_t)uvH;
        params.tile_cols = do_diff ? tile_cols : 1;
        params.tile_rows = do_diff ? tile_rows : 1;
        params.do_diff = do_diff ? 1u : 0u;
        params.has_skip = (do_diff && skip_mask != NULL) ? 1u : 0u;

        id<MTLCommandBuffer> cmdBuf = [ctx.queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
        [enc setComputePipelineState:ctx.nv12DiffPipe];
        [enc setTexture:curTex atIndex:0];
        [enc setTexture:prevTex atIndex:1];
        [enc setTexture:yTex atIndex:2];
        [enc setTexture:uvTex atIndex:3];
        [enc setBytes:&params length:sizeof(params) atIndex:0];
        [enc setBuffer:skipBuf offset:0 atIndex:1];
        [enc setBuffer:dirtyBuf offset:0 atIndex:2];

        NSUInteger gw = (w + 1) / 2;
        NSUInteger gh = (h + 1) / 2;
        MTLSize grid = MTLSizeMake(gw, gh, 1);
        MTLSize tg = MTLSizeMake(16, 16, 1);
        [enc dispatchThreads:grid threadsPerThreadgroup:tg];
        [enc endEncoding];

        [cmdBuf commit];
        [cmdBuf waitUntilCompleted];

        BOOL ok = (cmdBuf.status == MTLCommandBufferStatusCompleted);
        if (ok && do_diff) {
            const uint32_t *src = (const uint32_t *)dirtyBuf.contents;
            for (size_t i = 0; i < tileCount; i++) {
                out_dirty[i] = src[i] ? 1 : 0;
            }
        }

        CFRelease(curTexRef);
        if (prevTexRef) CFRelease(prevTexRef);
        CFRelease(yTexRef);
        CFRelease(uvTexRef);
        CVMetalTextureCacheFlush(ctx.texCache, 0);

        if (!ok) {
            CFRelease(nv12);
            return -10;
        }
        *out_nv12_pb = nv12;
        return 0;
    }
}

int32_t macrdp_metal_classify_tiles(
    void *handle,
    CVPixelBufferRef cur_pb,
    const TileClassifyParam *tiles,
    size_t num_tiles,
    uint8_t *out_flags
) {
    @autoreleasepool {
        if (!handle || !cur_pb || !tiles || !out_flags) return -1;
        if (num_tiles == 0) return 0;

        MacrdpMetalContext *ctx = (__bridge MacrdpMetalContext *)handle;
        size_t w = CVPixelBufferGetWidth(cur_pb);
        size_t h = CVPixelBufferGetHeight(cur_pb);
        if (CVPixelBufferGetPixelFormatType(cur_pb) != kCVPixelFormatType_32BGRA) return -3;
        if (!CVPixelBufferGetIOSurface(cur_pb)) return -4;

        CVMetalTextureRef curTexRef = NULL;
        CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, ctx.texCache, cur_pb, NULL,
            MTLPixelFormatBGRA8Unorm, w, h, 0, &curTexRef);
        if (r1 != kCVReturnSuccess || !curTexRef) {
            if (curTexRef) CFRelease(curTexRef);
            return -8;
        }
        id<MTLTexture> curTex = CVMetalTextureGetTexture(curTexRef);

        id<MTLBuffer> rectsBuf = ensure_shared_buffer(ctx.device, &ctx->_tileRectsBuf, num_tiles * sizeof(TileClassifyParam));
        id<MTLBuffer> flagsBuf = ensure_shared_buffer(ctx.device, &ctx->_tileFlagsBuf, num_tiles * sizeof(uint8_t));
        if (!rectsBuf || !flagsBuf) {
            CFRelease(curTexRef);
            return -9;
        }
        memcpy(rectsBuf.contents, tiles, num_tiles * sizeof(TileClassifyParam));

        id<MTLCommandBuffer> cmdBuf = [ctx.queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
        [enc setComputePipelineState:ctx.classifyPipe];
        [enc setTexture:curTex atIndex:0];
        [enc setBuffer:rectsBuf offset:0 atIndex:0];
        [enc setBuffer:flagsBuf offset:0 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake(num_tiles, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [enc endEncoding];

        [cmdBuf commit];
        [cmdBuf waitUntilCompleted];

        BOOL ok = (cmdBuf.status == MTLCommandBufferStatusCompleted);
        if (ok) {
            memcpy(out_flags, flagsBuf.contents, num_tiles);
        }

        CFRelease(curTexRef);
        CVMetalTextureCacheFlush(ctx.texCache, 0);
        return ok ? 0 : -10;
    }
}

int32_t macrdp_metal_clearcodec_encode(
    void *handle,
    CVPixelBufferRef cur_pb,
    const ClearCodecRectParam *rects,
    size_t num_rects,
    size_t total_out_cap,
    uint8_t *out_data,
    uint32_t *out_lengths
) {
    @autoreleasepool {
        if (!handle || !cur_pb || !rects || !out_data || !out_lengths) return -1;
        if (num_rects == 0) return 0;

        MacrdpMetalContext *ctx = (__bridge MacrdpMetalContext *)handle;
        size_t w = CVPixelBufferGetWidth(cur_pb);
        size_t h = CVPixelBufferGetHeight(cur_pb);
        if (CVPixelBufferGetPixelFormatType(cur_pb) != kCVPixelFormatType_32BGRA) return -3;
        if (!CVPixelBufferGetIOSurface(cur_pb)) return -4;

        CVMetalTextureRef curTexRef = NULL;
        CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, ctx.texCache, cur_pb, NULL,
            MTLPixelFormatBGRA8Unorm, w, h, 0, &curTexRef);
        if (r1 != kCVReturnSuccess || !curTexRef) {
            if (curTexRef) CFRelease(curTexRef);
            return -8;
        }
        id<MTLTexture> curTex = CVMetalTextureGetTexture(curTexRef);

        id<MTLBuffer> rectsBuf = ensure_shared_buffer(ctx.device, &ctx->_ccRectsBuf, num_rects * sizeof(ClearCodecRectParam));
        id<MTLBuffer> lenBuf   = ensure_shared_buffer(ctx.device, &ctx->_ccOutLenBuf, num_rects * sizeof(uint32_t));
        id<MTLBuffer> dataBuf  = ensure_shared_buffer(ctx.device, &ctx->_ccOutDataBuf, total_out_cap);
        if (!rectsBuf || !lenBuf || !dataBuf) {
            CFRelease(curTexRef);
            return -9;
        }
        memcpy(rectsBuf.contents, rects, num_rects * sizeof(ClearCodecRectParam));

        id<MTLCommandBuffer> cmdBuf = [ctx.queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmdBuf computeCommandEncoder];
        [enc setComputePipelineState:ctx.clearCodecPipe];
        [enc setTexture:curTex atIndex:0];
        [enc setBuffer:rectsBuf offset:0 atIndex:0];
        [enc setBuffer:dataBuf offset:0 atIndex:1];
        [enc setBuffer:lenBuf offset:0 atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake(num_rects, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [enc endEncoding];

        [cmdBuf commit];
        [cmdBuf waitUntilCompleted];

        BOOL ok = (cmdBuf.status == MTLCommandBufferStatusCompleted);
        if (ok) {
            memcpy(out_lengths, lenBuf.contents, num_rects * sizeof(uint32_t));
            const uint8_t *src = (const uint8_t *)dataBuf.contents;
            for (size_t i = 0; i < num_rects; i++) {
                uint32_t off = rects[i].out_offset;
                uint32_t len = out_lengths[i];
                if ((size_t)off + (size_t)len <= total_out_cap) {
                    memcpy(out_data + off, src + off, len);
                } else {
                    ok = NO;
                    break;
                }
            }
        }

        CFRelease(curTexRef);
        CVMetalTextureCacheFlush(ctx.texCache, 0);
        return ok ? 0 : -10;
    }
}

CVPixelBufferRef macrdp_metal_test_create_bgra_pb(uint32_t width, uint32_t height) {
    @autoreleasepool {
        NSDictionary *attrs = @{
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        CVPixelBufferRef pb = NULL;
        CVReturn ret = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            (__bridge CFDictionaryRef)attrs, &pb);
        return (ret == kCVReturnSuccess) ? pb : NULL;
    }
}
