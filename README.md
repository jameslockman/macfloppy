# MacFloppy

A Swift macOS app, command-line utility, and **read-only FSKit filesystem extension**
for classic Macintosh HFS floppy disks. This is a user-space filesystem, not a
kernel USB driver. The app and CLI run on macOS 15.4 or later and build as
Universal 2 binaries (Apple Silicon and Intel).

## What works, and what does not

| Capability | Current implementation |
| --- | --- |
| Inspect raw or Disk Copy 4.2 classic-HFS images | Content-based format detection, volume information, catalog hierarchy, Mac Roman names and allocation geometry |
| Read files | Data and resource forks, including file/catalog extents overflow |
| Export to macOS | New folder with native resource forks, 32-byte FinderInfo and creation/modification dates |
| Write an HFS image | Replace an existing data or resource fork with **exactly the same byte length**, saving a new image in the original format; allocation, other forks and Finder metadata are preserved; tagged Disk Copy images are read-only |
| Capture a physical floppy | Read-only CLI capture of an unmounted, external, removable USB whole disk of exactly 1,474,560 bytes |
| Write a physical floppy | Explicit whole-image restore command, mandatory original backup and read-back verification; **experimental, not hardware-tested** |
| Finder mounting | App has Mount read-only / Show mounted disk / Eject controls using the bundled FSKit extension; isolated command-flow tests pass, but **a real OS mount remains unverified** |
| Create/delete/rename/resize files, format disks, writable Finder mounts | Not implemented; no success-shaped placeholders |

**Ordinary USB floppy drives cannot read or write Mac 400K/800K GCR disks.**
They typically support 1.44 MB MFM disks. A readable USB sector interface is a
hardware prerequisite; FSKit cannot recover GCR sectors that a drive cannot expose.
FAT12 PC floppies normally mount using macOS's existing filesystem support.

The app and CLI accept **raw, unpartitioned classic HFS** images (signature `BD`
at byte 1024) and **uncompressed Disk Copy 4.2/DC42** images, including `.image`
files. Detection uses file contents, not filename extensions. DC42 adds an
84-byte header, so a 1.44 MB floppy image in that format is **1,474,644 bytes**,
not the raw 1,474,560 bytes. DC42 header lengths, disk encoding, and data/tag
checksums are validated before HFS parsing; unused bytes after the header's
Pascal name need not be zero. DC42 encodings for 400K, 800K, 720K and 1.44 MB
sector images are recognized, although their contents must still be classic HFS.
Opening an existing 400K/800K image does not make GCR physical disks readable
using an ordinary USB drive.

HFS+, HFS+ wrappers, MFS, compressed archives, UDIF/DMG, DART and other containers,
and partition maps remain unsupported. Decompress archives or convert other
containers to raw sectors/DC42 first; renaming a file is not a conversion.
Maximum raw image size is 32 MiB.
The uncommon case of an extents-overflow B-tree requiring its own overflow
extents is explicitly rejected rather than returning partial files.
Catalog names currently use Mac Roman; other historical script encodings are
not supported. HFS timestamps are interpreted as seconds since 1904, treated
as UTC; a disk's original historical local timezone cannot be inferred.

## Build and run

Requires Xcode with the macOS 15.4+ FSKit SDK and Swift 6. No third-party packages.

```sh
swift test --build-system native
bash scripts/build-app.sh
open .build/release/MacFloppy.app
.build/release/MacFloppy.app/Contents/MacOS/macfloppy --help
```

The script builds both architectures, queries SwiftPM's output paths rather
than assuming a build layout, combines slices with `lipo`, bundles the CLI and
filesystem extension, and verifies code signatures. This follows the designated
PowerMate project's separate-slice approach without copying credentials or its
upload/notarization workflow. The native SwiftPM backend is explicitly selected
to avoid packaging stale outputs when the default backend changes.

Default signing in the existing build script is **ad hoc**, suitable for local
app/image workflows only. macOS rejects the ad-hoc extension's restricted FSKit
entitlement even if its extension toggle is enabled and `codesign --verify`
passes. The observed AMFI error was "The file is adhoc signed but contains
restricted entitlements"; the subsequent ExtensionKit error 2 was a launch
failure, not evidence that the toggle was disabled.
Build with a chosen local identity only when ready:

```sh
SIGN_IDENTITY='your signing identity' bash scripts/build-app.sh
```

If your signing setup requires an extension provisioning profile, pass its path
as `FSKIT_PROFILE`. Do not put certificates, secrets or profiles in the repository.
The script does **not** install, register, enable, notarize, upload or change
system security settings. See [FSKit setup and API notes](docs/FSKit.md) for the
extension's actual bundle keys, entitlement requirements and manual mounting.
The filesystem extension declares `com.apple.security.app-sandbox` and
`com.apple.developer.fskit.fsmodule`; whether a chosen signing/provisioning setup
is authorized to run it must still be established on the test Mac.

### Local signing configuration (partial integration)

`scripts/sign-app.py` supports the PowerMate JSON keys `developer_id_cert` and
`team_id`, plus `fskit_profile` for **this extension's** provisioning profile.
Apple ID and app-specific-password fields are ignored; it does not notarize or
upload. Use `secrets.json.example` as the schema for a gitignored local
`signing-details.json`, or reference an existing JSON without copying it:

```sh
FSKIT_PROFILE=/absolute/path/to/MacFloppyFS.provisionprofile \
  python3 scripts/sign-app.py --config /absolute/path/to/existing/secrets.json --check
```

`--check` does not build or sign. It checks the local code-signing identity,
profile expiration, macOS platform, team, explicit extension application ID,
FSKit authorization and included certificate. JSON-relative profile paths are
relative to that JSON; `FSKIT_PROFILE` paths are relative to the current directory.
`SIGN_IDENTITY` and `SIGN_TEAM_ID` also override JSON values. With no `--config`,
the helper uses `SIGNING_CONFIG`, then a local `signing-details.json` or
`secrets.json`, or requires the environment inputs.

The helper also implements nested developer signing and post-signature checks,
but **it is not connected to `build-app.sh`**: runtime permission denied that
build-script edit. The existing build command does not consume this JSON and
still defaults to ad-hoc signing. Synthetic helper tests pass; real developer
signing, provisioning and extension launch remain unverified. A PowerMate
profile is not a substitute for a profile explicitly authorizing
`com.jameslockman.MacFloppy.filesystem` with the FSKit entitlement.
Signing uses Apple's secure timestamp service; it is not a notarization upload.

The app opens images read-only, lists catalog IDs, exports entire volumes and
saves same-length fork replacements to new image files. It never writes devices.
The table is a catalog listing, not a Finder-like writable file manager.

## Mounting an image in Finder

After building the app and enabling its **Classic HFS (read-only)** File System
Extension in System Settings (see [FSKit setup](docs/FSKit.md)), open a clean
1.44 MB raw or Disk Copy 4.2 HFS image and click **Mount read-only**.
The app opens the resulting mounted volume in Finder; **Show mounted disk**
reopens it. This is a real FSKit mount, not an exported folder presented as a disk.
It requires macOS to authorize the extension and the mount operation; there is
no automatic administrator escalation or security-setting change.

The mount flow:

1. Saves validated raw sectors to a private, per-mount temporary copy. DC42
   headers/tags remain untouched in the original; tags are not file xattrs and
   are not part of the virtual block view.
2. Uses `hdiutil attach -readonly -nomount -noautofsck` with the raw-image class,
   then `mount -F -t macfloppy -o rdonly,nodev,nosuid,noexec`. The virtual device
   is taken from the attachment's property list, never a guessed disk number.
3. Checks that the resulting filesystem is `macfloppy`, is read-only, and belongs
   to that exact virtual device. Before reporting success, reads back every
   file's data fork, every nonempty resource fork, and FinderInfo, comparing them
   with the image. Missing all-zero FinderInfo is accepted as macOS's equivalent
   empty representation; nonzero metadata is never silently ignored.

FSKit maps classic resource forks to **`com.apple.ResourceFork`** and the complete
32-byte Finder record to **`com.apple.FinderInfo`**. Only those meaningful classic
HFS attributes are exposed; arbitrary modern xattrs and writable named-fork
editing are not implemented. Finder copies to a destination that supports these
attributes can preserve them, but the mounted disk itself is always read-only.
The app's separate same-length fork-replacement feature is not a Finder editor.

Click **Eject** before quitting or opening another image. Eject verifies that the
virtual disk still belongs to the private snapshot, detaches without force,
checks that it is gone, then removes only the owned snapshot and empty mount
directories. If Finder already ejected the volume, Eject just cleans up the
private snapshot after verifying it is no longer attached. Busy-volume failures
retain the snapshot and show the error; they never fall back to forced ejection
or recursive deletion. Mount failures attempt the same ownership-checked cleanup.
If cleanup cannot be verified, the error shows the retained workspace path;
do not remove a snapshot while it is attached.

Ordinary Quit is blocked during an operation or while an image is tracked as
mounted. Force-quitting/crashing can leave a virtual disk and temporary copy
behind; eject that disk normally before removing its specific temporary copy.
There is no background cleanup daemon. This flow refuses dirty images and
non-1.44 MB sizes rather than repairing or mounting them unsafely; export remains
available for recovery and other supported image sizes.

**Validation limit:** the OS image-attachment operation was denied by the
execution environment even after scoped approval. The mount/eject controller
and data/fork/metadata read-back checks have isolated tests, but no real image
was attached or mounted for this implementation. A registered FSKit module is
not proof that activation, Finder display, or resource-fork integration works.

## Image workflows

```sh
swift run --build-system native macfloppy inspect /path/to/floppy.img
swift run --build-system native macfloppy inspect "/path/to/Fonts.image"
swift run --build-system native macfloppy list /path/to/floppy.img
swift run --build-system native macfloppy extract /path/to/floppy.img /path/to/NEW-folder
swift run --build-system native macfloppy fork /path/to/floppy.img 16 resource /path/to/NEW-resource
swift run --build-system native macfloppy replace-fork /path/to/floppy.img 16 data /path/to/replacement /path/to/NEW-modified.img
```

`list` emits one JSON record per catalog entry, with ID, parent ID, name, kind
and both fork lengths. Use its IDs, not guessed paths, for fork operations.
`inspect` also identifies the image format. A Disk Copy 4.2 image can be opened,
listed and exported without manually removing its header.
Output files/folders must not exist; the utility refuses overwrites. Export is
staged in a sibling temporary directory and moved into place only after all
forks and metadata have been copied. It fails explicitly on metadata errors or
name collisions. Classic `/` in a filename becomes POSIX `:`; `.` and `..`
become `_.` and `_..` to avoid path traversal.

Writes are intentionally constrained: cleanly-unmounted, unlocked images only;
the replacement must have the same logical size. Before modifying a copy,
the writer checks all allocated extents for overlap, verifies the volume bitmap
and free-block count, and verifies the resulting image by reading the fork back.
It updates the file/volume modification time and volume write count.
For untagged DC42 input, the new image retains the original 84-byte header with
an updated data checksum. DC42 images with sector tags can be read/exported, but
edits are refused rather than silently discarding tags or leaving stale sector
metadata. The app disables its replacement buttons for such images.
This is **not** a general-purpose HFS allocator or filesystem repair tool.
Dirty media may be read for recovery but cannot be modified.

## Physical media: identify first, never guess a device

No hardware test or physical write has been performed by this implementation.
Make an image first and work on that image. Use disposable media for later
restore testing. Check the disk identity immediately before every operation:

```sh
diskutil list external physical
diskutil info /dev/diskN
diskutil unmountDisk /dev/diskN
```

Replace `/dev/diskN` with the **verified floppy drive's whole-disk path**.
The CLI refuses internal devices, non-USB devices, non-removable media, other
capacities, partitions, raw aliases and symlinks. It also refuses mounted
partitions. A locked/unreadable device is an explicit error.

Read-only capture (device access may require administrator privileges):

```sh
sudo .build/release/MacFloppy.app/Contents/MacOS/macfloppy capture \
  --device /dev/diskN --output /absolute/path/to/NEW-floppy.img
```

Capture does not require HFS, so an unreadable filesystem can still be backed up
as raw sectors. Short reads or I/O errors fail rather than padding missing data.
Inspect captured images as your normal user; files made with `sudo` are root-owned.

**The following command erases the entire verified floppy.** Do not run it on
valuable media or without a device-specific decision. Both source image and
backup paths must be on a separate, reliable filesystem, not the target disk:

```sh
sudo .build/release/MacFloppy.app/Contents/MacOS/macfloppy restore /absolute/path/to/modified.img \
  --device /dev/diskN --confirm-erase /dev/diskN --backup /absolute/path/to/NEW-original-backup.img
```

Restore accepts only an exact 1.44 MB **raw** clean classic-HFS image, not a DC42
file. Container decoding for app/CLI reads does not relax physical-write guards.
It opens the device
with an exclusive advisory lock, saves and flushes a non-overwriting backup,
rechecks public device identity and original bytes, then writes, flushes and
compares every byte. It does not automatically unmount, escalate privileges,
format, retry or silently roll back. The lock is advisory, **not a guarantee
against another privileged process or physical media removal**. Do not mount,
swap or unplug the disk during the operation. Failure after writing begins can
leave a partially written disk; the error identifies the original backup.
Read-back verification does not guarantee archival durability of aging media.

## Validation and next hardware milestone

The focused XCTest suite generates its own synthetic 1.44 MB HFS fixture:
multiple leaf nodes, nested folders, fragmented data fork with overflow extents,
a resource fork, Mac Roman names and Finder type/creator metadata.
It covers malformed geometry/trees, unsafe-write refusal, byte-level write
scope, native fork/metadata export, non-overwrite/symlink guards and CLI
inspection/extraction/replacement.
DC42 regression cases cover the 84-byte-header loading failure, header/checksum
validation, tagged-image reads and write refusal, container-preserving edits,
CLI export, and rejection of DC42 input by physical restore before device access.
Mount-controller tests use injected command responses, not real devices:
read-only arguments, raw snapshot creation from DC42, rollback, malformed
attachment output, device-identity changes, busy ejects and Finder-side ejects.
The mounted-content verifier is separately tested against native exported forks,
including rejection of missing resource forks and nonzero Finder metadata.
FSKit callback signatures and both architecture builds are verified, but FSKit
callbacks, system activation and mounted-volume behavior do not yet have runtime
test coverage.

Before considering Finder mounting or physical writes supported in production,
enable/sign the extension using the documented developer setup, test a disposable
USB 1.44 MB HFS disk, compare image/fork hashes before and after reads, and test
resource forks and Finder metadata through the mounted volume. New-file
allocation and writable FSKit operations are separate future work.

## Integrating this isolated checkout

All source files live in this worktree's feature branch, not in the user's primary
checkout. After reviewing and committing changes here, integrate that branch into
the primary checkout with a normal Git merge, or continue building directly here.
No push or pull request is part of this setup.
