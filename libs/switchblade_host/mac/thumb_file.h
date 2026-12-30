// Files preview slots for thumb_mac.m, over switchblade_file_preview_raster (file_preview_mac.m).
#pragma once

static void upload_file_preview(SwitchbladeThumbCache *tc, uint64_t key, uint64_t phash, uint16_t w, uint16_t h, const uint8_t *rgba) {
    uint32_t old = file_slot_to_reuse(tc);
    if (old < THUMB_SLOT_CAP) {
        (void)blood_ui_image_release(tc->host, old + 1u);
        tc->slots[old] = (ThumbSlot){ 0 };
    }
    uint32_t id = upload_into_cache(tc, key, phash, w, h, rgba);
    if (id > 0 && id <= THUMB_SLOT_CAP) tc->slots[id - 1u].file = true;
}

static uint8_t *decode_file_preview(const uint8_t *spec, size_t len, SwitchbladeFileStage stage, bool (^stale)(void), uint16_t *w, uint16_t *h) {
    const uint8_t *tab = memchr(spec, '\t', len);
    if (!tab) return NULL;
    size_t at = (size_t)(tab - spec) + 1u;
    NSString *path = g2_ns_from_utf8(spec + at, len - at);
    uint8_t *rgba = path.isAbsolutePath ? switchblade_file_preview_raster(path, stage, stale, w, h) : NULL;
    if (rgba) unpremultiply_rgba8(rgba, *w, *h);
    return rgba;
}

// Files preview pixels for spec: a cached slot was already ruled out. Only the newest selection is
// decoded, on its own queue, so a slow video never holds up icons elsewhere.
static uint64_t resolve_file_preview(SwitchbladeThumbCache *tc, uint64_t key, const uint8_t *spec, uint64_t len, SwitchbladeFileStage stage) {
    uint64_t phash = g2_fnv1a64_nonzero(spec, (size_t)len);
    pthread_mutex_lock(&tc->mu);
    tc->file_want = key;
    bool failed = is_failed_locked(tc, key);
    bool start = !failed && !tc->headless && mark_inflight_locked(tc, key, phash);
    pthread_mutex_unlock(&tc->mu);
    if (failed) return THUMB_NONE;
    if (tc->headless) {
        uint16_t w = 0, h = 0;
        uint8_t *rgba = decode_file_preview(spec, (size_t)len, stage, ^bool { return false; }, &w, &h);
        if (rgba) upload_file_preview(tc, key, phash, w, h, rgba);
        free(rgba);
        for (uint32_t i = 0; rgba && i < THUMB_SLOT_CAP; i++) {
            if (tc->slots[i].used && tc->slots[i].key == key) return (uint64_t)(i + 1u) | ((uint64_t)w << 32) | ((uint64_t)h << 48);
        }
        pthread_mutex_lock(&tc->mu);
        mark_failed_locked(tc, key, phash);
        pthread_mutex_unlock(&tc->mu);
        return THUMB_NONE;
    }
    if (!start) return 0;
    NSData *copy = [NSData dataWithBytes:spec length:(NSUInteger)len];
    dispatch_async(tc->file_q, ^{
        @autoreleasepool {
            bool (^stale)(void) = ^bool {
                if (atomic_load(&tc->shutdown)) return true;
                pthread_mutex_lock(&tc->mu);
                bool old = tc->file_want != key;
                pthread_mutex_unlock(&tc->mu);
                return old;
            };
            uint16_t w = 0, h = 0;
            uint8_t *rgba = stale() ? NULL : decode_file_preview(copy.bytes, copy.length, stage, stale, &w, &h);
            if (atomic_load(&tc->shutdown)) {
                free(rgba);
                return;
            }
            bool dropped = false;
            if (!rgba) {
                // An abandoned decode is not a failure. If the selection came back meanwhile, the tick below retries it.
                pthread_mutex_lock(&tc->mu);
                dropped = tc->file_want != key;
                if (dropped) clear_inflight_locked(tc, key);
                pthread_mutex_unlock(&tc->mu);
            }
            bool failed = !rgba;
            if (!dropped) commit_ready(tc, key, phash, w, h, true, rgba);
            if (failed) (void)blood_ui_post_event(tc->host, SWITCHBLADE_EV_TICK, 0u, SWITCHBLADE_TICK_ANIMATION, 0);
        }
    });
    return 0;
}
