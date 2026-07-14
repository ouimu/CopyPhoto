# CopyPhoto requirements (draft — decisions pending)

## Confirmed scope

- Native macOS application with a user-selected operation: **Copy** keeps the source; **Move** deletes the source only after the destination has been exported and verified successfully.
- Sources: the Mac System Photos Library (including iCloud-backed assets exposed by PhotoKit), and a connected iPhone/iPad exposed by ImageCaptureCore.
- Source scan covers every accessible image/video in scope regardless of nested Photos album/folder membership or connected-device DCIM/storage folder depth. Source organization is discovery/provenance metadata; the current flat destination layout does not reproduce album/DCIM folders.
- User-selected destination folder.
- Collision choices: Skip, Replace, or Keep Both by renaming the incoming output.
- Provide an installer artifact for deployment to another supported Mac.

## Distribution deliverables

- Release `.dmg` containing `CopyPhoto.app` and an Applications shortcut, plus a notarized `.zip` fallback for automated/archive distribution.
- Sign with Developer ID Application and notarize/staple both artifacts so Gatekeeper validation succeeds on a clean Mac. Apple credentials and certificates are supplied by the product owner and must never be committed.
- Publish SHA-256 checksums, version/build number, minimum macOS and architecture support, release notes, installation/upgrade/uninstallation guide, and known limitations.
- An unsigned local artifact may be produced for development, but it is not an approved cross-machine release and must be clearly labeled.
- Move is destructive and must show an explicit confirmation summarizing the number of assets to be deleted. Copy is the default for every new job.
- For Photos with iCloud Photos enabled, the confirmation must state that deletion syncs to iCloud and other signed-in devices. The app never empties Recently Deleted.
- Progress, cancellation, per-file errors, and a final copied/skipped/replaced/failed summary.
- No arbitrary maximum-asset cap. The default scope is all accessible photos and videos, with the exact scanned count confirmed before every Copy or Move job.
- Each logical Photos asset is counted and transferred at most once per job, keyed by PhotoKit `localIdentifier`, even when it belongs to multiple albums, smart albums, or nested folders. Album membership may be many-to-many and must not create duplicate outputs or repeated Move deletion requests.
- Photos “All accessible” explicitly requests image/video assets with no fetch limit, all burst members, hidden assets, and the product-approved source types. The scan reports separate counts for returned hidden, user-library, iTunes-synced, and cloud-shared assets; assets PhotoKit withholds because of authorization/authentication are not claimed as scanned. iTunes-synced assets are Copy-only because Apple documents that they cannot be deleted; any other source type without verified deletion support is also Copy-only.
- Connected-device “All accessible” inventories ImageCaptureCore's completed catalog across the device's folder structure and includes only positively classified image/movie files as primary media. Audio, temporary-store items, unrecognized data/non-media, and unknown types are not silently treated as photos; they are excluded with reason/count and retained at source.
- Related device resources (for example XMP sidecars and paired RAW files) must be grouped from ImageCaptureCore relationships/identifiers rather than filename guesswork. Their inclusion and deletion behavior remains disabled until physical-device evidence confirms enumeration, download callback paths, byte verification, and per-item deletion semantics. When enabled, all required companions must verify before Move can delete any member of the logical group.
- A separate manual Scan step is not required for normal use. The All / Date & Type / Choose Items scope control is visible before a catalog exists. Date boundaries and Photos/Videos choices can be configured while unloaded and remain unchanged while Start automatically enumerates the selected source.
- Start performs or reuses exactly one current-source enumeration, applies the preselected scope, then displays an exact confirmation containing accessible catalog count, selected count, relevant exclusion count, operation and destination. Transfer begins only after confirmation; a zero selected count, permission/device error, stale result, or cancelled enumeration never opens a misleading transfer confirmation.
- Choosing **Choose Items** with no current catalog automatically loads it without starting a transfer, then reveals searchable individual checkboxes. Loading, retry and cancel states remain in the same selection area. Existing selected IDs are retained only while the same catalog/source identity remains valid.
- Changing Photos/device source or connected-device selection invalidates the prior catalog, item selections, collision analysis and counts immediately. Late callbacks from the old source are discarded by catalog generation/identity and cannot repopulate the new source. Date/type filter values may remain as user preferences, but explicit item IDs never cross source/catalog identities.
- Enumeration is single-flight: Start, Choose Items and collision analysis must share/reuse or serialize the same current catalog request rather than launch duplicate PhotoKit/ImageCapture sessions. Repeated clicks do not duplicate work, prompts, catalog entries or transfers.
- Connected-device enumeration exposes separate Waiting for Unlock/Trust, Opening Session and Cataloguing phases. No phase waits forever: lack of the required callback/progress triggers a testable watchdog with actionable Retry/Cancel, while cancellation actively tears down any pending access/open/catalog waiter. Valid ready sessions may be reused; closed, stale or wrong-device sessions are recreated without leaking an `alreadyOpen` failure.
- Jobs provide Pause/Resume at the safe boundary between assets and Cancel without deleting any unverified source. Source/device/operation/collision/destination and selection controls remain visible but immutable during enumeration, confirmation, transfer, Pause and cancellation cleanup; they unlock only after the active operation is safely terminal.
- Collision analysis lives only in the Collisions tab, examines all scanned source names that already exist at the destination, supports progress/cancel, and hides Copy/Move+Rename controls until analysis completes successfully.
- The Collisions tab is adaptive. Before results exist, its state content (icon, title such as Analysis Required/Analyzing/No name-only collisions, explanatory text, progress where applicable, and primary/secondary actions) is presented as one horizontally centered, readable group within the available tab area. It must not remain left-anchored at wide widths, duplicate incompatible states, clip at the default window size, or push actions off-screen at compact sizes.
- The four visual states are mutually exclusive: Analysis Required offers Analyze; Analyzing shows progress/current item and Cancel without also showing Analysis Required; completed-empty shows the success explanation and an Analyze Again path; completed-results shows the collision list, selection summary, rename controls, safety message, and resolution action. State transitions preserve focus predictably and never flash stale results/actions.
- During every job show a determinate progress bar with current/total assets, current filename, phase (scan/download/write/verify/delete), and live transferred/skipped/failed counters.
- From Start through confirmation, transfer, Pause, cancellation cleanup, and final completion, keep the active job context visible: source, connected-device display name/identifier when applicable, operation, collision policy, and destination. These controls are read-only for that entire interval; Pause does not unlock them and Cancel unlocks them only after cancellation cleanup finishes.
- A job runs from an immutable snapshot captured at Start. Later device-discovery callbacks or UI model changes must not silently change its source, device, Copy/Move operation, collision policy, destination, or selected item set. If the active device disconnects, retain its snapshotted name in the job context and report the disconnect; do not replace it with another discovered device or show an empty device label.
- Provide a separate **Name Collisions** tab populated by scanned/analyzed items whose destination name exists but whose content differs. The tab must show source, proposed destination, comparison result, and per-item/bulk resolution without modifying either side during analysis.
- A name-only collision can be resolved as Copy + Rename or Move + Rename. Rename strategies include at least an incrementing sequence suffix and a user-entered suffix/prefix. The previewed final name must preserve the file extension, be sanitized as one filename component, and be unique under the destination volume's filename semantics.

## Proposed MVP defaults — not yet approved

- macOS 14+, sandboxed and signed; Thai and English UI.
- Export unmodified original resource sets. A Live Photo can therefore produce a still and motion resource; RAW+JPEG may produce multiple files.
- A duplicate means an existing destination path after deterministic naming. Skip never changes that path. Replace stages in the same directory, validates the staged file, then atomically replaces when supported.
- Flat destination layout; intra-batch filename collisions get a deterministic suffix.
- Copy or Move all accessible photo/video assets; no web upload or telemetry.

## Move safety rules

- The order is always export to staging → validate → publish final destination → delete source. Never delete first.
- A skipped, failed, cancelled, or unverified item is never deleted from its source.
- Skip always retains the source: an existing file with the same name is not proof that its content is identical.
- Deletion is per logical asset, not blindly per exported resource. For example, all required resources of a Live Photo must publish successfully before its Photos asset can be deleted.
- Photos deletion uses a PhotoKit change request and requires read-write Photos authorization. The system may ask the user to confirm the change; a delete request failure is reported as `copiedButNotDeleted`, not as a failed copy.
- Connected-device deletion is attempted only when ImageCaptureCore reports deletion capability and the device is unlocked/authorized. Per-item delete failures remain at the source and are reported as `copiedButNotDeleted`.
- If an asset has already been published but deletion fails or the app stops, retry must be deletion-aware so it does not create a second output silently.
- Until authoritative source reconciliation and explicit user confirmation are implemented, `deleteFailed` has no direct retry transition. Confirmed-deleted device items must never be requested again; failed/unknown items remain copied-but-not-deleted and require review.
- Persist an asset journal (`planned → staged → finalized → deleteRequested → deleted/deleteFailed`) because the destination filesystem and Photos/device cannot form one atomic transaction.
- Move + Rename follows the same transaction: reserve a unique final name → export to staging → validate → publish the renamed final output → verify that exact final path → journal finalization → request source deletion. A rename conflict, publish race, verification failure, cancellation, unmount, or journal failure retains the source.
- Source deletion is scoped to the logical source asset and occurs only after every required resource (for example both parts of a Live Photo) has been published and verified under its resolved renamed paths.

## Rename and collision semantics

- Sequence naming is deterministic within a job and starts with the lowest available positive suffix, for example `IMG_0001 (1).HEIC`, then `(2)`. Existing names, names reserved by concurrent tasks in this job, case-only variants, and Unicode-equivalent variants are considered occupied.
- The app must re-check/reserve the proposed name immediately before publish. It must never overwrite a file created after preview; instead it selects the next available name or reports an actionable conflict according to the selected strategy.
- Filename validity is evaluated for the actual destination volume. Empty names, `.`/`..`, path separators, control characters, and names exceeding the volume limit are rejected or safely normalized before Start, with the final name visible to the user.
- On case-insensitive or normalization-insensitive volumes, names such as `Photo.jpg`, `photo.JPG`, and canonically equivalent Unicode spellings collide. On case-sensitive volumes the app follows the filesystem result while still preventing two outputs in the same job from claiming one final path.
- Keep Both never changes an existing destination file. Copy + Rename never mutates the source. Move + Rename never deletes a skipped, failed, cancelled, or unverified source.

## Decisions required from product owner

1. Duplicate detection: destination path collision (recommended MVP), byte hash, or Photos asset identity?
2. Original resources, current edited version, or both? Include Live Photo pairs, RAW+JPEG, and sidecars?
3. Flat folder, YYYY/MM, album folders, or selectable layout?
4. Copy all items or allow date/album/media/item selection in MVP?
5. Confirm final source-type policy and UI labels for Shared Library/shared albums. Hidden assets are requested where PhotoKit permits, but the app must report only what the authorized API actually returns.
6. USB only for iPhone/iPad, or paired Wi-Fi too?
7. Minimum macOS and distribution: personal unsigned build, notarized direct download, or Mac App Store?
8. Resume after relaunch, and destinations on external/network/cloud volumes? For Move, should the app offer a safe “retry deletion only” action after a copied-but-not-deleted result?
9. Expected maximum library size and performance target?

## Acceptance baseline

Copy mode must never mutate the source. A successful output must be byte-complete; Skip must leave bytes and modification time unchanged; Keep Both must preserve the pre-existing file and publish a verified uniquely renamed output; a failed Replace must retain the previous final file and leave no staging file. Move may delete only the corresponding fully verified asset after explicit confirmation, including when the output was renamed. Permission denial, offline iCloud content, locked/untrusted devices, disconnect, cancellation, read-only/full/unmounted destinations, deletion refusal, publish races, case/Unicode-equivalent names, and name collisions must produce actionable results without crashing.
