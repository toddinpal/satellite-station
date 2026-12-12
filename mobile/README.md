# Satellite Station for Android

Satellite Station on Android uses the station laptop for local orbit calculations, split Doppler updates, cable-wrap protection, and Digirig capture. The phone sends the same pass controls as the desktop over a pinned HTTPS session. The station allows one paired client at a time. Loss of the session stops the pass.

## Start the station

On Windows, close Satellite Station for the initial installation. Run `mobile\Start-MobileStation.ps1 -InstallAutoStart` in PowerShell 7 to register and start the gateway. It runs in your Windows session at sign-in, so the laptop needs to be awake and signed in. In this mode the gateway hosts one engine for the desktop and phone. To remove the sign-in task, run the same script with `-RemoveAutoStart`. Keep the gateway running to use the desktop in shared mode.

The shared engine uses the loopback Hamlib addresses in **Station settings**. Start `rigctld` with PTT disabled for ordinary Android CAT. Remote voice requires a separate opt-in setup with a dedicated playback endpoint and CAT PTT. See the [user manual](../docs/user-manual.md#hold-to-talk-on-android).

Run `mobile\Start-MobileStation.ps1 -ListAudio` to list the capture endpoints. On the first run, pass the laptop's private Wi-Fi IPv4 address to `-Bind` and the exact Digirig capture name to `-AudioName`. Later runs can reuse that configuration by running the script without arguments. If the Windows firewall needs a rule, scope inbound TCP port 4545 to the laptop's private Wi-Fi network.

In Windows Satellite Station, open **Phone pairing** using the QR icon beside **Station settings**. Scan the QR in the Android app or copy the code and paste it into Android. Android saves a successfully connected station on the phone and offers **Reconnect** the next time. Select **Forget saved station** to remove it, or scan or enter a new code. The script also writes the private code to `.mobile-gateway\pairing.txt`.

Use **Listen** for receive audio. In **Station settings** on Android, after taking control, use **Start rigctld** or **Start rotctld** to start the saved daemon on Windows. Windows provides the same buttons under **Station settings → Hamlib**. **Restart** replaces a verified local daemon with the same launch arguments. If no daemon is running it uses the saved configuration. A restart is available while tracking and homing are idle. The hardware panels show red warnings and Hamlib settings links when a device is unavailable. The frequency cards turn yellow when the radio daemon cannot be reached.

Tap **Take control** on Android to use tracking and hardware controls. If a desktop pass is in progress, choose **Wait until LOS** or **Stop pass and take control**. A handoff waits for the engine to finish the pass and its hardware cleanup. Disconnecting the phone releases control back to the desktop after cleanup. Receive audio can be used while the desktop has control.

Running the gateway manually without the sign-in configuration uses the original standalone mode. In that mode, run `mobile\Start-MobileStation.ps1 -Stop` before reopening the Windows desktop app.

## Build

From the project root, compile the tracking engine with `npm ci` and `npm run build`. Publish the Windows capture helper with `dotnet publish mobile/StationAudio -c Release --no-self-contained -o mobile/audio`. Use Flutter and the Android SDK to build the phone app.

```sh
cd desktop
flutter pub get
flutter build apk --release --target-platform android-arm64 -t lib/mobile.dart
```

The generated Android runner uses the local development signing key. Keep that key to install updates to the same Android application ID. Use a production signing key for distribution.
