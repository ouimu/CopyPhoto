# CopyPhoto

CopyPhoto is a native macOS app for copying or safely moving original photos and videos from Apple Photos or a connected iPhone/iPad into a folder you choose.

The app is built around one rule: source media is never deleted until the destination copy has been written, verified, and recorded. Copy mode keeps every source item. Move mode exports first, verifies the published destination, then requests source deletion only for successfully verified items.

## Features

- Copy or Move media from the macOS System Photos Library.
- Copy or Move media from a connected iPhone or iPad through ImageCaptureCore.
- Supports iCloud-backed Photos resources through PhotoKit resource export.
- Choose all accessible media, filter by date/type, or pick individual items.
- Skip or safely replace existing destination files.
- Analyze filename collisions before changing files.
- Resolve name-only collisions with Copy + Rename or Move + Rename.
- Pause, resume, and cancel at safe transfer boundaries.
- Shows progress, current item, latest verified output, and final counts.
- Shows a Failed report tab with file name, size, date, and reason when copy failures occur.
- Maintains a journal so Move operations can distinguish copied-but-not-deleted states from fully completed moves.

## Safety Model

CopyPhoto stages each output in the destination folder, validates the staged file, publishes it to the final path, then reopens and verifies the published destination before reporting success.

Move mode follows this sequence:

1. Export or download the source item.
2. Verify staged bytes when source metadata is available.
3. Publish the destination file.
4. Verify the published file exists and matches the expected byte count and SHA-256.
5. Record the verified destination in the transfer journal.
6. Request source deletion only after verification succeeds.

Skipped, failed, cancelled, or unverified items are retained at the source.

## Requirements

- macOS 14 or later.
- Xcode 26 or a compatible Swift toolchain for local development.
- Photos Library access for Photos/iCloud Photos transfers.
- USB device access, an unlocked device, and a trusted Mac for iPhone/iPad transfers.

Public distribution still requires Developer ID signing, notarization, stapling, and clean-Mac Gatekeeper validation. The included local artifacts are development builds unless signed and notarized by the product owner.

## Download

Download the latest development build from GitHub:

- [Download CopyPhoto.zip](https://github.com/ouimu/CopyPhoto/releases/download/v0.1.0-dev/CopyPhoto.zip)
- [Download CopyPhoto.dmg](https://github.com/ouimu/CopyPhoto/releases/download/v0.1.0-dev/CopyPhoto.dmg)
- [SHA-256 checksums](https://github.com/ouimu/CopyPhoto/releases/download/v0.1.0-dev/SHA256SUMS.txt)

The `.zip` contains `CopyPhoto.app` directly. The `.dmg` provides the standard drag-to-Applications installer layout.

These artifacts are development builds unless a release explicitly says it is Developer ID signed and notarized. If macOS Gatekeeper blocks a development build, open it only if you trust the source and understand the unsigned-build warning.

## How To Use

1. Open CopyPhoto.
2. Choose a source:
   - `Photos / iCloud Photos`
   - `Connected iPhone / iPad`
3. Choose an operation:
   - `Copy` keeps the source.
   - `Move` deletes the source only after verified export.
4. Choose how existing destination filenames are handled:
   - `Skip and keep source`
   - `Replace safely`
5. Choose a destination folder.
6. Choose the transfer scope:
   - all accessible media,
   - date/type filters,
   - or individual items.
7. Press `Start`.
8. Review the confirmation dialog.
9. Watch progress and inspect the final copied, moved, skipped, replaced, and failed counts.

If failures occur, open the `Failed` tab to inspect the failed file report. The report includes the file name, available source size, available source date, and failure reason.

## Collision Workflow

The `Collisions` tab appears when scanned source filenames already exist in the destination.

Use it to:

1. Analyze all existing-name collisions.
2. Compare source and destination content using file size and SHA-256 where available.
3. Select name-only collisions.
4. Resolve them with Copy + Rename or Move + Rename.

Rename strategies include sequence, timestamp, and source-ID based names. Existing destination files are not modified during collision analysis.

## Build And Test

Run the test suite:

```sh
swift test
```

Build the app bundle:

```sh
scripts/build_app.sh
```

Create development distribution artifacts:

```sh
scripts/create_dmg.sh
```

Generated artifacts are written under `dist/`.

## Project Structure

- `Sources/CopyPhotoApp`: SwiftUI/AppKit application shell and app state.
- `Sources/CopyPhotoCore`: transfer engine, journal, collision naming, and selection logic.
- `Sources/CopyPhotoPlatform`: PhotoKit and ImageCaptureCore platform adapters.
- `Tests`: unit and integration-style regression tests.
- `docs`: requirements, architecture notes, install notes, and test plan.
- `scripts`: app build and DMG creation scripts.

## Current Status

CopyPhoto has automated coverage for the transfer engine, journal behavior, collision naming, selection filtering, connected-device coordinator behavior, catalog readiness, and deletion safety logic.

Remaining release work includes physical Photos/iCloud/iPhone/iPad validation, Developer ID signing, notarization, stapling, and a clean second-Mac install test.

## Privacy

CopyPhoto operates locally on your Mac. It uses Apple Photos and ImageCaptureCore APIs to read selected source media and writes only to the destination folder you choose. The app does not include web upload or telemetry behavior.
