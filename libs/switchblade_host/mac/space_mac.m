// Space Drive search, cache state and commands (libs/switchblade_host/mac/space_mac.m).
// Reads only ~/.juicefs/tools/search.db, the index the `space` command keeps, and never writes to it or
// beside it. Every change goes through the `space` command. The drive itself is never walked.
#import <Cocoa/Cocoa.h>
#include <sqlite3.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include "desktop_internal.h"
#include "space_mac.h"
#include "switchblade_internal.h"
#include "switchblade_mac_util.h"

#define SP_LIMIT       40
// A frame or two to rank names; after that the newest matches do.
#define SP_NAMES_NS    (25ull * NSEC_PER_MSEC)
#define SP_CONTENT_NS  (150ull * NSEC_PER_MSEC)
#define SP_NEWEST_NS   (400ull * NSEC_PER_MSEC)
// Nothing is being typed, and a cold index has to come off the disk.
#define SP_RECENT_NS   (3ull * NSEC_PER_SEC)
#define SP_LOOKUP_NS   (500ull * NSEC_PER_MSEC)
#define SP_TEXT_CHARS  32768
#define SP_OUTPUT_CAP  (1024u * 1024u)

// Rank inside FTS5 first and join only the winners: files.doc has no index, so joining first costs
// ~135 ms on 858k rows whatever the query.
#define SP_JOIN "SELECT docs.path, files.size, files.kind, files.mtime, tagstate.tag, t.s FROM t " \
    "JOIN docs ON docs.rowid = t.r JOIN files ON files.path = docs.path " \
    "LEFT JOIN tagstate ON tagstate.path = docs.path ORDER BY t.k, files.mtime DESC"
#define SP_RANKED(snip) "WITH t AS MATERIALIZED (SELECT rowid r, bm25(docs, 0.0, 5.0, 1.0) k, " snip " s " \
    "FROM docs WHERE docs MATCH ?1 ORDER BY k LIMIT ?2) " SP_JOIN
#define SP_NEWEST(snip) "WITH t AS MATERIALIZED (SELECT rowid r, -rowid k, " snip " s " \
    "FROM docs WHERE docs MATCH ?1 ORDER BY rowid DESC LIMIT ?2) " SP_JOIN
// Sort bare rows first: joining before the sort would look up all 858k.
#define SP_RECENT "WITH t AS MATERIALIZED (SELECT path p, mtime m FROM files WHERE path NOT LIKE 'Adopted/.%' ORDER BY mtime DESC LIMIT ?2) " \
    "SELECT files.path, files.size, files.kind, files.mtime, tagstate.tag, '' FROM t JOIN files ON files.path = t.p " \
    "LEFT JOIN tagstate ON tagstate.path = t.p ORDER BY t.m DESC"
#define SP_SNIPPET "snippet(docs, 2, '', '', '…', 12)"

static G2TsvFifo g_sp_out = G2_TSV_FIFO_INIT(32);
static _Atomic uint64_t g_sp_want;

typedef struct {
    uint64_t deadline;
    uint64_t seq; // 0: only the deadline applies
} SpBudget;

typedef struct {
    sqlite3 *db;
    char path[PATH_MAX];
    bool frozen; // opened immutable: nobody was writing then
    struct stat was;
} SpDb;

// $SWITCHBLADE_SPACE_HOME points tests and screenshots at a made-up drive.
static NSString *sp_home(void) {
    const char *e = getenv("SWITCHBLADE_SPACE_HOME");
    return e && e[0] ? @(e) : NSHomeDirectory();
}

static int sp_over_budget(void *ctx) {
    const SpBudget *b = ctx;
    return g2_mono_ns() > b->deadline || (b->seq != 0 && atomic_load(&g_sp_want) != b->seq);
}

static bool sp_wal_live(const char *db) {
    char side[PATH_MAX + 8];
    struct stat sb;
    snprintf(side, sizeof(side), "%s-wal", db);
    return stat(side, &sb) == 0;
}

// The index is in WAL mode, and a plain read-only open would need SQLite to create its -shm file. While
// no writer is connected there is no WAL either, so the file is complete and can be opened immutable,
// which creates nothing. With a writer connected, its own -shm is there to join, read-only.
static bool sp_open(SpDb *d) {
    *d = (SpDb){ 0 };
    if (![[sp_home() stringByAppendingPathComponent:@".juicefs/tools/search.db"] getFileSystemRepresentation:d->path maxLength:sizeof(d->path)]) return false;
    if (stat(d->path, &d->was) != 0) return false;
    d->frozen = !sp_wal_live(d->path);
    NSString *esc = [@(d->path) stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSString *uri = [NSString stringWithFormat:@"file:%@?mode=ro&%@", esc, d->frozen ? @"immutable=1" : @"readonly_shm=1"];
    if (sqlite3_open_v2(uri.UTF8String, &d->db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        sqlite3_close(d->db);
        d->db = NULL;
        return false;
    }
    sqlite3_busy_timeout(d->db, 20);
    // No memory map: the indexer may truncate the file under an immutable reader.
    sqlite3_exec(d->db, "PRAGMA query_only=1; PRAGMA mmap_size=0; PRAGMA cache_size=-16384", NULL, NULL, NULL);
    return true;
}

// Closes, and says whether an immutable read stayed true: a writer that arrived meanwhile spoils it.
static bool sp_close(SpDb *d) {
    sqlite3_close(d->db);
    if (!d->frozen) return true;
    struct stat now;
    return stat(d->path, &now) == 0 && !sp_wal_live(d->path) && now.st_size == d->was.st_size
        && memcmp(&now.st_mtimespec, &d->was.st_mtimespec, sizeof(now.st_mtimespec)) == 0;
}

static SwitchbladeSpaceState sp_state_from_tag(const char *tag) {
    // Finder tags are "Name\n<color>".
    if (!tag) return SPACE_CLOUD_ONLY;
    if (strncmp(tag, "On this Mac", 11) == 0) return SPACE_ON_THIS_MAC;
    if (strncmp(tag, "Offline", 7) == 0) return SPACE_OFFLINE;
    if (strncmp(tag, "Downloading", 11) == 0) return SPACE_DOWNLOADING;
    return SPACE_CLOUD_ONLY;
}

const char *switchblade_space_state_name(SwitchbladeSpaceState s) {
    switch (s) {
        case SPACE_NOT_IN_DRIVE: return "";
        case SPACE_CLOUD_ONLY: return "cloud";
        case SPACE_DOWNLOADING: return "downloading";
        case SPACE_ON_THIS_MAC: return "local";
        case SPACE_OFFLINE: return "offline";
    }
    return "cloud";
}

SwitchbladeSpaceState switchblade_space_state(NSString *path, NSString **text, bool *cut) {
    char real[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, real)) return SPACE_NOT_IN_DRIVE;
    NSString *mount = [sp_home() stringByAppendingPathComponent:@"Space"];
    char root[PATH_MAX];
    if (!realpath(mount.fileSystemRepresentation, root)) return SPACE_NOT_IN_DRIVE;
    size_t n = strlen(root);
    if (strncmp(real, root, n) != 0 || (real[n] != '/' && real[n] != '\0')) return SPACE_NOT_IN_DRIVE;
    const char *rel = real[n] ? real + n + 1 : "";
    // Anything unknown counts as cloud-only: a wrong guess that way costs a preview, the other a download.
    SwitchbladeSpaceState state = SPACE_CLOUD_ONLY;
    for (int attempt = 0; attempt < 2; attempt++) {
        SpDb d;
        if (!sp_open(&d)) return SPACE_CLOUD_ONLY;
        SpBudget budget = { .deadline = g2_mono_ns() + SP_LOOKUP_NS };
        sqlite3_progress_handler(d.db, 2000, sp_over_budget, &budget);
        SwitchbladeSpaceState got = SPACE_CLOUD_ONLY;
        NSString *body = nil;
        sqlite3_stmt *q = NULL;
        // The index row must match the file as it is now, or the tag describes an older version.
        if (sqlite3_prepare_v2(d.db, "SELECT tagstate.tag, files.doc, files.size FROM files "
                "LEFT JOIN tagstate ON tagstate.path = files.path WHERE files.path = ?1", -1, &q, NULL) == SQLITE_OK) {
            sqlite3_bind_text(q, 1, rel, -1, SQLITE_STATIC);
            if (sqlite3_step(q) == SQLITE_ROW) {
                struct stat sb;
                bool same = stat(real, &sb) == 0 && sb.st_size == sqlite3_column_int64(q, 2);
                if (same) got = sp_state_from_tag((const char *)sqlite3_column_text(q, 0));
                sqlite3_stmt *b = NULL;
                if (text && sqlite3_column_type(q, 1) != SQLITE_NULL
                    && sqlite3_prepare_v2(d.db, "SELECT substr(body, 1, ?2) FROM docs WHERE rowid = ?1", -1, &b, NULL) == SQLITE_OK) {
                    sqlite3_bind_int64(b, 1, sqlite3_column_int64(q, 1));
                    sqlite3_bind_int(b, 2, SP_TEXT_CHARS + 1);
                    if (sqlite3_step(b) == SQLITE_ROW && sqlite3_column_bytes(b, 0) > 0) body = @((const char *)sqlite3_column_text(b, 0));
                }
                sqlite3_finalize(b);
            }
        }
        sqlite3_finalize(q);
        if (!sp_close(&d)) continue;
        state = got;
        if (text && body) {
            *cut = body.length > SP_TEXT_CHARS / 2 && [body lengthOfBytesUsingEncoding:NSUTF32LittleEndianStringEncoding] / 4u > SP_TEXT_CHARS;
            *text = body;
        }
        break;
    }
    return state;
}

// Rob's words as FTS5: each a quoted phrase, the last one a prefix so results track typing. A query with
// quotes, OR, NOT or NEAR is passed through as written, like the `space search` command does.
static NSString *sp_match(NSString *query, bool raw) {
    if (raw) return query;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *w in [query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if ([w rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet].location == NSNotFound) continue;
        [out addObject:[NSString stringWithFormat:@"\"%@\"", [w stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""]]];
    }
    if (out.count == 0) return nil;
    if (![query hasSuffix:@" "]) out[out.count - 1] = [out.lastObject stringByAppendingString:@"*"];
    return [out componentsJoinedByString:@" "];
}

static bool sp_is_raw(NSString *q) {
    return [q containsString:@"\""] || [q containsString:@" OR "] || [q containsString:@" NOT "] || [q containsString:@"NEAR("];
}

// A snippet on one line, its runs of whitespace closed up.
static NSString *sp_one_line(const char *snip) {
    NSString *s = snip ? @(snip) : nil;
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *w in [s componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) if (w.length) [words addObject:w];
    return g2_tsv_escape([words componentsJoinedByString:@" "]);
}

// One result list: 1 done, 0 out of budget (partial rows dropped), -1 bad query or no index.
static int sp_collect(const char *sql, NSString *match, int limit, SpBudget budget, NSMutableSet<NSString *> *seen, NSMutableString *rows, uint32_t *count) {
    for (int attempt = 0; attempt < 2; attempt++) {
        SpDb d;
        if (!sp_open(&d)) return -1;
        sqlite3_progress_handler(d.db, 2000, sp_over_budget, &budget);
        sqlite3_stmt *q = NULL;
        NSMutableArray<NSArray<NSString *> *> *got = [NSMutableArray array];
        int rc = sqlite3_prepare_v2(d.db, sql, -1, &q, NULL);
        if (rc == SQLITE_OK) {
            if (match) sqlite3_bind_text(q, 1, match.UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(q, 2, limit);
            while ((rc = sqlite3_step(q)) == SQLITE_ROW) {
                const char *path = (const char *)sqlite3_column_text(q, 0), *snip = (const char *)sqlite3_column_text(q, 5);
                NSString *p = path ? @(path) : nil;
                if (!p) continue;
                [got addObject:@[ p, [NSString stringWithFormat:@"%@\t%lld\t%s\t%lld\t%s\t%@\n", g2_tsv_escape(p),
                    sqlite3_column_int64(q, 1), (const char *)sqlite3_column_text(q, 2) ?: "", sqlite3_column_int64(q, 3) / 1000000,
                    switchblade_space_state_name(sp_state_from_tag((const char *)sqlite3_column_text(q, 4))), sp_one_line(snip)] ]];
            }
        }
        sqlite3_finalize(q);
        if (!sp_close(&d) && attempt == 0) continue;
        if (rc == SQLITE_INTERRUPT) return 0;
        if (rc != SQLITE_DONE) return -1;
        for (NSArray<NSString *> *r in got) {
            if ([seen containsObject:r[0]] || *count >= SP_LIMIT) continue;
            [seen addObject:r[0]];
            [rows appendString:r[1]];
            (*count)++;
        }
        return 1;
    }
    return 0;
}

static void sp_post(uint64_t host, NSString *rec) {
    g2_tsv_fifo_push(&g_sp_out, rec);
    if (desktop_for(host)) (void)blood_ui_post_event(host, SWITCHBLADE_EV_TICK, 0u, SWITCHBLADE_TICK_ANIMATION, 0);
}

// Posts "S seq stage count ms\n" and its rows. File names come first; matches inside files follow.
static void sp_search(uint64_t host, uint64_t seq, NSString *query) {
    uint64_t t0 = g2_mono_ns();
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableString *rows = [NSMutableString string];
    uint32_t count = 0;
    bool raw = sp_is_raw(query);
    NSString *match = sp_match(query, raw);
    int rc;
    if (!match) {
        rc = sp_collect(SP_RECENT, nil, SP_LIMIT, (SpBudget){ g2_mono_ns() + SP_RECENT_NS, seq }, seen, rows, &count);
    } else {
        NSString *names = [NSString stringWithFormat:@"name : (%@)", match];
        // One or two letters match too much to rank in time, so don't try.
        rc = query.length <= 2 ? 0 : sp_collect(SP_RANKED("''"), names, SP_LIMIT, (SpBudget){ g2_mono_ns() + SP_NAMES_NS, seq }, seen, rows, &count);
        if (rc < 0 && raw) {
            // Half-typed syntax: fall back to its words.
            match = sp_match([query stringByReplacingOccurrencesOfString:@"\"" withString:@" "], false);
            names = match ? [NSString stringWithFormat:@"name : (%@)", match] : nil;
            if (names) rc = sp_collect(SP_RANKED("''"), names, SP_LIMIT, (SpBudget){ g2_mono_ns() + SP_NAMES_NS, seq }, seen, rows, &count);
        }
        if (rc == 0 && names && atomic_load(&g_sp_want) == seq) rc = sp_collect(SP_NEWEST("''"), names, SP_LIMIT, (SpBudget){ g2_mono_ns() + SP_NEWEST_NS, seq }, seen, rows, &count);
    }
    if (atomic_load(&g_sp_want) != seq) return;
    bool more = match && rc >= 0 && count < SP_LIMIT && query.length >= 3;
    sp_post(host, [NSString stringWithFormat:@"S\t%llu\t%s\t%u\t%.1f\n%@", seq, rc < 0 ? "error" : more ? "names" : "done", count, (double)(g2_mono_ns() - t0) / 1e6, rows]);
    if (!more) return;
    [rows setString:@""];
    uint32_t before = count;
    if (sp_collect(SP_RANKED(SP_SNIPPET), match, SP_LIMIT, (SpBudget){ g2_mono_ns() + SP_CONTENT_NS, seq }, seen, rows, &count) == 0 && atomic_load(&g_sp_want) == seq) {
        (void)sp_collect(SP_NEWEST(SP_SNIPPET), match, SP_LIMIT, (SpBudget){ g2_mono_ns() + SP_NEWEST_NS, seq }, seen, rows, &count);
    }
    if (atomic_load(&g_sp_want) != seq) return;
    sp_post(host, [NSString stringWithFormat:@"S\t%llu\tcontent\t%u\t%.1f\n%@", seq, count - before, (double)(g2_mono_ns() - t0) / 1e6, rows]);
}

uint64_t switchblade_mac_space_search(uint64_t host, uint64_t seq, const uint8_t *query, uint64_t query_len) {
    SwitchbladeDesktop *d = desktop_for(host);
    if (!d) return 0;
    atomic_store(&g_sp_want, seq);
    if (seq == 0) return 1;
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = g2_serial_queue("com.kitlangton.switchblade.space-search", QOS_CLASS_USER_INITIATED); });
    @autoreleasepool {
        NSString *text = g2_ns_from_utf8(query, query_len) ?: @"";
        void (^job)(void) = ^{ if (atomic_load(&g_sp_want) == seq) sp_search(host, seq, text); };
        if (d->headless) job(); else dispatch_async(q, job);
    }
    return 1;
}

// Runs `space <args>` (newline separated) and posts "R id exit\n" and its output.
uint64_t switchblade_mac_space_run(uint64_t host, uint64_t id, const uint8_t *args, uint64_t args_len) {
    SwitchbladeDesktop *d = desktop_for(host);
    if (!d || id == 0) return 0;
    @autoreleasepool {
        NSString *joined = g2_ns_from_utf8(args, args_len);
        NSString *bin = [sp_home() stringByAppendingPathComponent:@".local/bin/space"];
        if (joined.length == 0 || ![NSFileManager.defaultManager isExecutableFileAtPath:bin]) return 0;
        void (^job)(void) = ^{
            @autoreleasepool {
                NSTask *task = [NSTask new];
                task.executableURL = [NSURL fileURLWithPath:bin];
                task.arguments = [joined componentsSeparatedByString:@"\n"];
                task.currentDirectoryURL = [NSURL fileURLWithPath:sp_home()];
                task.environment = @{ @"HOME": sp_home(), @"USER": NSUserName(), @"LANG": @"en_US.UTF-8", @"PYTHONIOENCODING": @"utf-8",
                    @"PATH": @"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" };
                NSPipe *out = [NSPipe pipe];
                task.standardInput = NSFileHandle.fileHandleWithNullDevice;
                task.standardOutput = out;
                task.standardError = NSFileHandle.fileHandleWithNullDevice;
                NSData *data = nil;
                int code = -1;
                if ([task launchAndReturnError:nil]) {
                    data = [out.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
                    [task waitUntilExit];
                    code = task.terminationStatus;
                }
                NSString *text = data.length <= SP_OUTPUT_CAP ? [[NSString alloc] initWithData:data ?: NSData.data encoding:NSUTF8StringEncoding] : nil;
                sp_post(host, [NSString stringWithFormat:@"R\t%llu\t%d\n%@", id, text ? code : -1, text ?: @""]);
            }
        };
        if (d->headless) job(); else dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), job);
    }
    return 1;
}

// One finished search stage or command, or 0 when none is waiting.
uint64_t switchblade_mac_space_read(uint64_t host, uint8_t *buf, uint64_t cap) {
    if (!desktop_for(host)) return 0;
    return g2_tsv_fifo_drain(&g_sp_out, buf, cap);
}
