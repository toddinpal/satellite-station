# Satellite Station for Android

Satellite Station on Android uses the station laptop for local orbit calculations, split Doppler updates, cable-wrap protection, and Digirig capture. The phone sends the same pass controls as the desktop over a pinned HTTPS session. The station allows one paired client at a time. Loss of the session stops the pass.

## Start the station

Use Hamlib on the laptop at the normal loopback addresses. The gateway uses `rigctld` on port `4532` and `rotctld` on port `4533`. Start `rigctld` with PTT disabled. The gateway verifies this before enabling CAT and accepts no keying commands. Leave the desktop app closed while the mobile gateway is running so each driver has one Satellite Station engine.

Run `mobile\Start-MobileStation.ps1 -ListAudio` to list the capture endpoints. On the first run, pass the laptop's private Wi-Fi IPv4 address to `-Bind` and the exact Digirig capture name to `-AudioName`. Later runs can reuse that configuration by running the script without arguments. If the Windows firewall needs a rule, scope inbound TCP port 4545 to the laptop's private Wi-Fi network.

The script writes a private pairing code to `.mobile-gateway\pairing.txt`. On the Pixel, join the same network, paste the code, and select **Connect**. Use **Listen** to hear the Digirig. Turn on **Receive CAT** and **Rotator** as needed and select **Track live**. Confirm the physically untwisted reference in the phone app before using the rotator. The audio stream uses the selected Windows capture endpoint and mono 24 kHz PCM. The app requests no microphone permission.

Run `mobile\Start-MobileStation.ps1 -Stop` on the laptop before reopening the Windows desktop app. The station configuration and Hamlib daemons are shared.

## Build

From the project root, compile the tracking engine with `npm ci` and `npm run build`. Publish the Windows capture helper with `dotnet publish mobile/StationAudio -c Release --no-self-contained -o mobile/audio`. Use Flutter and the Android SDK to build the phone app.

```sh
cd desktop
flutter pub get
flutter build apk --release --target-platform android-arm64 -t lib/mobile.dart
```

The generated Android runner uses the local development signing key. Keep that key to install updates to the same Android application ID. Use a production signing key for distribution.
