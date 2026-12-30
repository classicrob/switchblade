// Rob's Space Drive: a JuiceFS folder at ~/Space whose data lives in Backblaze B2 (fork only).
#pragma once
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

typedef enum {
    SPACE_NOT_IN_DRIVE = 0,
    SPACE_CLOUD_ONLY,   // reading it would download
    SPACE_DOWNLOADING,  // kept offline, not complete yet: reading may still download
    SPACE_ON_THIS_MAC,
    SPACE_OFFLINE,      // kept offline and complete
} SwitchbladeSpaceState;

static inline bool switchblade_space_readable(SwitchbladeSpaceState s) {
    return s == SPACE_NOT_IN_DRIVE || s >= SPACE_ON_THIS_MAC;
}
const char *switchblade_space_state_name(SwitchbladeSpaceState s);

// Where path's bytes are, following folders "stored in place" into the drive. Answers from metadata and
// the search index alone, so it never reads file data. With text, also returns the head of the indexed text.
SwitchbladeSpaceState switchblade_space_state(NSString *path, NSString **text, bool *cut);
