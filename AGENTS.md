# Satellite Station

## Where to work

- `src/` contains the TypeScript tracking engine, orbit calculations, Hamlib integration, and mobile gateway. Use Node.js 22 or newer.
- `desktop/` contains the shared Flutter UI. Android starts at `desktop/lib/mobile.dart`. Check both desktop and phone layouts when changing shared screens.
- Edit source files and rebuild generated output. Use `profiles/station-example.json` for shareable examples.
- Read `AGENTS.local.md` if present for machine-specific details before working with station hardware or build VMs.

## Verify changes

- For engine changes, run `npm test` from the repo root. For Flutter changes, run the relevant `flutter test` checks from `desktop/`.
- Use Demo replay or simulated Hamlib endpoints for routine testing. Report which checks ran against simulated endpoints and which used physical hardware.
- For display and settings changes, check the normal workflow, including the transition from a completed live pass to the current-position preview where relevant. Restart the app to verify settings that should persist.

## Work safely with the station

- Start hardware troubleshooting with read-only checks. Verify which `rigctld` or `rotctld` backend answers before treating a connection as a hardware pass. Use Hamlib Dummy for simulation.
- Keep receive-only tests free of PTT commands. Verify split by reading back both frequencies and the selected transmit VFO.
- Respect measured rotator travel and cable-wrap limits. Treat a cable reference as stale after relocation or an unexplained position change.
- Stage updates while a live pass is active. Restart after LOS or at the operator’s request.

## Profiles and releases

- Verify satellite frequencies against the operator’s documentation or AMSAT. Keep receive-only presets free of uplink frequencies.
- Keep live station profiles, pairing codes, and signing keys out of Git.
- From `desktop/`, build Pixel APKs with `flutter build apk --release --target-platform android-arm64 -t lib/mobile.dart`. For an in-place update, keep the application ID and signing certificate and increase the version code. Verify the finished APK before handing it over.
