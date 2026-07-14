# Architecture and verified platform constraints

## Components

- SwiftUI/AppKit shell with `NSOpenPanel` and a persisted security-scoped bookmark.
- `PhotoLibrarySource`: Photos authorization, `PHAsset`/`PHAssetResource`, then `PHAssetResourceManager.writeData`; network access enabled for iCloud-backed resources.
- `PhotoLibrarySource` uses a canonical global `PHAsset` image/video fetch for completeness and deduplicates by `localIdentifier`; album/folder traversal is optional provenance only. `PHCollectionList` represents nested collection folders and `PHCollection.fetchCollections(in:)` enumerates their child collections.
- `ConnectedDeviceSource`: `ICDeviceBrowser`, `ICCameraDevice.mediaFiles`, and `requestDownloadFile` after contents authorization/session/cataloguing. Apple documents `mediaFiles` as all image/movie/audio files without regard to storage-folder structure, while `contents` preserves that hierarchy; physical tests must compare both before claiming device completeness.
- Shared transfer planner/engine, deterministic naming, staging/finalization, cancellation, progress, and structured result log. The engine validates nonempty regular staging output and any authoritative byte-count/SHA-256 metadata supplied by the source before publish. SHA-256 is streamed rather than loading large video resources into memory. A separate source deletion capability runs only after the engine returns a verified published result.
- Collision analysis is read-only and feeds a dedicated UI model. A destination-aware rename planner previews names, while finalization must revalidate and atomically reserve/claim the final path to handle another process creating the previewed name. Resolved paths are journaled; Move deletion is gated on verification of those exact paths, not merely on the planned filenames.

## Constraints confirmed from Apple documentation

- iCloud Photos is not modeled as a separate public web source here. PhotoKit reflects assets across the signed-in System Photos Library and can download underlying resources when network access is allowed.
- One Photos asset can have multiple underlying resources; export semantics must be a product decision.
- Connected Apple devices may require unlock and trust. ImageCaptureCore exposes restricted and iCloud-Photos state. Cloud-only originals optimized off the device may not be available by cable, so this requires a real-device spike.
- Sandboxed USB access on macOS 14+ needs `com.apple.security.device.usb`; Photos needs its entitlement and `NSPhotoLibraryUsageDescription`; destination persistence uses app-scoped security-scoped bookmarks.
- PhotoKit deletes assets through `PHAssetChangeRequest.deleteAssets` inside `PHPhotoLibrary.performChanges`; this is a library change and requires read-write access.
- With iCloud Photos, deleting from the System Photos Library also deletes from iCloud and synchronized devices; UI must warn explicitly and the app must never empty Recently Deleted.
- ImageCaptureCore provides `requestDeleteFiles(_:deleteFailed:completion:)` and per-item results. A locked device prevents deletion, and device capability must be checked before offering Move.
- ImageCaptureCore exposes catalog file size for a camera file; CopyPhoto carries that value into staging verification. PhotoKit does not provide an equivalent public authoritative digest in the current adapter, so PhotoKit output still needs fixture/real-lab verification evidence and must not be described as source-hash verified.
- `PHFetchOptions.includeHiddenAssets` defaults false, so “All accessible” must set it explicitly; source-type and burst options must also be explicit. PhotoKit still defines the authorized result boundary, and source types can restrict mutation (Apple explicitly documents iTunes-synced assets as non-deletable).
- ImageCaptureCore can expose related sidecars/paired RAW through `ICCameraFile` relationships and can request ancillary downloads with the sidecar option. The current adapter sets that option false and models one resource per item; companion completeness is therefore not yet implemented or release-verified.
- Cancellation is checked after platform writers return, during streamed hashing, immediately before publish, and again before any source-deletion request. A late PhotoKit/ImageCaptureCore callback after Cancel is cleaned from staging and is never promoted to the destination.
- Journal recovery classifies a version 2 `finalized` entry as eligible for exact-output verification before an explicit first deletion request. `deleteRequested` and `deleteFailed` are never blind-retry states; the source must be reconciled first because the prior request may have completed fully or partially.
- Journal format version 2 is an envelope with deterministic operation keys, exact per-resource planned/final paths, verified byte counts/SHA-256/outcomes, and per-deletion-target outcomes. Legacy bare-array journals remain readable but cannot authorize deletion without reconciliation; unknown future versions fail closed.
- Recovery of a version 2 `finalized` entry requires re-verifying every exact final path as a regular file with the journaled byte count and SHA-256 before the first deletion can be considered. Missing, changed, incomplete or legacy outputs retain the source.
- ImageCaptureCore deletion reports remain per item. Confirmed deletions are never retried; failed and unreported items remain reconciliation-required. The state machine intentionally has no direct `deleteFailed → deleteRequested` transition.
- Current operation keys are deterministic for source identifier, standardized destination path and mode, and prevent duplicate in-flight work. A future job-level identity and append-only deletion-attempt history are still required for a complete relaunch executor.
- The current one-shot engine can still crash after filesystem publish but before its journal receipt is persisted. The output remains safe, but recovery cannot automatically attribute that file; durable predeclared staging/final reservations are a remaining hardening item.

## Primary sources

- https://developer.apple.com/documentation/photokit/fetching-assets
- https://developer.apple.com/documentation/photos/phassetresourcemanager
- https://developer.apple.com/documentation/photos/phassetresourcerequestoptions/isnetworkaccessallowed
- https://developer.apple.com/documentation/imagecapturecore
- https://developer.apple.com/documentation/imagecapturecore/iccameradevice
- https://developer.apple.com/documentation/photos/phassetchangerequest/deleteassets(_:) 
- https://developer.apple.com/documentation/imagecapturecore/iccameradevice/requestdeletefiles(_:deletefailed:completion:)
- https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox
- https://developer.apple.com/documentation/photos/phasset/fetchassets(with:)
- https://developer.apple.com/documentation/photos/phfetchoptions/includehiddenassets
- https://developer.apple.com/documentation/photos/phfetchoptions/includeassetsourcetypes
- https://developer.apple.com/documentation/photos/phcollectionlist
- https://developer.apple.com/documentation/photos/phcollection/fetchcollections(in:options:)
- https://developer.apple.com/documentation/imagecapturecore/iccameradevice/mediafiles
- https://developer.apple.com/documentation/imagecapturecore/iccamerafolder/contents
- https://developer.apple.com/documentation/imagecapturecore/iccamerafile/sidecarfiles
- https://developer.apple.com/documentation/imagecapturecore/icdownloadoption/sidecarfiles
- https://support.apple.com/guide/image-capture/welcome/mac
