# MacFloppy

MacFloppy is a macOS app and command-line utility for working with classic
Macintosh floppy disk images. Browse and edit HFS and MFS images, preserve
classic data and resource forks, and export files to macOS. Changes to an open
image are staged in memory until you save them. Supported tagged Lisa OS 1, 2 and 3
images and Pascal filesystem images can be browsed and exported. Experimental
document copying and deletion are available on some Lisa OS 2 and 3 images.

Watch a video about it on YouTube

[![Introducing MacFloppy](https://img.youtube.com/vi/3kPDBa_9yak/0.jpg)](https://www.youtube.com/watch?v=3kPDBa_9yak)

## Installing MacFloppy

MacFloppy requires macOS 14.0 or later on an Apple Silicon or Intel Mac.
Find the latest release on the [project's Releases page](https://github.com/jameslockman/macfloppy/releases).
To install a signed, notarized release:

1. Download the release ZIP, open it, and drag **MacFloppy.app** into
   **Applications**.
2. Double-click **MacFloppy** in Applications to open it. You can work with
   image files without enabling physical floppy access.
3. To use a physical USB floppy drive in the app, click **Enable USB floppy
   access...** and approve the helper in **System Settings > General > Login
   Items & Extensions** when prompted.
4. For physical floppy access, open **System Settings > Privacy & Security >
   Full Disk Access**, add `/Applications/MacFloppy.app` using **+** or drag
   it into the list, and enable its switch. Quit and reopen MacFloppy.

During our testing, Full Disk Access was needed even after helper approval.
It is a broad privacy permission and can be revoked in the same settings
panel. The separate helper approval is also needed for the app's physical
disk workflow. Neither is needed for ordinary image-file editing, although
macOS may request access to protected files or locations.

The installed app also includes a command-line executable; see
[Command line](#command-line). It does not need Xcode or a Swift toolchain.
Command-line physical disk access is separate from the app's helper and may
require administrator privileges and privacy permission for your terminal.

Choose **Help > MacFloppy Help** in the app for image workflows, USB setup,
physical-writing precautions and troubleshooting.

![MacFloppy's initial window](Images/main-window.png)

## Requirements and hardware

- The packaged app includes a Universal 2 app, CLI, and physical-device helper.
- To build from source: Xcode with a macOS 15.4-or-later SDK and Swift 6.

**A standard USB floppy drive cannot read or write Macintosh 400K/800K GCR
floppies.** It generally supports 1.44 MB MFM disks. MacFloppy's support for
400K and 800K *image files* does not change this hardware limitation. PC FAT12
floppies generally mount using macOS's own support.

## Supported images

| Image | Open and export | Edit and save | Create |
| --- | --- | --- | --- |
| Raw, unpartitioned classic HFS | Yes, up to 32 MiB | Yes, when clean and unlocked | 1.44 MB or 800K |
| Raw 400K or 800K MFS | Yes | Yes, when unlocked | 400K or 800K |
| Uncompressed Disk Copy 4.2 (DC42), containing supported HFS or MFS | Yes | Yes, if no sector tags and the filesystem permits edits | No; new images are raw |
| DC42 with sector tags, containing supported HFS or MFS | Yes | No; tags are preserved by refusing edits | No |
| Tagged 400K DC42 containing Lisa OS 2 or 3 | Browse and export raw file bytes | Experimental document copying and deletion on supported OS 3 layouts | No |
| Tagged Twiggy DC42 containing Lisa OS 1 | Browse and export raw file bytes | No | No |
| Block-ordered raw or DC42 Pascal filesystem, including MacWorks 3.0 Boot | Browse and export raw file bytes | No | No |

Image contents, not extensions, determine the format when opening. A DC42
image has an 84-byte header and may contain sector tags; its lengths and
checksums are validated. HFS+, partitioned images, compressed archives,
UDIF/DMG, DART and other containers are not supported. Decompress or convert
such files to raw sectors or DC42 first; renaming them is not conversion.

Names use Mac Roman. HFS dates are interpreted as seconds since 1904 in UTC;
the original historical local time zone cannot be inferred. Some unusual or
damaged filesystem structures cannot be opened, including an extents-overflow
tree that needs its own overflow extents.

Lisa support is limited to tagged Twiggy OS 1 and 400K microfloppy OS 2/3
images with supported file maps and catalog structures. Lisa OS 1 pipe and
event-channel entries are omitted with a warning; they are not regular files.
When an Office Desktop catalog is available, choose **Desktop** to browse
its named objects and folders, or **Raw files** for the filesystem listing.
Desktop objects with one backing file export under the Desktop name; objects
with multiple backing files export as folders containing the original filenames.
Objects without backing files are marked and cannot be extracted as raw files. Folder
exports skip these objects. The Desktop view displays decoded Lisa tool icons
when a supported `ICON` file is available, and caches those icon files locally
for reuse across images. Applications without a recognized icon use a generic
symbol. Hover over an item for its type. A missing backing file does not by
itself establish that an object is empty. All extracted file contents remain
unconverted.
On supported OS 2 and 3 Desktop images, copy and paste documents or stationery, drag
them between images to copy, or choose **Delete...**. Changes are staged until
Save or Save As. Dragging a supported document to Finder offers a raw file (when
it has one backing file) or a `.macfloppylisa` package preserving its Office
record and backing files. Drop or paste packages into a supported Desktop of the
same OS version to restore them. These experimental operations reject unsupported catalogs,
names and allocation layouts, including OS 2 catalog hash collisions; OS 1 remains
read-only. Copying between OS versions is not supported. Keep original
backups and verify edited images in Lisa OS.
ProFile images are not supported.
MacWorks Plus Boot has data but no supported filesystem has been identified;
MacFloppy displays an explanatory message rather than a file list. An
unrecognized filesystem is not proof that the disk contains no filesystem.
Some Pascal Workshop images use a DC42 geometry that is not supported.
MacFloppy does not create bootable disks or access physical Lisa floppies;
standard USB drives cannot read their GCR format. The filesystem
implementation was informed by the [lisafs reference](https://github.com/eschaton/lisafs).

## Open and create images

- Choose **Open image...**, or open an image from Finder. Each Finder open
  request gets a separate window.
- On the initial empty window, drop one or more files with `.img`, `.image`,
  `.dsk`, `.dc42`, or `.dmg` extensions to open each in a separate window.
  The extension selects this drop action; the image's contents are still
  validated, and unsupported DMG containers report an error.
- Drop other local files or folders onto the initial window to create an image
  containing them. In a mixed drop, recognized image filenames open separately;
  remaining items are offered for the new image.
- Choose **New blank image...** to create an empty, nonbootable raw image.
  Select a destination filename, volume name and format. The default is
  **HFS - 1.44 MB**.

![New image format choices](Images/new-image.png)

New images are written to a new file, never over an existing file. When you drop files onto the window,
the app imports and validates the items before creating the output, then
reads the saved image back. If an import fails, the original dropped files are
unchanged. A read-back failure is reported; inspect any new output before use.

## Browse, edit and export

The list displays folders, names, type and creator codes, IDs, parent IDs, and
data/resource fork sizes. Its name column expands with the window. Image files
may show data-fork thumbnails; other items use classic icons when available.
Previews do not change forks or assign custom Finder icons.

- Use **Add files or folders...**, drag from Finder, or paste Finder files to
  import them. Select a folder as the destination, or clear the selection to
  use the disk root. Drop directly onto a folder row to target that folder.
- Create folders; rename, move, or delete files and folders; and copy and
  paste items within or between image windows. Dragging within an image moves
  items; dragging between images copies them. Selected folders include their
  contents when copied or deleted.
- Double-click the disk name to rename the volume. Double-click an item name,
  or click it and pause without moving the pointer, to edit it in the list.
  Press Return to apply or Escape to cancel. Volume names are limited to 27
  Mac Roman bytes; item name limits depend on the filesystem.
  MFS item renames preserve supported Finder comments and are refused when
  comment IDs are ambiguous or collide.
- Choose **Rebuild Desktop (Experimental)** to create a missing Finder desktop or update
  supported application locations and bundled icons. Subsequent content edits
  synchronize an existing desktop; if synchronization fails, the edit is
  refused without changing the staged image.
  Existing MFS folders, comments, and unrelated resources are retained.
  Ambiguous creators, unsupported bundle formats, locked desktops, and
  insufficient space can prevent a rebuild or edit. Existing associations
  whose source cannot be identified are retained rather than guessed away.
  Compressed Finder bundles cannot currently be rebuilt; adding, removing,
  or changing one is refused when a desktop must be synchronized. Unrelated
  edits can proceed while an unchanged compressed bundle's cached associations
  are preserved. Rebuild such disks in a classic Mac Finder instead.
  Desktop formats are private and vary by Finder version: use **Save As**
  and test important images on your intended classic Mac or emulator.
- Right-click a file to replace its data or resource fork. HFS replacement
  requires the same logical fork length; MFS replacement can resize the fork
  if sufficient space is available.
- **Export files...** exports a volume to a new macOS folder. Drag items to
  Finder to export individual files or folders. Export and import handle data
  forks, resource forks, Finder information and dates where supported.

For Lisa and Pascal images, **Export files...** exports the entire volume into a new
folder. Select files or folders in the list and choose **Export selected...**
to export just those items into a new folder; Command-click selects multiple
items, and selected folders include their contents. Selected items are placed
at the output folder's root. You can also drag files or folders to Finder.
Exports preserve raw file bytes, but do not convert filesystem-specific text files or
preserve Lisa or Pascal metadata. Slashes in names become colons; conflicting
output names cause export to fail without overwriting existing files. Dragging
these items directly into another MacFloppy image is not supported.

Edits remain in memory. **Save** asks for confirmation before replacing the
opened image; **Save As...** creates a new file and preserves the original.
Save verifies the output and refuses to replace an image that changed outside
the app. Closing or quitting with unsaved edits asks for confirmation. Keep
separate backups and test important output with your intended emulator or Mac.

Editing is refused for tagged DC42 images, locked volumes or items, and HFS
volumes not cleanly unmounted. Recovery-mode images are read-only. Depending on
the operation, insufficient space, catalog limitations, unsupported metadata,
or name conflicts may also prevent an edit. Untagged DC42 edits retain the
container and update its data checksum.

MFS is a flat filesystem; Finder folders are represented using metadata in its
`DeskTop` file. MacFloppy presents and edits those folders, but MFS filenames
must remain unique across the entire volume. MFS list IDs are synthetic and
can change after edits; they are not the on-disk file numbers. If a file's
folder metadata is missing, it appears at the disk root.

## Damaged images

MacFloppy first attempts a strict open. When individual damaged entries can be
isolated safely, it can open an HFS or MFS image in **read-only recovery**,
showing warnings for omitted files or regions. You can export or copy accessible
items, but cannot edit or save the recovered image. Other file contents are
not guaranteed intact.

![Damaged-image recovery warning](Images/recovery-warning.png)

Some catalog boundary errors may offer a validated in-memory HFS catalog-offset
repair. If accepted, use **Save As...** to make a separate copy; the repair
does not verify file contents. More extensive structural damage, ambiguous
allocation ownership, or a corrupt container can still prevent opening.
Keep the original image, and use an emulator or another recovery tool to
extract files if MacFloppy cannot safely read them.

## Command line

The installed app contains a compiled CLI. It runs on supported macOS
versions without installing Swift or Xcode; it uses macOS system libraries.
It is not automatically added to your shell's `PATH`. If the app is installed
in Applications, use its full path:

```sh
/Applications/MacFloppy.app/Contents/MacOS/macfloppy --help
```

For example, set a variable in your current terminal session and use it to
inspect, list, export, or replace a fork:

```sh
MACFLOPPY=/Applications/MacFloppy.app/Contents/MacOS/macfloppy
"$MACFLOPPY" inspect /path/to/disk.img
"$MACFLOPPY" list /path/to/disk.img
"$MACFLOPPY" extract /path/to/disk.img /path/to/NEW-folder
"$MACFLOPPY" fork /path/to/disk.img 16 resource /path/to/NEW-fork
"$MACFLOPPY" replace-fork /path/to/disk.img 16 data /path/to/replacement /path/to/NEW-image.img
```

For development from a source checkout, `swift run macfloppy --help` builds
and runs the CLI using the Swift toolchain. A local packaged build instead
places it at `.build/release/MacFloppy.app/Contents/MacOS/macfloppy`.

`list` emits JSON records; use its IDs for fork operations rather than assuming
an ID. Export and replacement outputs must not already exist. CLI HFS fork
replacement requires the original length; MFS can resize. The CLI parses
strictly rather than using the app's recovery dialog. Its `inspect` command
currently describes MFS as read-only, although `replace-fork` supports
eligible MFS images.

For Lisa images, `inspect`, `list`, and `extract` are read-only; `extract`
exports raw Lisa bytes, and fork operations are unavailable. List IDs are
synthetic and are not Lisa filesystem IDs.

### Physical media

USB 1.44 MB CLI capture and restore, and GUI capture, Save, and **Write to
floppy...** have been tested on physical media.

#### Automatic disk windows

1. Follow [Installing MacFloppy](#installing-macfloppy) to install the signed,
   notarized app, enable its helper, and grant Full Disk Access. The helper is
   not registered until you request it; a `swift run` executable is not a
   substitute for the installed app.
2. Insert a 1.44 MB floppy in a USB drive identified as an FDC. Eligible media
   already present when detection starts are also detected. Each insertion opens
   a new window and reads an in-memory snapshot. Nonfloppy USB drives, partitions,
   internal devices, and other capacities are excluded.
   Opening another empty window does not reread or reopen an already-detected
   disk. Removing and reinserting it starts a new snapshot.
3. If macOS offers **Initialize**, **Eject**, or **Ignore**, choose **Ignore**.
   Do not initialize valuable media. The helper refuses mounted disks; it does
   not forcibly unmount them. Unsupported filesystems or read errors are reported.
4. Edit the snapshot using the ordinary file/folder controls.
5. **Save** confirms a whole-floppy overwrite and recommends a new backup file on
   your Mac. The backup is saved and verified before writing unless explicitly
   skipped (see below). The helper compares
   all original bytes against the current floppy, refuses changed or swapped
   media, and verifies the completed write by reading it back.
6. **Save As...** saves the current contents as a new raw image without writing
   the floppy. The window remains attached to its physical snapshot; exporting
   an image does not mark outstanding disk changes as saved to the floppy.
7. **Write to floppy...** writes the current window's clean 1.44 MB HFS
   sectors, including unsaved edits, from a raw or untagged Disk Copy 4.2 image.
   Enable USB access and connect exactly one recognized USB floppy drive to
   start; a disk need not already be inserted. Drive detection currently uses
   USB product names containing `FDC` or `floppy`. If a disk is present, eject and
   remove it when prompted. Insert the destination and choose **Ignore** if
   macOS asks to initialize it.
   The destination must be an unmounted, writable 1.44 MB USB FDC disk. Its
   contents are not automatically opened or read while this workflow is active.
   Confirm the displayed device and choose a backup or explicitly skip it.
   With a backup, MacFloppy reads and verifies the original sectors in a new
   file, then compares them to the destination before writing. Without a backup,
   it does not read or compare the original contents; a disk swap or unexpected
   data may not be detected. Both options verify the completed write by reading
   it back. The source image file and its unsaved state are unchanged.
   MFS, 800K, tagged Disk Copy, and recovered images cannot be written.
   Remove and reinsert the destination after the operation to open it normally.

Both physical **Save** and **Write to floppy...** offer **Skip Backup...**,
followed by a second confirmation. Backup remains the
default. Skipping saves no backup file and risks losing the original contents
if a write fails. Physical **Save** still compares against its existing snapshot;
**Write to floppy...** without backup cannot compare the original contents.
Both verify writes by reading them back. Backup creation/verification errors stop
writing, with no automatic fallback to skipping.

Backups copy the captured sectors byte-for-byte, not just files. A readable
empty formatted HFS disk and a sector-readable unformatted disk can be backed up.
If the destination cannot be read, backup fails before writing; skipping backup
can attempt a write, but cannot repair physical defects and read-back may fail.

Removing the floppy leaves its captured contents available for editing and
image export, but disables disk Save. Reinsertion opens a fresh window; it does
not reconnect an old snapshot. A helper restart or failure may invalidate its
snapshot tokens. After a disk-save failure, keep the backup and recapture before
attempting another write. A timeout means the write outcome is unknown, not that
it is safe to retry.

#### Physical floppy troubleshooting

- **Device is write protected:** remove the floppy and slide its write-protect
  tab to close the small square hole, then reinsert it. Do not cover the
  separate high-density identification hole. MacFloppy refuses to write while
  macOS reports the medium as read-only.
- **Operation not permitted:** check helper approval and Full Disk Access as
  described above. An enabled helper alone does not grant privacy permission.
- **Write to floppy... is disabled:** enable USB floppy access, connect a
  recognized drive, and focus a clean 1.44 MB HFS image without sector tags.
  Exactly one drive is required to begin the workflow.
- **Mounted destination:** eject or unmount it before retrying. MacFloppy does
  not forcibly unmount the device.

The app itself stays unprivileged. App and helper verify each other's developer
signatures; the helper only accepts bounded floppy captures and snapshot-based
saves or explicitly requested no-backup floppy writes, not arbitrary file
writes or shell commands. Use **Disable USB floppy
access...** to unregister the helper, or revoke its approval in System Settings.
Keep the app installed while the helper is registered. Before replacing the app
with a new helper build, click **Disable USB floppy access...**, quit MacFloppy,
replace the app, then reopen it and enable USB access again so ServiceManagement
registers the updated helper. If a helper connection error persists after
updating, the previous helper may still be running; restart the Mac and try
again. A connection error during a write means its outcome may be unknown:
do not retry until you have checked the floppy and preserved any backup.

#### Command-line capture and restore

The CLI also offers read-only `capture` and an explicitly confirmed whole-disk
`restore`.
**Restore erases the entire target** and can leave it partially written if an
error occurs. Use disposable media and first verify the exact device with
`diskutil list external physical` and `diskutil info /dev/diskN`.

The commands accept only an unmounted external removable USB whole disk of
exactly 1,474,560 bytes. Restore requires a clean 1.44 MB raw HFS image, an
exact device-path confirmation, and a new backup on a separate filesystem; it
backs up first and verifies the write by reading it back. They do not
automatically unmount or escalate privileges. Run `"$MACFLOPPY" --help` for the
syntax and exercise device-specific caution; never guess a disk number. Device
access may require administrator privileges; macOS privacy restrictions may
also require Full Disk Access for the terminal app running the command.
Approving the GUI helper does not grant CLI device access.

For example, first set the CLI path in your terminal session:

```sh
MACFLOPPY=/Applications/MacFloppy.app/Contents/MacOS/macfloppy
```

Replace `/dev/diskN` in the following examples with the verified floppy's
whole-disk path. Check it immediately before each operation and unmount it
if necessary:

```sh
diskutil list external physical
diskutil info /dev/diskN
diskutil unmountDisk /dev/diskN
```

Capture a floppy to a new image file (administrator privileges may be needed):

```sh
sudo "$MACFLOPPY" capture --device /dev/diskN \
  --output /absolute/path/to/NEW-floppy.img
```

**The following restore erases the entire verified floppy.** Use disposable
media, and put the source image and new backup on a separate filesystem:

```sh
sudo "$MACFLOPPY" restore /absolute/path/to/modified.img \
  --device /dev/diskN --confirm-erase /dev/diskN \
  --backup /absolute/path/to/NEW-original-backup.img
```

Files created using `sudo`, including captures and backups, are owned by root.

## Build and signing

```sh
swift test
swift build --product MacFloppyApp --arch arm64 --arch x86_64
```

For the packaged, signed app:

```sh
bash scripts/build-app.sh
open .build/release/MacFloppy.app
```

The packaging script reads local `secrets.json` and requires a developer
signing identity and team ID. Use `secrets.json.example` as the schema; keep
credentials out of the repository. `SIGN_IDENTITY` and `SIGN_TEAM_ID` override
the corresponding JSON settings. The script checks signing configuration, builds
both architectures, generates the app icon, assembles the CLI and helper,
and signs the bundle. It does not
notarize or upload. It also copies the signed app to a new
`release/MacFloppy-build.<unique-id>/` folder; this copy is **not notarized**.
Previous exports are retained.

For a signed, notarized release artifact:

1. Configure Developer ID signing as described above.
2. Store notarization authentication in your macOS Keychain. For an Apple ID,
   `notarytool` can prompt securely for the app-specific password:

   ```sh
   xcrun notarytool store-credentials MacFloppyNotary \
     --apple-id 'your Apple ID' --team-id 'YOURTEAMID'
   ```

   You can instead store App Store Connect API-key credentials using
   `notarytool store-credentials --help`. Do not put notarization passwords or
   API private keys in the repository or command history.
3. Run:

   ```sh
   NOTARY_PROFILE=MacFloppyNotary bash scripts/release-app.sh
   ```

   The profile variable is optional when using the default name. The script
   validates Developer ID configuration, runs `build-app.sh` (which builds and
   signs the app, CLI and helper), submits a ZIP containing the
   signed app to Apple, waits for an **Accepted** result, staples and validates
   the ticket on the `.app`, then assesses it with Gatekeeper. The final
   distributable is `.build/release/MacFloppy-<version>.zip`, also copied to
   `release/MacFloppy-<version>.zip`. An existing ZIP in `.build/release/`
   can be replaced; an existing distribution ZIP in `release/` is never
   overwritten. The release workflow
   does not export the intermediate, unnotarized build to `release/`.

This notarizes the complete containing app and its nested signed components
as one app submission. The app-ticket is stapled to the app and included in
the distribution ZIP. The script does not create or notarize a DMG, install
the app, or register/approve the privileged helper. Apple credentials remain
in Keychain; notarization itself still requires a network connection and valid
developer account.

## Acknowledgments

Thanks to 68kMLA user Builder68 for suggesting macOS Sonoma support and
providing compatibility fixes and icon-decoding improvements.

## Project status

MacFloppy has been fully tested, including physical USB floppy capture and
writing through the app and CLI. The Swift test suite uses synthetic images and
has optional tests for local sample images. Some classic Finder metadata and
damaged-media cases remain conservatively unsupported.

## Changes in 1.0.1

- Rename disks by double-clicking their names, and rename files and folders
  directly in the list.
- Added **Rebuild Desktop (Experimental)** to create missing Finder Desktop
  files and rebuild supported application and icon associations.
- Synchronize supported Desktop metadata after content edits, preserving
  existing MFS folders and comments where supported. Unsupported or ambiguous
  cases are refused rather than silently changing the staged image.
- Improved preservation of supported Finder comments when renaming MFS items.
- Browse and extract files from supported tagged Lisa OS 1/2/3 and Pascal images,
  including the MacWorks 3.0 boot disk.
