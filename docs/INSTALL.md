# Install CopyPhoto on another Mac

Release artifacts are produced by `scripts/create_dmg.sh` in `dist/`.
The release script builds a Universal 2 executable for Apple Silicon and Intel Macs running macOS 14 or later.

1. Verify the SHA-256 values in `SHA256SUMS.txt`.
2. Open `CopyPhoto.dmg`, then drag CopyPhoto to Applications.
3. Launch CopyPhoto and grant Photos access only when requested. Connected-device use also requires unlocking and trusting the Mac.

For upgrades, quit CopyPhoto and replace the existing application. To uninstall, quit the app and remove it from Applications; application preferences and the transfer journal remain in the user's Library so incomplete Move operations are not forgotten.

Artifacts signed ad hoc (`CODE_SIGN_IDENTITY=-`) are development-only. Public releases must use a Developer ID Application identity, Apple notarization, stapling, and a clean-Mac Gatekeeper test.
