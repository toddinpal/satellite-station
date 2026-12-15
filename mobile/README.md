# Satellite Station for Android

Satellite Station on Android offers **Use this device** for portable operation and **Connect to a station** for remote operation.

## Operate from the phone

1. Tap **Use this device**. Open **Station → Station settings → Observer** and enter your location or tap **Use device location**. The phone stores this profile separately from the paired station.
2. Download Keplerian elements while online. The phone calculates passes, pointing angles, distance, and Doppler. Cached orbital elements can be used offline while their epochs are current. The Basic basemap is bundled. **Preview path** shows the pass on the sky plot and world map. **Demo replay** also works offline.
3. Connect an FT-991A to the phone with a USB-C host adapter. In **Station**, match the radio’s **031 CAT RATE**, tap **Connect FT-991A**, and allow USB access. The app uses RTS/CTS on the Enhanced USB CAT port. Select VFO A on the radio. In **Pass**, use **Edit transponder** to review or save modes, frequencies, and the uplink CTCSS tone. The bundled ISS voice preset uses [ARISS’s 67 Hz uplink tone](https://www.ariss.org/contact-the-iss.html).
4. Enable **Receive CAT** and, for a split transponder, **Split CAT**. The phone tunes RX A and TX B, verifies the radio’s actual transmit VFO, and pauses CAT tuning during transmit. **Listen** plays the USB receiver audio. For FM or SSB voice, enable **Phone PTT** before starting **Track live**, then hold **PTT** after AOS and split verification. Release to listen. The app cancels PTT when it loses the audio route, leaves the foreground, or reaches LOS. It sets the FT-991A’s one-minute transmit timer for phone PTT and restores the previous timer and audio routing after release. [Yaesu FT-991A operating manual](https://public2024cf.yaesu.com/downloadFile.cfm?FileCatID=158&FileContentType=application%2Fpdf&FileID=17334&FileName=FT-991A_OM_ENG_EH067M205_2111A-KS-1.pdf)
5. Pair **RC2500-SPP** in Android Bluetooth settings, then choose **Connect RC2500** in Satellite Station. Verify the physical antenna and cables at the untwisted 0° heading before confirming. The phone uses the measured ±180° cable travel with a five-degree margin. After losing the cable reference, reconfirm it at 0° before pointing. **Return Home after LOS** is available in **Station settings → Tracking**.

**Use this device** also works without connected station hardware. It uses the phone's observer profile, saved presets, and orbital cache. The phone retrieves AMSAT reception reports directly and saves the last successful download for offline viewing. After a remote disconnect, **Use this device** switches to this mode.

## Connect to a station

The gateway uses the station computer for orbital calculations, Hamlib, and receive audio capture. The phone communicates over a pinned HTTPS session. The station allows one paired client at a time. Loss of the session stops the phone's pass.

## Use another app or lock the phone

Start **Track live** or tap **Listen** before leaving Satellite Station. The ongoing Station activity notification shows which work is active. Open the notification to return or choose **Stop station** to end tracking and listening. PTT releases when the app loses focus, and transmitting again requires a new press in Satellite Station.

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
