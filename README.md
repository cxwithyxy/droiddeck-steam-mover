# Steam Library Mover for DroidDeck

Move a Steam game from one library to another on Android (DroidDeck), without Steam's own
"move install folder" — which fails on games whose Proton prefix contains a CamelCase
`DriverStore` path (upstream bug: [ValveSoftware/Proton#10270][p10270], fix
[PR#10276][p10276] unmerged).

It moves the three things Steam keys a game on, in this order:

| # | what | from | to |
|---|---|---|---|
| 1 | game files | `steamapps/common/<dir>` | destination `steamapps/common/` |
| 2 | Proton prefix (this is where saves live) | `steamapps/compatdata/<appid>` | destination `steamapps/compatdata/` |
| 3 | manifest, last | `steamapps/appmanifest_<appid>.acf` | destination `steamapps/` |

**The `.acf` file needs no edits** — it contains no absolute paths (`appid`, `Universe`, `name`,
`StateFlags`, `installdir` only). A game belongs to a library because its `.acf` is in that
library's `steamapps/`. Steam corrects `StateFlags` itself when you verify the files.

[p10270]: https://github.com/ValveSoftware/Proton/issues/10270
[p10276]: https://github.com/ValveSoftware/Proton/pull/10276

## Install (DroidDeck)

Two ways, both from **Add app** in the DroidDeck front end:

- **GitHub** — paste the repository (`owner/droiddeck-steam-mover`). DroidDeck takes the newest
  release asset named for `aarch64` and installs it.
- **File** — download the `.AppImage` yourself and pick it.

The app then appears in the Linux desktop's menu and in the front end.

## Use

1. **Quit Steam completely.** The app refuses to run while `steam` is alive, by design — a
   migration needs the library files to be nobody's.
2. Launch **Steam Library Mover** (desktop mode).
3. *Migrate games* → pick the current library → tick games → pick the destination → confirm.
4. In Steam: right-click the game → Properties → Installed Files → **Verify integrity**.
5. Once the game starts fine: *Clean up source copies* to free the space.

The source copy is kept until you clean it up, so there is always a way back.

## Command line

Same binary, `--cli`:

```bash
AppRun --cli libs                     # list libraries with their index
AppRun --cli list                     # list games: appid, name, installdir, library
AppRun --cli move 367520 --to 1 --dry-run
AppRun --cli move 367520 --to 1       # copy files -> move prefix -> move acf
AppRun --cli status                   # migration journal
AppRun --cli cleanup 367520           # delete the source copy
AppRun --cli rollback 367520          # undo a migration
```

Inside a DroidDeck session the script is at
`/opt/appimages/user/<id>/app/usr/share/dd-move/dd-move.sh`; run it directly if you prefer.

`--to` accepts a library index from `libs`, a path, or the label.

## How it stays safe

- **Steam must be quit** — checked before anything is touched (`pgrep -x steam|steamwebhelper|reaper`).
- **Copies are verified** before the source acf moves: file count, symlink count and total bytes
  have to match, or the copy is deleted and nothing else happens.
- **Prefix moves are renames** when both libraries are on the same filesystem (the usual case, both
  live on `/data`), which is atomic and instant — no copy, no FUSE. Across filesystems it copies to
  `.dd-move-tmp-*`, verifies, renames, then removes the source.
- **The acf moves last**, so an interrupted run never leaves Steam thinking a half-moved game is
  installed.
- **A journal per game** in `~/.local/state/dd-move/journals/` records which steps completed;
  `rollback` reverses exactly those.
- **Free space** is checked up front (game + prefix).

## Why not a Decky plugin

Plugins live inside the Steam client, so they exist only while Steam runs — and a migration requires
Steam to be closed. A plugin would have to hand off to a detached process anyway; this is that
process, with a dialog in front of it.

## Why not a `.sh` only

Because the copying takes minutes and people click things. The kdialog front end is ~9 KB of bash and
uses nothing that is not already in the DroidDeck image (`kdialog`, `konsole`, coreutils).

## Build

```bash
./build.sh                    # aarch64
./build.sh --arch x86_64      # runs through FEX on device
PROXY=socks5h://127.0.0.1:1080 ./build.sh   # behind a proxy
```

An AppImage type 2 is a type-2 runtime with a squashfs appended, so no `appimagetool` and no cross
toolchain are needed: `build.sh` assembles the AppDir, runs `mksquashfs`, concatenates the runtime and
checks the ELF header, the `AI\x02` magic and the machine field.

## Test

```bash
bash test/smoke.sh
```

Builds two throwaway libraries under `/tmp` (plus a cross-filesystem one on `/dev/shm`), then checks
listing, dry-run, migration with and without a prefix, save files travelling with the prefix,
refusal of duplicates, journal status, rollback and cleanup. It never touches a real Steam library.

## License

MIT — see [LICENSE](LICENSE). Not affiliated with Valve or DroidDeck.
