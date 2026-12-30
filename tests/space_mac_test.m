// Space Drive native side over a made-up drive: read-only search, cache state, commands, and the promise
// that a cloud-only file is never read. Run by scripts/fork-sync.sh native.
#include "../libs/switchblade_host/mac/file_preview_mac.m"
#include "../libs/switchblade_host/mac/space_mac.m"
#include <sys/time.h>

DESKTOP_INTERNAL _Atomic(SwitchbladeDesktop *) g_desktop;
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    (void)host; (void)kind; (void)mods; (void)a; (void)b;
    return 1;
}
static int g_fail;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static NSString *g_home;
static NSString *at(NSString *rel) { return [g_home stringByAppendingPathComponent:rel]; }

static void add(sqlite3 *db, NSString *rel, NSString *body, const char *tag, NSData *bytes, int age) {
    NSString *full = [at(@"Space") stringByAppendingPathComponent:rel];
    [NSFileManager.defaultManager createDirectoryAtPath:full.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    [bytes writeToFile:full atomically:YES];
    sqlite3_stmt *q;
    sqlite3_prepare_v2(db, "INSERT INTO docs(path, name, body) VALUES (?, ?, ?)", -1, &q, NULL);
    sqlite3_bind_text(q, 1, rel.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(q, 2, rel.lastPathComponent.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(q, 3, body.UTF8String, -1, SQLITE_TRANSIENT);
    CHECK(sqlite3_step(q) == SQLITE_DONE);
    sqlite3_finalize(q);
    sqlite3_prepare_v2(db, "INSERT INTO files VALUES (?, 1, ?, ?, 'text', 0, ?)", -1, &q, NULL);
    sqlite3_bind_text(q, 1, rel.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_int64(q, 2, (1700000000ll - age) * 1000000);
    sqlite3_bind_int64(q, 3, (sqlite3_int64)bytes.length);
    sqlite3_bind_int64(q, 4, sqlite3_last_insert_rowid(db));
    CHECK(sqlite3_step(q) == SQLITE_DONE);
    sqlite3_finalize(q);
    if (!tag) return;
    sqlite3_prepare_v2(db, "INSERT INTO tagstate VALUES (?, ?)", -1, &q, NULL);
    sqlite3_bind_text(q, 1, rel.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(q, 2, tag, -1, SQLITE_STATIC);
    CHECK(sqlite3_step(q) == SQLITE_DONE);
    sqlite3_finalize(q);
}

static NSString *take(void) {
    static uint8_t buf[1 << 20];
    uint64_t n = switchblade_mac_space_read(7, buf, sizeof(buf));
    return n ? [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding] : nil;
}
static NSArray<NSString *> *search(uint64_t seq, NSString *q) {
    NSData *d = [q dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(switchblade_mac_space_search(7, seq, d.bytes, d.length) == 1);
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *r = take(); r; r = take()) [out addObject:r];
    return out;
}

// When a file was last read. Clearing it first makes any read show, whatever the volume's atime policy.
static void clear_atime(NSString *path) {
    struct stat sb;
    stat(path.fileSystemRepresentation, &sb);
    struct timeval t[2] = { { 1000, 0 }, { sb.st_mtimespec.tv_sec, 0 } };
    CHECK(utimes(path.fileSystemRepresentation, t) == 0);
}
static bool was_read(NSString *path) {
    struct stat sb;
    return stat(path.fileSystemRepresentation, &sb) != 0 || sb.st_atimespec.tv_sec != 1000;
}

int main(void) {
    @autoreleasepool {
        char tmpl[] = "/tmp/sb-space-test.XXXXXX";
        char real[PATH_MAX];
        CHECK(mkdtemp(tmpl) && realpath(tmpl, real));
        g_home = @(real);
        setenv("SWITCHBLADE_SPACE_HOME", real, 1);
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *d in @[ @"Space", @".juicefs/tools", @".local/bin", @"Projects" ])
            [fm createDirectoryAtPath:at(d) withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *db_path = at(@".juicefs/tools/search.db");
        sqlite3 *db;
        CHECK(sqlite3_open(db_path.fileSystemRepresentation, &db) == SQLITE_OK);
        CHECK(sqlite3_exec(db, "PRAGMA journal_mode=WAL;"
            "CREATE TABLE files (path TEXT PRIMARY KEY, inode INTEGER, mtime INTEGER, size INTEGER, kind TEXT, indexed_at INTEGER, doc INTEGER);"
            "CREATE VIRTUAL TABLE docs USING fts5(path UNINDEXED, name, body, tokenize='porter unicode61 remove_diacritics 2');"
            "CREATE TABLE tagstate (path TEXT PRIMARY KEY, tag TEXT);", NULL, NULL, NULL) == SQLITE_OK);
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:64 pixelsHigh:64 bitsPerSample:8
            samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        NSData *(^txt)(NSString *) = ^NSData *(NSString *s) { return [s dataUsingEncoding:NSUTF8StringEncoding]; };
        add(db, @"Writing/Harbor plan.md", @"# Plan\nShip the lighthouse", NULL, txt(@"# Plan\nShip the lighthouse"), 1);
        add(db, @"Pics/cloud harbor.png", @"", NULL, png, 2);
        add(db, @"Pics/local harbor.png", @"", "On this Mac\n4", png, 3);
        add(db, @"Pics/half.png", @"", "Downloading\n5", png, 4);
        add(db, @"Clips/cloud.mp4", @"", NULL, txt(@"not really a video"), 5);
        add(db, @"Clips/cloud.mkv", @"", NULL, txt(@"not really a video"), 5);
        add(db, @"Pages/cloud.html", @"<h1>Hi</h1>", NULL, txt(@"<h1>Hi</h1>"), 5);
        add(db, @"Docs/cloud.pdf", @"Words from the index", NULL, txt(@"%PDF-1.4"), 6);
        add(db, @"Docs/noext", @"plain words", NULL, txt(@"plain words"), 6);
        add(db, @"Adopted/Projects/app/notes.md", @"stored in place", NULL, txt(@"stored in place"), 7);
        add(db, @"Edited.md", @"old text", "On this Mac\n4", txt(@"old text"), 8);
        sqlite3_close(db);
        [fm createSymbolicLinkAtPath:at(@"Projects/app") withDestinationPath:at(@"Space/Adopted/Projects/app") error:nil];

        static SwitchbladeDesktop desk;
        desk.host = 7;
        desk.headless = true;
        atomic_store(&g_desktop, &desk);

        // Everything beside the index, with sizes and dates, so any write there shows. Then once more with no
        // WAL files at all, which is how the drive's own indexer leaves it.
        NSString *(^beside)(void) = ^NSString *{
            NSMutableString *out = [NSMutableString string];
            for (NSString *n in [[fm contentsOfDirectoryAtPath:at(@".juicefs/tools") error:nil] sortedArrayUsingSelector:@selector(compare:)]) {
                struct stat sb;
                stat(at([@".juicefs/tools" stringByAppendingPathComponent:n]).fileSystemRepresentation, &sb);
                [out appendFormat:@"%@ %lld %ld.%ld\n", n, sb.st_size, sb.st_mtimespec.tv_sec, sb.st_mtimespec.tv_nsec];
            }
            return out;
        };
        NSString *before = beside();
        CHECK([search(90, @"harbor")[0] hasPrefix:@"S\t90\tnames\t3\t"]);
        CHECK([beside() isEqualToString:before]);
        for (NSString *side in @[ @"-wal", @"-shm" ]) [fm removeItemAtPath:[db_path stringByAppendingString:side] error:nil];
        before = beside();

        // Names first, then matches inside files, each file once.
        NSArray<NSString *> *r = search(1, @"harbor");
        CHECK(r.count == 2 && [r[0] hasPrefix:@"S\t1\tnames\t3\t"] && [r[1] hasPrefix:@"S\t1\tcontent\t0\t"]);
        CHECK([r[0] containsString:@"Pics/local harbor.png\t"] && [r[0] containsString:@"\tlocal\t"] && [r[0] containsString:@"\tcloud\t"]);
        r = search(2, @"lighth");
        CHECK(r.count == 2 && [r[0] hasPrefix:@"S\t2\tnames\t0"] && [r[1] containsString:@"Harbor plan.md"] && [r[1] containsString:@"lighthouse"]);
        CHECK([search(3, @"")[0] hasPrefix:@"S\t3\tdone\t11"]);
        // Syntax passes through, and half-typed or hostile syntax falls back to its words.
        CHECK([search(4, @"\"harbor plan\"")[0] containsString:@"Harbor plan.md"]);
        CHECK([search(5, @"\"harbor pl")[0] containsString:@"Harbor plan.md"]);
        CHECK([search(6, @"harbor'); DROP TABLE files; --")[0] hasPrefix:@"S\t6\t"]);
        CHECK([search(7, @"!!!")[0] hasPrefix:@"S\t7\tdone\t"]);
        CHECK([search(8, @"harbor*:^{")[0] hasPrefix:@"S\t8\t"]);

        // Searching leaves nothing beside the index, and does not change it.
        CHECK([beside() isEqualToString:before] && [before hasPrefix:@"search.db "] && ![before containsString:@"wal"]);
        // While the indexer has it open, fresh rows show and its WAL is left alone.
        CHECK(sqlite3_open(db_path.fileSystemRepresentation, &db) == SQLITE_OK);
        add(db, @"Fresh zebra.md", @"", NULL, txt(@"z"), 0);
        CHECK([fm fileExistsAtPath:[db_path stringByAppendingString:@"-wal"]]);
        CHECK([search(9, @"zebra")[0] containsString:@"Fresh zebra.md"]);
        CHECK(sqlite3_exec(db, "INSERT INTO tagstate VALUES ('Fresh zebra.md', NULL)", NULL, NULL, NULL) == SQLITE_OK);
        sqlite3_close(db);

        CHECK(switchblade_space_state(at(@"Space/Pics/cloud harbor.png"), NULL, NULL) == SPACE_CLOUD_ONLY);
        CHECK(switchblade_space_state(at(@"Space/Pics/half.png"), NULL, NULL) == SPACE_DOWNLOADING);
        CHECK(switchblade_space_state(at(@"Space/Pics/local harbor.png"), NULL, NULL) == SPACE_ON_THIS_MAC);
        CHECK(switchblade_space_state(at(@"Projects/app/notes.md"), NULL, NULL) == SPACE_CLOUD_ONLY);
        CHECK(switchblade_space_state(@"/etc/hosts", NULL, NULL) == SPACE_NOT_IN_DRIVE);
        [txt(@"never indexed") writeToFile:at(@"Space/unknown.txt") atomically:YES];
        CHECK(switchblade_space_state(at(@"Space/unknown.txt"), NULL, NULL) == SPACE_CLOUD_ONLY);
        // Changed since the index saw it: the old tag no longer vouches for it.
        [txt(@"much longer new text") writeToFile:at(@"Space/Edited.md") atomically:YES];
        CHECK(switchblade_space_state(at(@"Space/Edited.md"), NULL, NULL) == SPACE_CLOUD_ONLY);

        // The promise: preview every cloud-only kind, both ways in, and nothing is read.
        SwitchbladeFileStage stage = { .w_pt = 385, .h_pt = 238, .scale = 2, .radius_pt = 7 };
        uint16_t w = 0, h = 0;
        NSArray *cloud = @[ @"Space/Writing/Harbor plan.md", @"Space/Pics/cloud harbor.png", @"Space/Pics/half.png", @"Space/Clips/cloud.mp4",
            @"Space/Clips/cloud.mkv", @"Space/Pages/cloud.html", @"Space/Docs/cloud.pdf", @"Space/Docs/noext", @"Space/unknown.txt", @"Projects/app/notes.md" ];
        for (NSString *rel in cloud) {
            clear_atime(at(rel));
            for (int text = 0; text < 2; text++) {
                NSString *rec = fp_load(1, at(rel), text != 0);
                NSArray *f = [[rec componentsSeparatedByString:@"\n"][0] componentsSeparatedByString:@"\t"];
                CHECK(f.count == 12 && [f[1] isEqualToString:@"space"]);
            }
            CHECK(!switchblade_file_preview_raster(at(rel), stage, ^bool { return false; }, &w, &h));
            if (was_read(at(rel))) { fprintf(stderr, "READ %s\n", rel.UTF8String); g_fail++; }
        }
        CHECK([fp_load(1, at(@"Space/Docs/cloud.pdf"), false) hasSuffix:@"\nWords from the index"]);
        CHECK([fp_load(1, at(@"Projects/app/notes.md"), true) hasSuffix:@"\tcloud\nstored in place"]);
        // The tripwire works: a file that is on this Mac is read, and drawn.
        clear_atime(at(@"Space/Pics/local harbor.png"));
        uint8_t *px = switchblade_file_preview_raster(at(@"Space/Pics/local harbor.png"), stage, ^bool { return false; }, &w, &h);
        CHECK(px && w == 64 && was_read(at(@"Space/Pics/local harbor.png")));
        free(px);

        // Commands get their arguments whole, with stderr kept out of the reply.
        NSString *tool = at(@".local/bin/space");
        [txt(@"#!/bin/sh\necho noise >&2\nfor a in \"$@\"; do printf '[%s]' \"$a\"; done\nexit 3\n") writeToFile:tool atomically:YES];
        chmod(tool.fileSystemRepresentation, 0755);
        NSData *args = txt(@"share\n/a b/$(touch x)'\"; echo\n--json");
        CHECK(switchblade_mac_space_run(7, 5, args.bytes, args.length) == 1);
        CHECK([take() isEqualToString:@"R\t5\t3\n[share][/a b/$(touch x)'\"; echo][--json]"]);
        [fm removeItemAtPath:tool error:nil];
        CHECK(switchblade_mac_space_run(7, 6, args.bytes, args.length) == 0);
        [fm removeItemAtPath:at(@".juicefs") error:nil];
        CHECK([search(10, @"harbor")[0] hasPrefix:@"S\t10\terror"]);
        CHECK(switchblade_space_state(at(@"Space/Pics/local harbor.png"), NULL, NULL) == SPACE_CLOUD_ONLY);

        atomic_store(&g_desktop, NULL);
        [fm removeItemAtPath:g_home error:nil];
    }
    if (g_fail == 0) puts("space_mac_test: ok");
    return g_fail != 0;
}
