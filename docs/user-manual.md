# Satellite Station User Manual

Track amateur satellites, predict passes, and tune or point a Hamlib-equipped station. The Windows, Linux, and macOS apps run the tracking engine locally. The Android app connects to a Windows station gateway over the local network for tracking control and receive audio.

## Quick start

1. Extract the desktop package to a writable folder and use its **Start Satellite Station** launcher.
2. Open **Station settings → Observer** and enter your Maidenhead grid or coordinates.
3. Try **Demo replay** to practice with a historical ISS pass. Use **Stop pass** to end the replay.
4. Under **Hamlib**, configure and test your radio and rotator if you want hardware control.
5. Select a satellite and operating preset. Enable the hardware controls you intend to use and choose **Track live**.

## Which app should I use?

- **Desktop** is where you set up the station, manage orbital feeds, configure Hamlib, and operate the hardware directly.
- **Android** is a remote client. Pair it with the Windows gateway, tap **Listen** for receive audio, and choose **Take control** when you want to operate the station from your phone.

## In this manual

- [Set up the desktop station](#set-up-the-desktop-station)
- [Find and follow a pass](#find-and-follow-a-pass)
- [Operate the radio](#operate-the-radio)
- [Operate the antenna rotator](#operate-the-antenna-rotator)
- [Use the maps](#use-the-maps)
- [Use Android over Wi-Fi](#use-android-over-wi-fi)
- [Troubleshoot the station](#troubleshoot-the-station)

<!-- page -->

## Set up the desktop station

### Install and start

Keep the app, tracking engine, and supporting files together in the extracted folder. The release launcher creates an example `station.json` on the first run. Keep a backup of `station.json` when updating because it contains your location, satellite presets, and station preferences.

The portable desktop packages include the Node.js runtime. Install Hamlib separately for physical radio or rotator control. A source checkout requires Node.js 22 or later and a compatible Flutter SDK.

### Observer and tracking settings

In **Station settings → Observer**, enter decimal-degree coordinates or a 4-, 6-, or 8-character Maidenhead grid. Locator entry uses the center of the square. Enter height above sea level in meters. Under **Tracking**, set your minimum elevation, Keplerian sources, CAT operating mode, receive VFO, and default plot. Keep the station computer's clock synchronized.

Select **Use device location** to fill latitude and longitude from the current device. The coordinate form shows the six-character Maidenhead grid as you enter coordinates or use the device location. Choose **Apply** to save the coordinates. Station height stays as entered. On Android, take control of the idle shared station and open **Station → Station settings → Observer**. Use the phone’s location when it is at the antenna. Applying updates the station computer’s saved observer location and both apps use it for pass predictions.

The desktop window title shows the installed software version. Open **Station settings → Updates** to see the version and build number, check GitHub for the latest published release, or open its download link. After a successful check, the link opens the matching platform package when available.

At startup, Satellite Station checks GitHub in the background and prompts the first time it sees a newer release. **Download update** opens the published download. **Skip this version** suppresses future prompts for that release on this device. The manual update check remains available in **Updates**.

On Android, tap **Updates** on the pairing screen or in the **Station** tab to see the installed version and check for the latest published APK. Open the downloaded APK to install the update.

### Connect Hamlib

1. Connect each device and note its serial port and baud rate. For Bluetooth serial rotators, use the outgoing port Windows assigns to the controller.
2. In **Station settings → Hamlib**, set the radio and rotator host and port separately. Typical local endpoints are `127.0.0.1:4532` for `rigctld` and `127.0.0.1:4533` for `rotctld`. Match the ports your daemons actually use.
3. For local startup, select the Hamlib model ID, serial device, and baud rate. Type in a selector to narrow the list. An empty executable field uses an available bundled Hamlib installation or searches PATH.
4. Apply the settings. Use **Start**, then **Test rigctld connection** or **Test rotctld connection**. The tests read the hardware. A radio daemon must use Hamlib's VFO mode, `--vfo`.

Enable automatic startup for each local daemon you want the app to start when it opens. **Start** reuses a listener already on the configured port. While idle, **Restart** replaces a verified local daemon with its running arguments. It uses saved settings when it starts a missing daemon.

When connected, select the model link in the **Radio** or **Antenna rotator** panel to open its Hamlib settings. The number is Hamlib's backend ID. For example, a controller that emulates a Yaesu GS-232B reports **GS-232B · Model 603**.

<!-- page -->

## Find and follow a pass

### Choose a satellite and preset

- **Saved** lists the presets in your station profile. **Visible now** lists satellites above your elevation threshold. In that tab, click a marker on the sky plot to select it.
- **Upcoming AOS** lists predicted acquisition times and shows pass duration beside the countdown. Turn on **Show visible satellites** to see active passes above the future passes. Visible rows show a yellow LOS countdown. Click a row to preview that satellite's current position and Doppler estimates.

Use **Satellite modes** below the tabs to narrow all three lists. A satellite appears if its default mode or any saved preset matches a checked mode. Hover over the filter icon in a row, or long-press it on touchscreens, to see which modes matched. The signal icon opens the AMSAT report tooltip. Use **Show all** to clear the filter. The app remembers your choices across restarts.

When you select a satellite whose default preset is outside the filter, the app chooses a matching saved preset. When **APRS** is checked, the ISS row shows which APRS band it will select, its nominal receive frequency, and the band's last-heard time from AMSAT when available. The app uses the band most recently reported heard by AMSAT. If neither band has a recent heard report, the row labels the saved choice as a fallback, favoring UHF when available. Review or change that choice under **Pass controls → Operating preset**.

The app remembers **Show visible satellites** and **Receive CAT** on each device. Receive CAT enables automatic tuning when you start live tracking with an available radio.

Select a satellite and open **Pass announcements** using the bell beside its name. Set **Before AOS** to speak a warning 1–120 minutes ahead, and choose **At AOS** and **At LOS** separately. The app remembers the rule for that satellite on this device. Configured alerts use predicted pass times while the app is running and can announce a pass without starting tracking. When the app tracks that satellite, it uses the live session's AOS and LOS events. Satellites without a saved rule keep the default live AOS and LOS announcements.
- Use **Satellite group** to narrow the list. The heard filter uses **Last heard in the last N hours**. AMSAT reports are community observations. A pass prediction describes visibility, and recent reports help you choose a service to try.
- Hover over a satellite on desktop or press and hold on Android to read its AMSAT comment when available. **Open on AMSAT** opens the linked page.

To import transponder frequencies on desktop or Android, select **Satellites → + → Look up in SatNOGS**. Enter the NORAD catalog ID and choose the voice repeater, linear transponder, beacon, or other service you want. Review both frequencies, their radio modes, and any CTCSS tone before saving. The app uses the center of a catalog frequency range as the starting frequency. Importing for a satellite already in **Saved** adds a selectable **Operating preset** alongside the existing presets. Find catalog IDs and check operating details in the [AMSAT amateur satellite index](https://www.amsat.org/amateur-satellite-index).

Imported records retain their SatNOGS transmitter ID. SatNOGS DB data comes from Libre Space Foundation and is licensed under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). [SatNOGS DB API documentation](https://docs.satnogs.org/projects/satnogs-db/en/latest/api.html)

### Sync the catalog for field use

Update the desktop app, the station gateway, and the Android app to the same release. Connect the Pixel to the station once or reuse its saved pairing. Open **Use this device → Satellites** and wait for **Synced**, or tap **Sync now**. The first sync copies the desktop catalog and merges additions and edits made on the phone. Your field copy is saved on the phone. Changes made offline sync when the app can reach the station again.

Changes to separate presets can merge automatically. If both devices edit the same transponder's radio settings, choose **Review changes** and compare **Phone** and **Desktop** before keeping a version. Catalog sync runs independently of pass tracking and uses the station pairing, so it can run while the desktop has station control. Observer settings and hardware settings stay with their respective devices.

If several services share a satellite, select the right **Operating preset** in Pass controls. For example, choose the ISS voice repeater or its UHF APRS preset according to what you want to receive. Verify the payload schedule and frequencies with the operator.

### Track a pass

1. Read the selected satellite panel for AOS, LOS, duration, azimuth, elevation, range, and RX/TX Doppler estimates. AOS is acquisition of signal at your configured threshold. LOS is loss of signal at that threshold. The LOS date and time turn from grey to yellow at AOS.

   On desktop, each azimuth, elevation, and Doppler frequency card shows the corresponding antenna or radio reading directly under the satellite value. The title bar shows the observer location.
2. Choose **Track live**. The app joins a pass in progress or waits for acquisition. Receive CAT can tune while the satellite is below the horizon. Rotator motion follows the configured elevation and cable limits.
3. While a pass runs, you can browse lists and choose the next satellite. The main panel stays with the active pass. Use **Stop pass** to end tracking early.

Live tracking announces acquisition and loss of signal at the configured elevation threshold through the device's speech output. The desktop app or phone running the pass speaks the satellite name. Joining a pass in progress only announces its end. Linux uses Speech Dispatcher when `spd-say` is installed.

### Operator tools

Open **Operator tools** from the desktop header or the phone's **Station** tab.

- **Pass reports and ephemerides** generate a chronological schedule or a time-by-time table for the selected satellite. Save an optional **Second observer grid** in **Station settings → Observer** to include its live look angles, distance, and shared visibility in future reports. Orbital phase is shown on the 0–256 MA scale. Nadir squint describes the geometry for an Earth-pointing spacecraft antenna. It requires that attitude to represent the actual antenna angle. Copy the complete table as CSV, or save the CSV and open a printable report on desktop.
- **Satellite priorities** ranks saved satellites. Drag the highest priority to the top, save the order, then choose **Start priority tracking**. The app queues a rising pass as acquisition approaches. A higher-priority pass can take over once in range and the radio confirms receive. A failed or unsupported transmit-state readback defers the handoff until the current pass finishes.
- **Point at the Sun** and **Point at the Moon** use the station engine and rotator. Check the corresponding ephemeris before starting. The rotator follows a rolling path checked against elevation, azimuth, and cable travel. Use **Stop pass** to end movement. Solar and lunar ephemerides use the station engine.
- **Publish SatPC32-compatible DDE** enables read-only Windows telemetry for compatible logger and SDR clients. Connect using service `SatPC32`, topic `SatPcDdeConv`, and item `SatPcDdeItem`. The stream includes pointing, frequencies, modes, orbital phase, and range rate.

In a saved transponder's editor, **Linear tuning and converter offsets** stores the tuning direction, uplink correction, and RF-minus-IF offsets. Enable **Follow the receive VFO dial** to move the paired uplink as you tune across a linear passband. Enter a dial range that fits the transponder. Use Split CAT with addressable VFO readback, or the direct FT-991A field connection. During a live split pass, **Uplink trim** lets you adjust the calibration. After the pass, use **Save uplink calibration to preset** in Operator tools.

### Check orbital data

In **Station settings → Tracking → Keplerian sources**, enable AMSAT, CelesTrak, or both. **Add Keplerian source** accepts a named, direct HTTPS TLE or OMM JSON catalog. With several feeds enabled, the engine chooses the newest valid orbital epoch per satellite.

The selected satellite panel shows the source and epoch actually in use. **Keps** in the Satellites panel shows the download time and next refresh. Use the refresh button for a manual update. An automatic refresh can run while idle, and the current pass keeps its planned elements through LOS.

Switching satellites and choosing **Track live** use the newest usable cached elements right away. Either action can request a background refresh for a source after two missed refresh intervals, or on its first download. An active pass keeps its planned orbit until LOS. The regular automatic schedule and the manual refresh button remain available.

[AMSAT reception reports](https://status.amsat.org/) · [ARISS operating status](https://www.ariss.org/current-status-of-iss-stations.html) · [CelesTrak orbital-data formats](https://celestrak.org/NORAD/documentation/gp-data-formats.php)

<!-- page -->

## Operate the radio

### Read the dashboard

In the current satellite panel, compare the **Satellite** row's predicted azimuth, elevation, and Doppler-corrected frequencies with the **Station** row's antenna position and radio frequencies. The **Radio** details show the model, VFO assignments, and split status. Two VFO readouts require hardware support for reading both without changing VFOs.

The desktop header shows the observer's latitude, longitude, and grid square beside the app name. The rotator and radio panels appear below the map by default. Drag a panel by its title bar and drop it on another panel's highlighted left or right edge to place them side by side. Drop on the top or bottom edge to create a row. Drag a panel's lower-right corner to resize it.

Drag the **Satellites** title bar to either window edge to choose its side. The list uses the saved side when the window is wide enough to show it alongside the dashboard. Drag its divider to change the list's width. The layout saves automatically. **Reset layout** in the header restores the default positions and sizes.

When CAT readback is unavailable, the frequency columns show a warning and the Radio details show the connection status. Use the model link or **Configure rigctld** to open settings.

### Choose a CAT operating mode

- **Receive only**. Enable **Receive CAT** before **Track live**. The app tunes the receive VFO and applies a supported operating mode for the preset. The TX card continues to show an estimate.
- **Split VFOs**. In **Tracking**, select **Split VFOs** and the receive VFO. Use a preset with saved RX and TX frequencies. Enable receive and split CAT in Pass controls, then confirm both VFO frequencies, their operating modes, and which VFO is marked TX. Set **Split CAT TX update interval** if the rig switches VFOs for uplink updates.
- **Single VFO with Prepare TX (FT-817ND)**. Set the same receive VFO on the radio and turn off front-panel split. Choose **Prepare TX** in the app and wait for the confirmed uplink before using the microphone PTT. Use **Return to RX** to cancel preparation. The app resumes receive tuning after the transmit cycle.

Confirm the radio's transmit frequency or VFO before your first contact on a new setup. Split support varies by radio and Hamlib backend. A split failure or a paused CAT indicator calls for checking the radio's front panel and the app's status before transmitting.

If Split CAT loses the connection during a queued or active pass, Satellite Station keeps the pass and retries the connection. It resumes both VFOs once rigctld reports PTT type **None**, the radio matches the original backend, and CAT confirms receive. If rigctld has exited, start it with **Enable CAT PTT** off so the next retry can connect. Remote voice PTT stays disabled for that pass after a CAT outage.

### Modes, keying, and audio

The operating preset supplies the intended voice or data mode. Use the appropriate FM, linear, or packet preset for the payload in use. On a supported rig the app applies data-mode settings for compatible presets. Packet audio can be sent to a separate decoder such as Dire Wolf, and voice can be monitored through the radio speaker.

**Enable CAT PTT** in Windows Hamlib settings affects a newly started local radio daemon. Use PTT type **None** for ordinary Android CAT. The optional hold-to-talk setup below requires **Rig** and checks the active Split CAT route before keying.

<!-- page -->

## Operate the antenna rotator

### Establish the position and limits

In **Station settings → Rotator**, enter the actual azimuth and elevation travel limits and the minimum movement threshold. For a mount using cable-wrap protection, enter the untwisted heading and the measured safe clockwise and counterclockwise travel from that heading.

Physically check that the cable bundle is relaxed at the configured reference, then choose **Confirm untwisted heading**. The Antenna rotator panel shows the measured position and the estimated cable rotation. Use **Use saved position** at startup when the controller readback agrees and you know the antenna stayed in that position. Check the physical cable routing again after relocation or unexplained movement.

### Let the rotator follow a pass

1. Test position readback and enable **Rotator** in Pass controls.
2. Choose **Track live**. The app checks the predicted track against the permitted travel and cable limits, including any crossing through north. It may position the antenna ahead of AOS.
3. Compare the **Station** and **Satellite** rows during tracking. If the full route cannot fit, check the rotator notice. Radio tracking can continue when pointing is unavailable.

After a connection loss, a successful Hamlib test confirms that the controller can report its current position. If the app has lost its cable reference, wait for the pass to end and confirm the physically untwisted heading before enabling **Rotator** for the next pass.

Use **Stop pass** to request a stop if the antenna is tracking. If a communication failure prevents stop confirmation, use the controller's local stop control and inspect the mount.

### Return Home and restart

Use **Return Home** while idle to return to 0° azimuth and 0° elevation. The button is disabled once the app confirms Home. Use **Stop homing** if you need to interrupt the move. For automatic return, enable **Return Home after a pass** in the Rotator settings. This runs after a completed pass the antenna followed.

During an idle **Restart rotctld**, the app can retain a confirmed cable reference when both axes match before and after the restart. A changed position or missing feedback requires confirmation before automatic pointing. Console commands and local jog controls can change the antenna's position outside the app's cable tracking.

**Verify orientation with a WitMotion WT9011DCL.** Mount the sensor rigidly on the antenna with its +Y arrow along the antenna's pointing direction and +Z up when the antenna is level. Turn on the sensor. In **Antenna rotator** on desktop or **Station** on Android, choose **Connect WitMotion** and select the sensor. The device running the app needs to be within Bluetooth LE range.

The sensor's measured elevation appears beside the rotator readback. For azimuth, stop the antenna near level at a known true bearing, then choose **Align sensor azimuth**. Check the reading against a second known bearing before relying on it. Align again after reconnecting. The azimuth display is blank near vertical, where the antenna's heading is ambiguous. Perform any magnetic calibration with WitMotion's software and check for interference at the mounted location. Sensor readings are for comparison only. The rotator controller still supplies the position used for movement and cable-wrap tracking.

If **Track live** is blocked by an unconfirmed cable position, **Track without rotator** starts the pass with the current CAT settings and leaves the antenna in place.

If **Antenna position unavailable** appears in red, hover for the reported error and open **Configure rotctld**. On a Bluetooth setup, check that the controller and adapter are powered, paired, and assigned the saved outgoing port.

<!-- page -->

## Use the maps

### Sky plot

The sky plot shows azimuth around its edge and elevation toward the center. North is at the top and the center is the zenith. Select **Visible now** to display all visible satellites in the selected group and filter. Hover over a dot for its position or click it to select that satellite. Overlapping dots offer a list of targets.

### World map

**World map** shows the satellite and ground track, including while the satellite is below the horizon. The observer marker shows your configured station location. The arrows on the ground track show the direction of travel.

- **Rectangular** uses a selectable basemap. Open **Map options → Basemap** and choose **OpenStreetMap**, **Basic**, or **Terrain**. Basic and Terrain are bundled offline.
- **Round · Equidistant** centers the disk on the observer and represents distance and bearing from that center. **Round · Equal area** preserves relative area. Both round views use the offline map.
- Scroll or pinch to zoom. Drag to pan and use the map controls to center on the observer or satellite. **Reset world map** restores the overview.

### Map options

Enable the footprint, Maidenhead grid, Sun and Moon markers, day/night terminator, city lights, ground track, arrows, labels, or observer distance rings in **Map options**. Choose **Apply** to save the view. The footprint uses the satellite's geometric horizon. Observer distance rings appear on round maps.

Choose **Terrain + Maidenhead** for a rectangular terrain preset with grid fields, place labels, and day/night shading. Adjust **Night shading** or **City lights brightness** in Map options. The city-lights layer is based on historical satellite imagery and uses the displayed time to shade the night side.

<!-- page -->

## Use Android over Wi-Fi

### Set up the Windows gateway

The gateway hosts the tracking engine and capture device on the Windows station. The Windows computer must be awake, signed in, and reachable from the phone. Use the same local network and keep Hamlib's control daemons on loopback for the gateway.

1. In PowerShell 7, use `mobile\Start-MobileStation.ps1 -ListAudio` to find the Windows capture input connected to your radio. Setup uses OpenSSL to create the local pairing certificate.
2. For the first shared setup, close the Windows app and run `mobile\Start-MobileStation.ps1 -Bind <private-IP> -AudioName "<capture-name>" -InstallAutoStart` from the station folder. The default gateway port is TCP 4545. If a firewall rule is needed, scope it to the private profile and local subnet.
3. Open the Windows app. Select **Phone pairing** beside Station settings. On Android tap **Scan QR code**, allow camera access, and scan the code. You can also paste the pairing text. Keep the QR and text private.

Android saves a successfully connected station. Use **Reconnect** the next time. If the station IP changes, update the Windows gateway binding and pair again. **Forget saved station** clears the stored pairing from the phone.

### Listen or take control

Android opens on **Pass**, with the selected satellite, AOS or LOS countdown, Doppler frequencies, and live tracking controls. Use **Satellites** for the catalog and predicted passes, **Map** for the sky plot and world map, and **Station** for the observer, radio, rotator, and settings. Wider screens put these destinations in a side rail.

- **Listen** starts the station's receive-audio stream. It is available while the desktop controls the station. Check the Android media output and volume if the stream is silent.
- **Take control** enables the phone's station controls. If a desktop pass is active, choose **Wait until LOS** to queue the handoff or **Stop pass and take control** to end it and wait for hardware cleanup.
- The **Disconnect from station** icon in the top action row returns control to the desktop after cleanup. When the gateway loses the phone session during an Android-controlled pass, it stops that pass.
- With control on Android, open **Station → Station settings** to start or restart an idle Windows Hamlib daemon. Set hardware model, serial port, and baud rate on Windows. Android can enable configured Keplerian feeds for its session.

### Hold to talk on Android

Remote voice is off by default. To enable it, select the radio's dedicated Windows USB playback endpoint using `mobile\Start-MobileStation.ps1 -ListTransmitAudio`. While idle, configure the shared gateway with `mobile\Start-MobileStation.ps1 -TransmitAudioName "<radio-playback-name>" -InstallAutoStart`. Set the rig's transmit audio input to the matching USB audio path and start its Hamlib daemon with **Enable CAT PTT**.

On Android, take control, choose a voice preset, and start live tracking with **Split CAT**. When **Hold PTT** is enabled, press and hold it, allow microphone access if prompted, and speak when it reads **Transmitting**. Release to return to receive. The station also releases PTT when the phone disconnects or microphone frames stop arriving. Run the gateway setup with `-DisableTransmitAudio -InstallAutoStart` to disable remote voice.

<!-- page -->

## Troubleshoot the station

### Pass and orbital data

- **No upcoming entries.** Verify observer location, selected group, heard filter, minimum elevation, and Keps update status. Choose **All amateur**, relax the heard filter, and refresh the list to check broader visibility.
- **A feed times out.** Check the Keps line and the selected satellite's source and epoch. Enable another reachable catalog or check that a custom URL returns valid TLE text or OMM JSON.
- **Silent satellite.** Verify the current service and preset. Check the actual RX frequency and mode in the Radio panel. Open receiver squelch and verify the speaker or capture path on a known receive signal. Check measured antenna position near the pass maximum.

### Radio, rotator, and gateway

- **Red hardware status.** Use the Hamlib settings link. Check the host and port, power, cable and serial device. Use **Test** for a read-only check. For startup failures use **Open log** when offered. Local daemon startup logs are in the station folder.
- **A port is already in use.** An existing listener may be the correct daemon. Test its model and readback before restarting it. A different program on the port requires you to identify that program or choose a free port.
- **Antenna shows no movement.** Confirm that the Rotator switch is on, the controller is responding, the cable reference is known, and the planned path fits the configured limits. Compare the actual and target positions rather than inferring movement from the sky plot.
- **CAT stops updating during a pass.** Open `station.json.cat.jsonl` beside the station profile. It records CAT setup, occasional tuning samples, and failures with the recent commands and responses. The previous file is retained as `station.json.cat.jsonl.previous` when the log rotates.
- **Android connects but is silent.** Verify **Listen**, media volume and output, and the selected Windows capture endpoint. Check the radio's speaker and squelch to verify that the rig is receiving audio. If the phone cannot connect, check the laptop's gateway task, private LAN IP, firewall and pairing code.
- **The tracking engine exited.** Start from the extracted package launcher. Check that `station.json`, the compiled engine and the Node.js runtime are available. Keep a backup of your station settings before reinstalling.

### Terms used in the app

- **AOS and LOS** mark acquisition and loss of signal at your configured elevation threshold.
- **Keps** are orbital elements. Their reference time, the **epoch**, is shown in UTC.
- **CAT** is computer-aided transceiver control. A **VFO** is a radio frequency register.
- **Split** uses separate receive and transmit VFOs. **PTT** is push-to-talk keying.
- **Range** measures the straight-line distance from the observer to the satellite.
