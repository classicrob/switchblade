// Files preview pane loader (libs/switchblade_host/mac/file_preview_mac.m).
// One background job per settled selection reads metadata and a bounded text head; pixels come from
// file_preview_raster, which thumb_mac.m caches in its LRU slots. HTML, SVG, PDF, video and documents are
// drawn by the system's sandboxed Quick Look thumbnail extensions: no script runs and nothing is
// fetched, and a hung or crashing decoder never takes the launcher with it.
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#import <QuickLookThumbnailing/QuickLookThumbnailing.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <unistd.h>
#include "desktop_internal.h"
#include "space_mac.h"
#include "switchblade_internal.h"
#include "switchblade_mac_util.h"

#define FP_TEXT_CAP     (32u * 1024u)
#define FP_DIR_CAP      200u
#define FP_IMAGE_IO_CAP (256ll * 1024ll * 1024ll)
#define FP_ROUND_MIN_PT 72.0
#define FP_AV_WAIT_NS   (2ull * NSEC_PER_SEC)
#define FP_QL_WAIT_NS   (8ull * NSEC_PER_SEC)
#define FP_FFMPEG_WAIT_NS (6ull * NSEC_PER_SEC)
#define FP_POLL_NS      (30ull * NSEC_PER_MSEC)

static char g_fp_buf[FP_TEXT_CAP * 2u + 4096u];
static G2TsvSlot g_fp_slot = G2_TSV_SLOT_INIT(g_fp_buf, false);
static _Atomic uint64_t g_fp_want;

static dispatch_queue_t fp_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = g2_serial_queue("com.kitlangton.switchblade.file-preview", QOS_CLASS_USER_INITIATED); });
    return q;
}

static bool fp_is_dataless(const struct stat *sb) {
    return (sb->st_flags & SF_DATALESS) != 0;
}

// Up to FP_TEXT_CAP bytes as clean UTF-8, or nil for a binary file. *truncated is set when more follows.
static NSString *fp_read_text(const char *path, bool *truncated) {
    // O_NONBLOCK keeps a FIFO swapped in after stat() from parking the queue.
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat sb;
    if (fstat(fd, &sb) != 0 || !S_ISREG(sb.st_mode)) {
        close(fd);
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:FP_TEXT_CAP];
    size_t len = 0;
    while (len < FP_TEXT_CAP) {
        ssize_t n = read(fd, (uint8_t *)data.mutableBytes + len, FP_TEXT_CAP - len);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        len += (size_t)n;
    }
    close(fd);
    *truncated = sb.st_size > (off_t)len;
    const uint8_t *b = data.bytes;
    if (len == 0) return @"";
    if (len >= 2 && ((b[0] == 0xff && b[1] == 0xfe) || (b[0] == 0xfe && b[1] == 0xff))) {
        return [[NSString alloc] initWithBytes:b length:len & ~(size_t)1 encoding:NSUTF16StringEncoding];
    }
    if (memchr(b, 0, len)) return nil;
    size_t skip = (len >= 3 && b[0] == 0xef && b[1] == 0xbb && b[2] == 0xbf) ? 3u : 0u;
    // Only a cut head may end inside a scalar; a whole file must decode as it is.
    size_t end = *truncated ? g2_utf8_floor(b, len, len - 1u) : len;
    NSString *s = [[NSString alloc] initWithBytes:b + skip length:end > skip ? end - skip : 0 encoding:NSUTF8StringEncoding];
    if (s) return s;
    // Legacy text decodes as Latin-1 unless control bytes say it is not text at all.
    size_t ctl = 0;
    for (size_t i = 0; i < len; i++) {
        if (b[i] < 0x20 && b[i] != '\n' && b[i] != '\r' && b[i] != '\t' && b[i] != 0x0c && b[i] != 0x1b) ctl++;
    }
    return ctl * 100u > len ? nil : [[NSString alloc] initWithBytes:b length:len encoding:NSISOLatin1StringEncoding];
}

// Sorted, visible names in a folder, one per line with a trailing slash on subfolders.
static NSString *fp_read_dir(NSURL *url, uint64_t *count) {
    NSArray<NSURL *> *kids = [NSFileManager.defaultManager contentsOfDirectoryAtURL:url
        includingPropertiesForKeys:@[ NSURLIsDirectoryKey ] options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    *count = kids.count;
    kids = [kids sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent];
    }];
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < kids.count && i < FP_DIR_CAP; i++) {
        NSNumber *dir = nil;
        [kids[i] getResourceValue:&dir forKey:NSURLIsDirectoryKey error:nil];
        [out appendFormat:@"%@%@\n", g2_tsv_escape(kids[i].lastPathComponent), dir.boolValue ? @"/" : @""];
    }
    return out;
}

static void fp_image_size(NSURL *url, uint32_t *w, uint32_t *h) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url,
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCGImageSourceShouldCache: @NO });
    if (!src) return;
    NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    CFRelease(src);
    uint32_t pw = [p[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntValue];
    uint32_t ph = [p[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntValue];
    // EXIF orientations 5..8 turn the picture on its side.
    bool turned = [p[(__bridge NSString *)kCGImagePropertyOrientation] intValue] >= 5;
    *w = turned ? ph : pw;
    *h = turned ? pw : ph;
}

static void fp_media_info(NSURL *url, uint32_t *w, uint32_t *h, uint64_t *ms) {
    // No reference may leave the file: a playlist or reference movie must not reach the network.
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{
        AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll) }];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [asset loadValuesAsynchronouslyForKeys:@[ @"duration", @"tracks" ] completionHandler:^{ dispatch_semaphore_signal(done); }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)FP_AV_WAIT_NS)) != 0) {
        [asset cancelLoading];
        return;
    }
    if ([asset statusOfValueForKey:@"duration" error:nil] == AVKeyValueStatusLoaded) {
        double s = CMTimeGetSeconds(asset.duration);
        if (isfinite(s) && s > 0.0 && s < 1.0e8) *ms = (uint64_t)llround(s * 1000.0);
    }
    if ([asset statusOfValueForKey:@"tracks" error:nil] != AVKeyValueStatusLoaded) return;
    for (AVAssetTrack *t in asset.tracks) {
        if (![t.mediaType isEqualToString:AVMediaTypeVideo]) continue;
        CGRect r = CGRectApplyAffineTransform((CGRect){ .size = t.naturalSize }, t.preferredTransform);
        *w = (uint32_t)lround(fabs(r.size.width));
        *h = (uint32_t)lround(fabs(r.size.height));
        return;
    }
}

// macOS has no Matroska or VP9 file decoder. A user-installed FFmpeg stands in for these containers.
static bool fp_wants_ffmpeg(NSString *path) {
    return [@[ @"mkv", @"webm", @"avi", @"wmv", @"flv", @"ogv", @"mpg", @"mpeg" ] containsObject:path.pathExtension.lowercaseString];
}

// stdout of an FFmpeg tool that may read files but not write one or reach the network; nil on any failure.
static NSData *fp_ffmpeg(NSString *tool, NSArray<NSString *> *args, bool (^stale)(void)) {
    NSString *bin = nil;
    for (NSString *dir in @[ @"/opt/homebrew/bin", @"/usr/local/bin" ]) {
        NSString *at = [dir stringByAppendingPathComponent:tool];
        if ([NSFileManager.defaultManager isExecutableFileAtPath:at]) { bin = at; break; }
    }
    if (!bin) return nil;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/sandbox-exec"];
    task.arguments = [@[ @"-p", @"(version 1)(allow default)(deny network*)(deny file-write*)", bin ] arrayByAddingObjectsFromArray:args];
    task.environment = @{ @"PATH": @"/usr/bin:/bin" };
    NSPipe *out = [NSPipe pipe];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = out;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return nil;
    __block NSData *data = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        data = [out.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
        dispatch_semaphore_signal(done);
    });
    uint64_t waited = 0;
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)FP_POLL_NS)) != 0) {
        waited += FP_POLL_NS;
        if (stale() || waited >= FP_FFMPEG_WAIT_NS) {
            (void)kill(task.processIdentifier, SIGKILL);
            [task waitUntilExit];
            return nil;
        }
    }
    [task waitUntilExit];
    return task.terminationStatus == 0 ? data : nil;
}

static void fp_ffprobe(NSString *path, uint32_t *w, uint32_t *h, uint64_t *ms, bool (^stale)(void)) {
    NSData *d = fp_ffmpeg(@"ffprobe", @[ @"-v", @"error", @"-protocol_whitelist", @"file", @"-select_streams", @"v:0",
        @"-show_entries", @"stream=width,height:format=duration", @"-of", @"default=noprint_wrappers=1", path ], stale);
    NSString *text = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *kv = [line componentsSeparatedByString:@"="];
        if (kv.count != 2) continue;
        double v = kv[1].doubleValue;
        if (!isfinite(v) || v <= 0.0 || v > 1.0e8) continue;
        if ([kv[0] isEqualToString:@"width"]) *w = (uint32_t)v;
        else if ([kv[0] isEqualToString:@"height"]) *h = (uint32_t)v;
        else if ([kv[0] isEqualToString:@"duration"]) *ms = (uint64_t)llround(v * 1000.0);
    }
}

static CGImageRef fp_ffmpeg_frame(NSString *path, bool (^stale)(void)) CF_RETURNS_RETAINED {
    NSData *png = fp_ffmpeg(@"ffmpeg", @[ @"-v", @"error", @"-nostdin", @"-protocol_whitelist", @"file,pipe", @"-i", path,
        @"-frames:v", @"1", @"-an", @"-vf", @"scale=w='min(1280,iw)':h=-2", @"-f", @"image2pipe", @"-c:v", @"png", @"pipe:1" ], stale);
    CGImageSourceRef src = png.length ? CGImageSourceCreateWithData((__bridge CFDataRef)png, NULL) : NULL;
    if (!src) return NULL;
    CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    return cg;
}

static uint64_t fp_pdf_pages(NSURL *url) {
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
    if (!doc) return 0;
    uint64_t n = CGPDFDocumentGetNumberOfPages(doc);
    CGPDFDocumentRelease(doc);
    return n;
}

// "seq status size mtime stamp w h ms count truncated type space\n" (tab separated), then the text head.
static NSString *fp_load(uint64_t seq, NSString *path, bool want_text) {
    const char *fs = path.fileSystemRepresentation;
    struct stat sb;
    if (stat(fs, &sb) != 0) {
        const char *why = (errno == EACCES || errno == EPERM) ? "denied" : "missing";
        return [NSString stringWithFormat:@"%llu\t%s\t0\t0\t0\t0\t0\t0\t0\t0\t\n", seq, why];
    }
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:S_ISDIR(sb.st_mode)];
    // A link to a folder lists and describes the folder, not the link.
    if (S_ISDIR(sb.st_mode)) url = url.URLByResolvingSymlinksInPath;
    const char *status = "ok";
    NSString *indexed = nil;
    bool indexed_cut = false;
    SwitchbladeSpaceState space = switchblade_space_state(path, &indexed, &indexed_cut);
    // Nothing below this line may read a cloud-only file: even a look at its type could download it.
    bool cloud_only = !S_ISDIR(sb.st_mode) && !switchblade_space_readable(space);
    uint32_t w = 0, h = 0;
    uint64_t ms = 0, count = 0;
    bool truncated = false;
    NSString *body = nil, *type_label = nil;
    UTType *type = nil;
    if (cloud_only) type = [UTType typeWithFilenameExtension:path.pathExtension];
    else [url getResourceValue:&type forKey:NSURLContentTypeKey error:nil];
    if (cloud_only) type_label = type.localizedDescription;
    else [url getResourceValue:&type_label forKey:NSURLLocalizedTypeDescriptionKey error:nil];
    // An unregistered type, or TypeScript taken for an MPEG transport stream: the caller knows a better name.
    if (type.dynamic || (want_text && [type conformsToType:UTTypeAudiovisualContent])) type_label = nil;
    if (fp_is_dataless(&sb)) {
        // Reading would download the whole file just because the selection passed over it.
        status = "cloud";
    } else if (cloud_only) {
        status = "space";
        body = indexed;
        truncated = indexed_cut;
    } else if (S_ISDIR(sb.st_mode)) {
        if (![type conformsToType:UTTypePackage]) {
            body = fp_read_dir(url, &count);
            truncated = count > FP_DIR_CAP;
        }
    } else if (!S_ISREG(sb.st_mode)) {
        status = "special";
    } else if (access(fs, R_OK) != 0) {
        status = "denied";
    } else if (want_text) {
        body = fp_read_text(fs, &truncated);
        if (!body) status = "binary";
    } else if ([type conformsToType:UTTypePDF]) {
        count = fp_pdf_pages(url);
    } else if (fp_wants_ffmpeg(path)) {
        fp_ffprobe(path, &w, &h, &ms, ^bool { return seq != atomic_load(&g_fp_want); });
    } else if ([type conformsToType:UTTypeAudiovisualContent]) {
        fp_media_info(url, &w, &h, &ms);
    } else if ([type conformsToType:UTTypeImage]) {
        fp_image_size(url, &w, &h);
    }
    uint64_t stamp = g2_fnv1a64_nonzero(&sb.st_mtimespec, sizeof(sb.st_mtimespec));
    stamp = g2_fnv1a64_update(stamp, &sb.st_size, sizeof(sb.st_size));
    return [NSString stringWithFormat:@"%llu\t%s\t%lld\t%lld\t%llu\t%u\t%u\t%llu\t%llu\t%d\t%@\t%s\n%@",
        seq, status, (long long)sb.st_size, (long long)sb.st_mtimespec.tv_sec, stamp, w, h, ms, count,
        truncated ? 1 : 0, g2_tsv_escape(type_label ?: @""), S_ISDIR(sb.st_mode) && space != SPACE_NOT_IN_DRIVE ? "folder" : switchblade_space_state_name(space), body ?: @""];
}

uint64_t switchblade_mac_file_preview_request(uint64_t host, uint64_t seq, const uint8_t *path, uint64_t path_len, uint64_t want_text) {
    SwitchbladeDesktop *d = desktop_for(host);
    if (!d) return 0;
    atomic_store(&g_fp_want, seq);
    if (seq == 0 || path_len == 0) return 1;
    @autoreleasepool {
        NSString *p = g2_ns_from_utf8(path, path_len);
        if (!p.isAbsolutePath) return 0;
        if (d->headless) {
            (void)g2_tsv_slot_store(&g_fp_slot, 0, fp_load(seq, p, want_text != 0));
            return 1;
        }
        dispatch_async(fp_queue(), ^{
            // Arrowing past a file leaves its job here; only the newest selection is read.
            if (atomic_load(&g_fp_want) != seq) return;
            NSString *rec = fp_load(seq, p, want_text != 0);
            if (atomic_load(&g_fp_want) != seq) return;
            (void)g2_tsv_slot_store(&g_fp_slot, 0, rec);
            if (desktop_for(host)) (void)blood_ui_post_event(host, SWITCHBLADE_EV_TICK, 0u, SWITCHBLADE_TICK_ANIMATION, 0);
        });
    }
    return 1;
}

uint64_t switchblade_mac_file_preview_read(uint64_t host, uint8_t *buf, uint64_t cap) {
    if (!desktop_for(host)) return 0;
    return g2_tsv_slot_read(&g_fp_slot, buf, cap, true);
}

// cg fitted into the stage at the display's own resolution, never enlarged, with rounded corners.
static uint8_t *fp_flatten(CGImageRef cg, SwitchbladeFileStage stage, bool paper, uint16_t *out_w, uint16_t *out_h) {
    double sw = (double)CGImageGetWidth(cg), sh = (double)CGImageGetHeight(cg);
    if (sw < 1.0 || sh < 1.0) return NULL;
    double k = fmin(1.0, fmin((double)(stage.w_pt * stage.scale) / sw, (double)(stage.h_pt * stage.scale) / sh));
    size_t w = (size_t)fmax(1.0, round(sw * k)), h = (size_t)fmax(1.0, round(sh * k));
    uint8_t *rgba = calloc(h, w * 4u);
    if (!rgba) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(rgba, w, h, 8, w * 4u, cs,
        (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast));
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(rgba);
        return NULL;
    }
    CGRect r = CGRectMake(0, 0, (CGFloat)w, (CGFloat)h);
    // The renderer shows one pixel per point at most, so the radius grows with the reduction.
    double shown = fmin(1.0, fmin((double)stage.w_pt / (double)w, (double)stage.h_pt / (double)h));
    double edge = fmin((double)w, (double)h);
    if (edge * shown >= FP_ROUND_MIN_PT) {
        double rad = fmin((double)stage.radius_pt / shown, edge * 0.5);
        CGPathRef clip = CGPathCreateWithRoundedRect(r, rad, rad, NULL);
        CGContextAddPath(ctx, clip);
        CGContextClip(ctx);
        CGPathRelease(clip);
    }
    if (paper) {
        // Pages assume white paper; without it black text vanishes into dark glass.
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextFillRect(ctx, r);
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, r, cg);
    CGContextRelease(ctx);
    *out_w = (uint16_t)w;
    *out_h = (uint16_t)h;
    return rgba;
}

static CGImageRef fp_image_io(NSURL *url, SwitchbladeFileStage stage) CF_RETURNS_RETAINED {
    double box = ceil((double)(fmaxf(stage.w_pt, stage.h_pt) * stage.scale));
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url,
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCGImageSourceShouldCache: @NO });
    if (!src) return NULL;
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(box),
        (__bridge NSString *)kCGImageSourceShouldCache: @NO,
    });
    CFRelease(src);
    return cg;
}

// Premultiplied RGBA8 for path, or NULL when nothing can draw it. Blocks: call off the main thread.
uint8_t *switchblade_file_preview_raster(NSString *path, SwitchbladeFileStage stage, bool (^stale)(void), uint16_t *out_w, uint16_t *out_h) {
    struct stat sb;
    if (stat(path.fileSystemRepresentation, &sb) != 0 || fp_is_dataless(&sb)) return NULL;
    if (!S_ISREG(sb.st_mode) && !S_ISDIR(sb.st_mode)) return NULL;
    if (!switchblade_space_readable(switchblade_space_state(path, NULL, NULL))) return NULL;
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:S_ISDIR(sb.st_mode)];
    UTType *type = nil;
    [url getResourceValue:&type forKey:NSURLContentTypeKey error:nil];
    if ([type conformsToType:UTTypeImage] && ![type conformsToType:UTTypeSVG] && sb.st_size <= FP_IMAGE_IO_CAP) {
        CGImageRef cg = fp_image_io(url, stage);
        if (cg) {
            uint8_t *rgba = fp_flatten(cg, stage, false, out_w, out_h);
            CGImageRelease(cg);
            return rgba;
        }
    }
    if (stale()) return NULL;
    if (fp_wants_ffmpeg(path)) {
        CGImageRef cg = fp_ffmpeg_frame(path, stale);
        if (cg) {
            uint8_t *rgba = fp_flatten(cg, stage, false, out_w, out_h);
            CGImageRelease(cg);
            return rgba;
        }
        if (stale()) return NULL;
    }
    // Only a real thumbnail: a generic file icon is the caller's own fallback.
    QLThumbnailGenerationRequest *req = [[QLThumbnailGenerationRequest alloc] initWithFileAtURL:url
        size:CGSizeMake(stage.w_pt, stage.h_pt) scale:stage.scale representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block id shot = nil;
    [QLThumbnailGenerator.sharedGenerator generateBestRepresentationForRequest:req
        completionHandler:^(QLThumbnailRepresentation *rep, NSError *err) {
            (void)err;
            if (rep) shot = (__bridge id)rep.CGImage;
            dispatch_semaphore_signal(done);
        }];
    // Wake often enough to drop a slow thumbnail as soon as the selection moves on.
    uint64_t waited = 0;
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)FP_POLL_NS)) != 0) {
        waited += FP_POLL_NS;
        if (stale() || waited >= FP_QL_WAIT_NS) {
            [QLThumbnailGenerator.sharedGenerator cancelRequest:req];
            return NULL;
        }
    }
    if (!shot) return NULL;
    bool paper = [type conformsToType:UTTypePDF] || [type conformsToType:UTTypeHTML];
    return fp_flatten((__bridge CGImageRef)shot, stage, paper, out_w, out_h);
}
