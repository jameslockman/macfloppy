# Classic HFS FSKit extension

## Implemented scope

`MacFloppyFS` is a real `UnaryFileSystemExtension`, not a mount-helper wrapper.
FSKit supplies an `FSBlockDeviceResource`; the extension reads it through FSKit,
never opens `/dev` and never writes, flushes, formats, or repairs a resource.
Its deliberately narrow block-device geometry is **2,880 logical 512-byte
sectors (1,474,560 bytes)**. Physical sectors must be a power of two, no larger
than 64 KiB, and divide that size. Other floppy sizes and hard disks are refused.
The standalone image reader's broader 32 MiB limit does not broaden this
extension's device access.
The app/CLI can also open Disk Copy 4.2 files directly, but that file-container
support does not change this extension's raw block-resource contract. Do not pass
a DC42 file to the raw-image `hdiutil` command below.

Probe and load read a bounded snapshot in aligned chunks, handle short reads
and revocation, and require complete `HFSCore` validation, including catalog
hierarchy and both forks' extent mappings. HFS+, HFS+ wrappers, MFS, FAT,
partition maps, Disk Copy containers, and corrupt HFS are not accepted as usable.
Probe reports supported media as `usableButLimited` because this is read-only.
A content-derived identifier consistently identifies the container and volume;
classic HFS has no on-disk UUID. Changing an image changes that identifier.

The volume implements activation, mounting, unmounting, deactivation, lookup,
resumable enumeration with cookies/verifiers, data-fork reads (including EOF),
open/close, attributes, and limited extended attributes:

- `com.apple.FinderInfo`: the catalog's complete 32-byte Finder information.
- `com.apple.ResourceFork`: complete resource-fork bytes for files with a
  nonempty resource fork; absent forks and unknown attributes return `ENOATTR`.

Catalog IDs are object IDs, with directory ID 2 as root. Names preserve case and
use classic Mac Roman `RelString` equivalence, rather than modern Unicode case
folding. HFS `/` in a name is exposed as POSIX `:`. Ambiguous names and reserved
`.`/`..` catalog names are refused rather than hidden. Enumeration includes
`.`/`..` only when attributes aren't requested, as specified by FSKit.
An immutable snapshot has verifier 1; out-of-range/stale cookies return FSKit's
documented invalid-directory-cookie error.

Files have mode 0444 and directories 0555, with the extension process's uid/gid.
Attributes include IDs, data size, link count, creation/modification times,
Finder invisibility (`UF_HIDDEN`), and limited-xattr support. Allocation size,
access time, and change time are intentionally not invented when the public
core interface cannot supply them. Kernel-offloaded I/O is disabled: reads must
go through the validated fork reader, not raw device offsets. Statistics report
real allocation geometry and free blocks, but zero *available* blocks/files
because nothing can be allocated.

Every implemented mutation returns POSIX `EROFS`: data writes, attribute/xattr
changes (including deletion), create/link/symlink, rename/remove, volume rename,
preallocation, and resource wipe. Symlink reads return `EINVAL` since classic
HFS catalog entries aren't symlinks. Synchronization is a no-write success for
a live snapshot because there is no dirty state. Removing/changing media after
load is not reflected in the snapshot; resource revocation makes subsequent
content operations fail with `ENXIO`. Unload invalidates outstanding volume
references and refuses to unload an active, nonrevoked resource.

## SDK and bundle requirements

The implementation uses the macOS **15.4** FSKit API. The installed Xcode
macOS **27.2** SDK deprecates `FSVolume.Operations` and related operation
protocols in favor of the 27.0 handler APIs. Keeping the original protocols is
intentional so the binary still targets 15.4, on both arm64 and x86_64.
On 26.4+, `requestedMountOptions = .readOnly` asks FSKit to set `MNT_RDONLY`.
On 15.4–26.3, load **requires** the documented `--rdonly` load option; a
read-write load is refused with `EROFS`.

The executable must be assembled as an **ExtensionKit** `.appex`, not launched
as a CLI, with this layout:

```text
MacFloppy.app/Contents/Extensions/MacFloppyFS.appex/
  Contents/Info.plist
  Contents/MacOS/MacFloppyFS
```

Use `scripts/FSKit-Info.plist`, retaining the executable name and a bundle ID
prefixed by the containing app's ID. **Use `Contents/Extensions`, not the
traditional `Contents/PlugIns` app-extension location.** Apple's sample uses
the “Embed ExtensionKit Extensions” build phase and `EXTENSIONS_FOLDER_PATH`.
The Xcode product type is `com.apple.product-type.extensionkit-extension`;
its package type inherits `XPC!`. Compile extension code with
`APPLICATION_EXTENSION_API_ONLY=YES` (Swift `-application-extension`), minimum
macOS 15.4, and both Universal2 architectures; embed/sign it before the app.

`EXAppExtensionAttributes` contains these Apple keys:

| Key | Value/use |
| --- | --- |
| `EXExtensionPointIdentifier` | `com.apple.fskit.fsmodule` |
| `FSShortName` | `macfloppy`, the `mount -t` type |
| `FSSupportsBlockResources` | `true` |
| `FSSupportsPathURLs`, `FSSupportsGenericURLResources`, `FSSupportsServerURLs` | `false`; paths/URLs aren't alternative resource implementations |
| `FSRequiresSecurityScopedPathURLResources` | `false`; this isn't a path-resource filesystem |
| `FSPersonalities` | Descriptive classic-HFS name and `FSfileObjectsAreCaseSensitive = false` |
| `FSMediaTypes` | Empty: no automatic media matching claim; use an explicit mount |
| `FSActivateOptionSyntax` | `shortOptions = o:`; no custom owner/mode options |

No check/format option syntax is advertised: those operations aren't offered.
Do not substitute the older `NSExtension` dictionary for ExtensionKit's keys.

The extension entitlements are **only**:

```text
com.apple.security.app-sandbox = true
com.apple.developer.fskit.fsmodule = true
```

These capability values are verified against Apple's sample and the installed FSKit target
template. There is no guessed disk-access, DriverKit, system-extension,
application-group, or sandbox-exception entitlement. FSKit mediates block
access. Signing an XML entitlement into an ad-hoc binary does **not** prove the
OS authorizes it or that the extension can be enabled. For an actual deployment,
configure the File System Extension capability and signing in Xcode with your
own team, and ensure the resulting signature/provisioning authorizes
`com.apple.developer.fskit.fsmodule` for the extension's bundle ID. This project
does not obtain provisioning or promise ad-hoc enablement.

### Diagnosed ExtensionKit launch failure

The reported `mount failed (69)` / `com.apple.extensionKit.errorDomain error 2`
was traced to AMFI rejecting the ad-hoc signature with restricted entitlements.
Enabling the extension does not fix that signature. Static `codesign --verify`
alone does not check whether macOS authorizes an FSKit process to launch.

The standalone `scripts/sign-app.py` validates PowerMate-compatible local JSON,
a matching code-signing certificate and a macOS profile explicitly authorizing
this extension and `com.apple.developer.fskit.fsmodule`. It signs with only the
two capability entitlements above plus the profile-approved application and
team identifiers, rather than copying every entitlement from the profile.
It checks nested signatures, team IDs, the actual leaf certificate, signed
extension entitlements and embedded profile bytes. CMS decoding and these static
consistency checks are not proof of macOS launch authorization.

See [local configuration](../README.md#local-signing-configuration-partial-integration)
for the JSON schema and non-signing preflight. **Build-script integration was
denied by runtime permissions and remains incomplete.** No real developer
signature, notarization, upload or new mount test was performed. The helper's
tests use only synthetic configuration and profile data.

## App image-mount controller

The containing app now offers **Mount read-only**, **Show mounted disk**, and
**Eject**. It converts the already-validated image to a private raw snapshot
(including DC42 inputs), attaches it read-only without automatic mounting/repair,
and explicitly selects this module with `mount -F -t macfloppy`. Both device and
filesystem stay read-only; `nodev,nosuid,noexec` are also requested.

Before reporting success it verifies mount type/device/read-only state, then
compares mounted data forks, nonempty `com.apple.ResourceFork` values and all
32-byte FinderInfo records with the source snapshot. Missing all-zero FinderInfo
is treated as an empty record; nonzero metadata or resource-fork failures reject
the mount and initiate ownership-checked cleanup. This is not a fallback to
exporting a directory. Only clean, exactly 1.44 MB HFS images can be mounted.

Eject checks `hdiutil info -plist` for this snapshot's exact path and device,
never guesses a device number, does not force unmounts, and removes only its own
snapshot and empty directories after detachment is verified. Errors retain the
snapshot and identify its path. Ordinary Quit is blocked while mounted or busy;
force-quitting can leave an attachment requiring normal manual ejection.

The command sequence and rollback are tested using injected responses, and the
content verifier is tested with native resource forks/FinderInfo. **Actual
`hdiutil attach` was denied by runtime permissions, even after explicit scoped
approval. No real image mount or FSKit callback integration was verified.**
The module was observed registered; that alone does not establish enablement or
mount authorization. No security setting was changed to work around the denial.

## Manual local setup

Use a macOS 15.4+ test machine, the correctly embedded and authorized signed
containing app, and a known-good **raw 1,474,560-byte** classic HFS image.
Build/run the containing app so macOS can discover its extension. In
**System Settings → General → Login Items & Extensions → File System
Extensions**, enable “Classic HFS (read-only)”. No SIP reduction, kernel
extension approval, root daemon, global helper installation, or manual
`pluginkit` registration is required by this design.

For an image-only manual test, these commands attach without mounting a native
filesystem, and force both the virtual device and filesystem read-only:

```sh
hdiutil attach -readonly -nomount -imagekey diskimage-class=CRawDiskImage ./disk.hfs
mkdir -p ./hfs-mount
# Replace diskN with the exact whole-device identifier returned above.
mount -F -t macfloppy -o rdonly /dev/diskN "$PWD/hfs-mount"
ls -la ./hfs-mount
xattr -l ./hfs-mount/Example
# Read bytes without rendering potentially untrusted disk content.
xattr -px com.apple.FinderInfo ./hfs-mount/Example
xattr -px com.apple.ResourceFork ./hfs-mount/Example
umount "$PWD/hfs-mount"
hdiutil detach /dev/diskN
```

`mount -F` explicitly selects an FSKit module; `rdonly` is essential on older
systems. Resource access/mount privileges are controlled by macOS; a machine
may require administrator authorization. Do not blindly reuse a disk number.
Don't use a writable attachment, native `hfs` mount, or a physical disk as an
initial test. Physical USB floppy use requires a correctly recognized HD
floppy, the same geometry, and no competing native mount; it has **not** been
tested here. Automatic Finder mounting and insertion/ejection behavior are
also unverified, and no automatic media personality is claimed.

## Verification status and sources

Verified locally with the installed Swift 6.4.2 compiler and macOS 27.2 SDK:
`swift build --product MacFloppyFS`; separate `swiftc -swift-version 6
-application-extension -parse-as-library` links against the real `HFSCore`
for `arm64-apple-macosx15.4` and `x86_64-apple-macosx15.4`; and a `lipo` merge.
`vtool -show-build` confirms both slices have minimum macOS 15.4 and SDK 27.2.
Both extension metadata files pass `plutil -lint`. These checks don't launch
the extension or claim that macOS has authorized its signature.

Source compilation is distinct from an authorized runtime mount. No physical
media was accessed, no disk was mounted, no extension was globally registered
or enabled, no security setting was changed, and no real developer identity
was used in this implementation task. Hardware, Finder, resource-fork
integration, extension discovery, and provisioning remain manual deployment
checks, not claimed successes.

API signatures and configuration were checked against:

- Installed `MacOSX27.2.sdk/System/Library/Frameworks/FSKit.framework/Headers/`:
  `FSUnaryFileSystem.h`, `FSResource.h`, `FSVolume.h`, `FSItem.h`,
  `FSFileSystemBase.h`, `FSKitDefines.h`, and `FSKitError.h`.
- Installed Xcode “File System Extension.xctemplate”, including its entitlement
  file and `TemplateInfo.plist`, and XCBuild's ExtensionKit product/package
  specifications.
- [Apple: Building a passthrough file system](https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system)
  and its downloadable sample's plist, entitlements, entry point and embedding
  build phase.
- [Apple: UnaryFileSystemExtension](https://developer.apple.com/documentation/fskit/unaryfilesystemextension).
- [Apple: FSKit entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.fskit.fsmodule).
- [Apple: synchronous block-resource reads](https://developer.apple.com/documentation/fskit/fsblockdeviceresource/read(into:startingat:length:)-4ax6s).
- [Apple: directory enumeration contract](https://developer.apple.com/documentation/fskit/fsvolume/operations/enumeratedirectory(_:startingat:verifier:attributes:packer:replyhandler:)).
- Apple's public HFS `FastRelString` implementation and comparison equivalence
  data in [`UnicodeWrappers.c`](https://github.com/apple-oss-distributions/hfs/blob/main/core/UnicodeWrappers.c)
  and [`UCStringCompareData.h`](https://github.com/apple-oss-distributions/hfs/blob/main/core/UCStringCompareData.h).
- Local `mount(8)` (`-F`) and `hdiutil(1)` (`-readonly`, `-nomount`, raw-image
  class).
