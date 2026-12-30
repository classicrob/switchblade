// Files preview loader and its thumbnail slots: text decoding, metadata, abandoned work, pictures and
// main-thread cost, over real files in a temp folder.
//   xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
//     -Ilibs/switchblade_host/mac -Ilibs/ui/mac tests/file_preview_mac_test.m \
//     -framework Cocoa -framework ImageIO -framework AVFoundation -framework CoreMedia \
//     -framework QuickLookThumbnailing -framework UniformTypeIdentifiers -lsqlite3 -o /tmp/file_preview_test && /tmp/file_preview_test
#include "../libs/switchblade_host/mac/file_preview_mac.m"
#include "../libs/switchblade_host/mac/space_mac.m"
#include "../libs/switchblade_host/mac/thumb_mac.m"

DESKTOP_INTERNAL _Atomic(SwitchbladeDesktop *) g_desktop;
static _Atomic int g_ticks;
static int g_live_images;
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    (void)host; (void)kind; (void)mods; (void)a; (void)b;
    atomic_fetch_add(&g_ticks, 1);
    return 1;
}
uint64_t blood_ui_image(uint64_t host, uint64_t id, const uint8_t *rgba, uint64_t len, uint64_t w, uint64_t h) {
    (void)host; (void)rgba;
    if (len != w * h * 4u) return 0;
    g_live_images++;
    return id;
}
uint64_t blood_ui_image_release(uint64_t host, uint64_t id) {
    (void)host; (void)id;
    g_live_images--;
    return 1;
}
uint64_t switchblade_contacts_generation(void) { return 0; }
NSData *switchblade_contact_thumbnail(uint64_t token) { (void)token; return nil; }

static int g_fail;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static NSString *g_dir;
static NSString *put(NSString *name, const void *bytes, size_t n) {
    NSString *p = [g_dir stringByAppendingPathComponent:name];
    [[NSData dataWithBytes:bytes length:n] writeToFile:p atomically:YES];
    return p;
}
static NSArray<NSString *> *head(NSString *rec) {
    return [[rec componentsSeparatedByString:@"\n"][0] componentsSeparatedByString:@"\t"];
}
static NSString *body(NSString *rec) {
    return [rec substringFromIndex:[rec rangeOfString:@"\n"].location + 1];
}

static double ms_since(uint64_t t0) { return (double)(g2_mono_ns() - t0) / 1.0e6; }

static uint64_t ask(SwitchbladeThumbCache *tc, NSString *path) {
    NSData *spec = [[NSString stringWithFormat:@"1\t%@", path] dataUsingEncoding:NSUTF8StringEncoding];
    return switchblade_thumbs_resolve(tc, SWITCHBLADE_THUMB_FILE, spec.bytes, spec.length, 385u * 16u, 238u * 16u, 7u * 16u, 2.0f);
}

// Drives frames until path resolves to something other than pending.
static uint64_t settle(SwitchbladeThumbCache *tc, NSString *path) {
    uint64_t t0 = g2_mono_ns();
    for (;;) {
        switchblade_thumbs_sync(tc);
        uint64_t got = ask(tc, path);
        if (got != 0 || ms_since(t0) > 10000.0) return got;
        usleep(2000);
    }
}

static void test_background(NSString *img, NSString *junk) {
    static SwitchbladeDesktop desk;
    desk.host = 42;
    atomic_store(&g_desktop, &desk);

    // Holding an arrow key: every request returns at once and only the last file is reported.
    double worst = 0.0;
    for (uint64_t seq = 1; seq <= 200; seq++) {
        NSData *p = [img dataUsingEncoding:NSUTF8StringEncoding];
        uint64_t t0 = g2_mono_ns();
        CHECK(switchblade_mac_file_preview_request(42, seq, p.bytes, p.length, 0) == 1);
        worst = fmax(worst, ms_since(t0));
    }
    dispatch_sync(fp_queue(), ^{});
    static uint8_t buf[80000];
    uint64_t n = switchblade_mac_file_preview_read(42, buf, sizeof(buf));
    CHECK(n > 4 && memcmp(buf, "200\t", 4) == 0);
    CHECK(switchblade_mac_file_preview_read(42, buf, sizeof(buf)) == 0);
    printf("request: worst %.2f ms on the calling thread\n", worst);

    SwitchbladeThumbCache *tc = switchblade_thumbs_create(42, false);
    uint64_t got = settle(tc, img);
    CHECK((got & 0xffffffffu) != 0 && ((got >> 32) & 0xffffu) == 770);
    CHECK(settle(tc, junk) == THUMB_NONE);

    // Pass over many pictures, then rest: the frames stay cheap and the resting one still arrives.
    NSMutableArray<NSString *> *many = [NSMutableArray array];
    for (int i = 0; i < 40; i++) {
        NSString *p = [g_dir stringByAppendingPathComponent:[NSString stringWithFormat:@"copy%d.png", i]];
        [NSFileManager.defaultManager copyItemAtPath:img toPath:p error:nil];
        [many addObject:p];
    }
    worst = 0.0;
    for (NSString *p in many) {
        uint64_t t0 = g2_mono_ns();
        switchblade_thumbs_sync(tc);
        (void)ask(tc, p);
        worst = fmax(worst, ms_since(t0));
        usleep(8000);
    }
    printf("frame while arrowing: worst %.2f ms\n", worst);
    CHECK((settle(tc, many.lastObject) & 0xffffffffu) != 0);
    // Leaving a file and coming straight back never strands it.
    for (int i = 0; i < 20; i++) {
        (void)ask(tc, many[0]);
        (void)ask(tc, many[1]);
        CHECK((settle(tc, many[0]) & 0xffffffffu) != 0);
        for (NSString *p in many) (void)settle(tc, p);
        if (i == 0) CHECK(g_live_images == (int)THUMB_FILE_CAP);
        if (i == 1) break;
    }
    switchblade_thumbs_destroy(tc);
    CHECK(g_live_images == 0);
    atomic_store(&g_desktop, NULL);
}

int main(void) {
    @autoreleasepool {
        g_dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:g_dir withIntermediateDirectories:YES attributes:nil error:nil];

        NSString *r = fp_load(7, put(@"a.txt", "h\xc3\xa9llo\n", 7), true);
        CHECK(head(r).count == 12 && [head(r)[0] isEqualToString:@"7"] && [head(r)[1] isEqualToString:@"ok"]);
        CHECK([body(r) isEqualToString:@"héllo\n"]);
        CHECK([body(fp_load(1, put(@"l1.txt", "caf\xe9\n", 5), true)) isEqualToString:@"café\n"]);
        CHECK([body(fp_load(1, put(@"bom.txt", "\xef\xbb\xbfhi", 5), true)) isEqualToString:@"hi"]);
        CHECK([body(fp_load(1, put(@"u16.txt", "\xff\xfeh\0i\0", 6), true)) isEqualToString:@"hi"]);
        CHECK([head(fp_load(1, put(@"bin.dat", "a\0b", 3), true))[1] isEqualToString:@"binary"]);
        CHECK([head(fp_load(1, put(@"empty.txt", "", 0), true))[1] isEqualToString:@"ok"]);

        // A cut head never ends inside a character.
        NSMutableData *big = [NSMutableData data];
        while (big.length < FP_TEXT_CAP + 100u) [big appendBytes:"a\xe2\x82\xac" length:4];
        [big replaceBytesInRange:NSMakeRange(0, 0) withBytes:"x" length:1];
        r = fp_load(1, put(@"big.txt", big.bytes, big.length), true);
        CHECK([head(r)[9] isEqualToString:@"1"] && body(r).length > 1000 && [body(r) rangeOfString:@"\ufffd"].location == NSNotFound);
        CHECK([body(r) lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= FP_TEXT_CAP);

        CHECK([head(fp_load(1, [g_dir stringByAppendingPathComponent:@"nope"], true))[1] isEqualToString:@"missing"]);
        NSString *locked = put(@"locked.txt", "x", 1);
        chmod(locked.fileSystemRepresentation, 0);
        CHECK([head(fp_load(1, locked, true))[1] isEqualToString:@"denied"]);
        NSString *fifo = [g_dir stringByAppendingPathComponent:@"pipe.txt"];
        CHECK(mkfifo(fifo.fileSystemRepresentation, 0600) == 0);
        CHECK([head(fp_load(1, fifo, true))[1] isEqualToString:@"special"]);
        // TypeScript is not an MPEG transport stream.
        CHECK(head(fp_load(1, put(@"a.ts", "let a = 1", 9), true))[10].length == 0);

        NSString *sub = [g_dir stringByAppendingPathComponent:@"folder"];
        [NSFileManager.defaultManager createDirectoryAtPath:[sub stringByAppendingPathComponent:@"z dir"] withIntermediateDirectories:YES attributes:nil error:nil];
        put(@"folder/b\tname.txt", "x", 1);
        put(@"folder/.hidden", "x", 1);
        r = fp_load(1, sub, false);
        CHECK([head(r)[8] isEqualToString:@"2"] && [body(r) hasSuffix:@"z dir/\n"]);
        NSString *link = [g_dir stringByAppendingPathComponent:@"link"];
        [NSFileManager.defaultManager createSymbolicLinkAtPath:link withDestinationPath:sub error:nil];
        CHECK([head(fp_load(1, link, false))[8] isEqualToString:@"2"]);

        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:3000 pixelsHigh:1000 bitsPerSample:8
            samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        NSString *img = put(@"wide.png", png.bytes, png.length);
        r = fp_load(1, img, false);
        CHECK([head(r)[5] isEqualToString:@"3000"] && [head(r)[6] isEqualToString:@"1000"]);
        SwitchbladeFileStage stage = { .w_pt = 385, .h_pt = 238, .scale = 2, .radius_pt = 7 };
        uint16_t w = 0, h = 0;
        uint8_t *px = switchblade_file_preview_raster(img, stage, ^bool { return false; }, &w, &h);
        CHECK(px && w == 770 && h == 257);
        free(px);
        // Nothing can draw random bytes, and an abandoned request does no work.
        CHECK(!switchblade_file_preview_raster(put(@"junk.png", "not a png", 9), stage, ^bool { return false; }, &w, &h));
        CHECK(!switchblade_file_preview_raster(put(@"p.html", "<h1>x</h1>", 10), stage, ^bool { return true; }, &w, &h));

        // HTML is drawn as written: its script never runs.
        const char *html = "<body style='margin:0;background:#0f0'><script>document.body.style.background='#f00'</script></body>";
        px = switchblade_file_preview_raster(put(@"s.html", html, strlen(html)), stage, ^bool { return false; }, &w, &h);
        const uint8_t *mid = px ? px + ((size_t)(h / 2) * w + w / 2) * 4u : NULL;
        CHECK(mid && mid[1] > 200 && mid[0] < 150);
        free(px);

        test_background(img, put(@"junk2.png", "still not a png", 15));

        chmod(locked.fileSystemRepresentation, 0600);
        [NSFileManager.defaultManager removeItemAtPath:g_dir error:nil];
    }
    if (g_fail == 0) puts("file_preview_mac_test: ok");
    return g_fail != 0;
}
