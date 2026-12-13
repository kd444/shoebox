<p align="center"><img src="docs/icon.png" width="128" alt="Shoebox icon"></p>

<h1 align="center">Shoebox</h1>

<p align="center">
A free Mac app that copies <b>only the new</b> photos and videos from your iPhone to any drive or folder,<br>
and shows exactly what's already imported, <b>even after you've moved your imports into your own folders.</b>
</p>

<p align="center"><img src="docs/demo.gif" width="800" alt="Shoebox imports the 20 photos that are new on the iPhone, then sorts the drive into year, month and place folders"></p>
<p align="center"><sub>Import only what's new, then organize by date and place. <a href="docs/demo.mp4">Watch in full quality (MP4)</a>.<br>
The demo uses a made-up iPhone and drive with drawn sample pictures.</sub></p>

---

## Why

Image Capture only checks the folder you're importing into. Once you sort your photos into
folders like `Trips/Goa` or `2026/December`, it can't tell what you already have, so you
either copy thousands of files twice or miss some.

Shoebox checks the **whole destination**. A photo counts as imported if it is anywhere on the drive,
in any folder. It shows you where each one is.

## Features

- **Imported vs. new at a glance:** every photo on your iPhone has a badge. Green ✓ means it's on the drive (in any folder), blue **NEW** means not yet imported.
- **Where each photo is:** the sidebar lists your folders with how many of the phone's photos are in each. The info panel shows every place a photo exists, with **Show in Finder**.
- **Import any way you like:** all new items (⌘I), a selection (⇧⌘I), one month, or drag photos onto a folder. You get progress, speed and time left, a notification, and a Dock badge.
- **Any destination:** external drives, network drives, or any folder on your Mac.
- **Preview:** press Space for Quick Look on photos and videos. Videos play inline. Arrow keys move through the grid. ⌘1 shows the grid, ⌘2 the list.
- **Duplicate cleanup:** finds extra copies *on the destination*, checks them byte-for-byte, and moves the extras to a review folder or the Trash. You can undo it.
- **Organize (⇧⌘O):** sorts photos and videos already on the destination into one layout, `Photos & Videos/2026/2026-05 - Grand Teton NP/Group photos/`. Choose what to organize (the entire drive, or specific folders at any depth, added with Add Folder… or dragged in from Finder, plus loose files at the top) and where the results go: into one folder (any folder on the drive, nested is fine), into year folders at the top of the drive, or inside each chosen folder. The choice is remembered per drive. Protected folders, system folders and folders you exclude are skipped, and inside a target folder only its date folders are re-sorted, so your own folders there stay put. It sorts by the date taken and names folders after places (your home town is left out). Inside each folder, files are split into Photos, Group photos (found by counting faces on your Mac), Videos and Screenshots. You see a preview first, it never overwrites, it never moves movies or documents, and you can undo it. It can also organize new imports automatically. Place names are the only thing that goes online: one rough position per area goes to Apple Maps, and you can turn this off.
- **Light and dark mode**, native SwiftUI. Everything runs on your Mac, with no internet, account, or tracking.

## Quality: your originals, untouched

By default, every file is copied **exactly** as it is on the iPhone: the same bytes, full resolution, and all metadata
(date taken, location, camera, Live Photo pairs, HDR, ProRAW, ProRes). That is the same thing Image Capture does
with *Keep Originals*.

| Setting (⌘,) | What you get |
|---|---|
| **Original** (default) | A bit-for-bit copy. HEIC stays HEIC, MOV stays MOV. Best quality, smallest files. |
| **Convert HEIC to JPEG** | Re-encoded at maximum JPEG quality with full resolution and all metadata kept. Opens everywhere, but files are larger and it isn't a bit-for-bit copy. Videos are never converted. |

The app asks the iPhone for its **originals**. Without that request, iOS hands over JPEG copies of HEIC photos
and H.264 copies of HEVC videos. Version 1.0 didn't make this request, so it could import converted JPEGs. Those older
copies are still recognized as imported (same name, same moment taken), so they aren't copied a second time.

> **Tip:** to be safe, also set the iPhone's **Settings → Apps → Photos → Transfer to Mac or PC** to **Keep Originals**.

## Safety: how it protects your files

- **Read-only on your iPhone.** It never deletes or changes anything on the phone.
- **Never overwrites.** If a file with the same name already exists, the new one gets a new name (`IMG_0001_1.HEIC`).
- **Verified copies.** Each file is first copied to a hidden temp folder. Its size is checked, and only then is it moved into place and recorded. If you stop halfway or unplug the drive, nothing ends up half-written.
- **Checks free space and write access** before an import starts.
- **Duplicate cleanup is careful:**
  - A file only counts as a duplicate when it is on the **destination more than once**. A photo on your iPhone and also on the drive is *imported*, not a duplicate.
  - Before moving anything, the contents are compared **byte-for-byte (SHA-256)**. Files that share a name and size but differ are left alone.
  - **Protected folders:** mark folders like your archive as protected, and nothing in them is ever moved.
  - Extras go to a `Duplicates (Shoebox)` folder (keeping their original paths) or to the Trash. Nothing is deleted permanently.
  - **Undo Last Cleanup** puts everything back. Every move is logged in `.iphone-import/moves.tsv`.
- **Tested:** the file-handling code has an automated test suite (`scripts/test.sh`).
- **Pause, Resume, Stop:** imports and duplicate cleanups can be paused or stopped at any point. Stopping finishes the file in hand and leaves the rest untouched, and everything done so far can still be undone.
- **Keeps the organized copy:** when it picks which duplicate to keep, a copy in a sorted folder (e.g. `Photos/2025/2025-11 - Trip`) wins over one in Downloads, "untitled folder", "New Folder With Items" or a review folder.

## Built to stay light

Big libraries (tens of thousands of files, hundreds of GB) shouldn't slow your Mac down:

- **Constant memory.** Files are checked in 4 MB pieces, each freed right away, so checking 100 GB uses about 10 MB of memory. Organize frees memory after every file.
- **Doesn't crowd out other apps.** Big reads bypass macOS's file cache, so a long cleanup doesn't push your other apps out of memory.
- **Memory guard.** If macOS reports memory is running low, Shoebox empties its caches, and if it's critical, pauses running jobs and tells you. It also pauses itself if it ever uses more than a quarter of your Mac's memory.
- **Gentle on drives.** It reads a few files at a time, not dozens. Spinning external disks get slower with too many parallel reads.
- **Capped caches.** Thumbnails are held in size-limited caches that macOS can reclaim, and previews fetched from the iPhone are capped at 2 GB, oldest removed first.
- **Keeps the Mac awake** during imports and cleanups, so a long job isn't cut short by sleep.

## Install

**Requirements:** a Mac with Apple silicon (M1 or later) running macOS 14 Sonoma or later.

### Option A: download (easiest)

1. Download `Shoebox-x.y.z.zip` from the [Releases](../../releases) page and double-click it to unzip.
2. Drag **Shoebox** into your **Applications** folder.
3. The first time, **right-click the app → Open → Open**. If macOS still blocks it, go to
   **System Settings → Privacy & Security** and click **Open Anyway**.
   *(This happens because the app is free and isn't signed with a paid Apple Developer account. You only need to do it once.)*

### Option B: build it yourself (about 2 minutes)

```bash
xcode-select --install            # one time: Apple's free Command Line Tools
git clone https://github.com/kd444/shoebox.git
cd shoebox
scripts/build-app.sh              # builds build/Shoebox.app
open build                        # drag the app into Applications
```

An app you build yourself doesn't trigger the Gatekeeper warning.

## How to use

1. **Quit Photos and Image Capture** so they don't hold on to the phone.
2. Connect your iPhone with a cable, **unlock it**, and tap **Trust** if asked.
3. Open Shoebox. Under **Import To**, pick a drive or choose **Add Location…** for any folder.
4. The first scan of a big drive takes a few minutes. After that, it takes seconds.
5. Click **Import N New**. Done. Next time, only the new photos are copied.

macOS may ask for permission to access the drive or folder. Click **Allow**.

## How it knows what's imported

A phone item counts as imported if a file with the **same name and size** exists **anywhere** on the destination,
or if it's in the import record `<destination>/.iphone-import/ledger.tsv`. That record lets it remember photos you
later converted, renamed or deleted on purpose, so they aren't copied again.

The folder list is cached in `.iphone-import/index-v2.json`, and later scans only re-read folders that changed.
Developer folders (`node_modules`, `venv`, …), app bundles and hidden files are skipped.

## Command-line version

```bash
build/shoebox-cli status --drive "/Volumes/MyDrive" --show 20   # what's new? (copies nothing)
build/shoebox-cli import --drive "/Volumes/MyDrive"             # import new items
build/shoebox-cli import --drive "/Volumes/MyDrive" --dest "Phone Backups" --limit 500 --dry-run
```

## Limits

- Matching uses file name and size, which is reliable for iPhone originals. Contents are hashed only for duplicate cleanup.
- Photos stored only in iCloud ("Optimize iPhone Storage") aren't on the phone, so no USB tool can copy them.
  Turn on **Download and Keep Originals** first, or use the Photos app.
- The prebuilt download is for Apple silicon Macs. On an Intel Mac, build it yourself.

## Development

```bash
scripts/test.sh          # run the tests
scripts/build-app.sh     # build the app and a release zip into build/
swift tools/make-icon.swift icon.png   # redraw the icon
```

Code layout: `Sources/Shoebox/` holds the app. `Engine.swift` is the file logic: paths, duplicate cleanup, undo and JPEG conversion,
with no UI, so it's fully testable. `Core.swift` handles drive indexing and the iPhone connection (ImageCaptureCore).
`Sources/shoebox-cli/` is the CLI, and `Tests/` holds the test suite.

Ideas borrowed from other tools: date-based subfolders and a "safe while downloading" design from
[Rapid Photo Downloader](https://damonlynch.net/rapid/features.html), an "Unknown Date" folder for undated files from
[phockup](https://github.com/ivandokov/phockup), and staged, verified duplicate handling from [Czkawka](https://github.com/qarmin/czkawka).

### Demo recording

`scripts/demo/record.sh <work folder>` rebuilds the GIF's frames: it draws sample pictures (no real photos),
runs a demo copy of the app (`SHOEBOX_DEMO`, with its own settings) against a made-up iPhone and drive, and lets
it click through import and organize by itself. The app saves pictures of its own window only, so nothing else on
your screen is recorded and no Screen Recording permission is needed. Then make `docs/demo.mp4` and
`docs/demo.gif` from the frames with ffmpeg.

## License

MIT. See [LICENSE](LICENSE).

---

Shoebox is not affiliated with Apple. iPhone is a trademark of Apple Inc., registered in the U.S. and other countries.
