# Space Drive (fork only)

Rob's `~/Space` is a JuiceFS folder stored in Backblaze B2 and run by `~/.local/bin/space`. The launcher
offers it when both that command and `~/.juicefs/tools/search.db` exist.

- `sp ` or `space ` in Root opens it. Esc steps back. Each page is also a Root command: Search Space Drive,
  Space Status, Shared Links, Space Jobs, Kept Offline, Stored in Space, Archived.
- `src/space/space_drive.blood` is the pure model, `app_space.blood` the handlers, `view_space.blood` the
  side panel, `src/host/space_service.blood` the seam, `libs/switchblade_host/mac/space_mac.m` the native side.

Rules to keep when changing it:

1. **Browsing never downloads.** `switchblade_space_state` decides from the index's `tagstate` table, and
   `file_preview_mac.m` asks it before touching any file. Unknown means cloud-only. Row icons go by extension.
   The table is refreshed every 5 minutes, so a file evicted from the cache since then can still look local.
2. **The index is read-only.** With no writer connected it is opened `immutable`, which creates no `-shm` or
   `-wal`; otherwise with `readonly_shm`. Never open `~/.juicefs/space.db`.
3. **Changes go through `space … --json`,** with absolute paths. Store, archive, bring back and restore ask first.
4. **Rank before joining.** `files.doc` has no index, so joining first costs ~135 ms on every query.

`tests/space_mac_test.m` holds 1 and 2 with a tripwire on every cloud-only file. `SWITCHBLADE_SPACE_HOME` points
an offscreen run at a made-up drive.
