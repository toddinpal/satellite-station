# Satellite Station

Satellite Station predicts amateur satellite passes and shows live azimuth, elevation, and Doppler-corrected frequencies. The Flutter desktop app includes sky and world maps, AMSAT status reports, and optional radio and rotator control through Hamlib. The TypeScript tracking engine also runs as a standalone CLI.

[User manual](docs/user-manual.md)

## Get started

- **Windows x64**. Get the portable ZIP from the repository's Releases page, extract it, and open `Start Satellite Station.cmd`. Set your Maidenhead grid square or coordinates in **Settings → Observer**. The ZIP includes Node.js and the Visual C++ runtime. Install Hamlib separately for radio or rotator control.
- **Linux x64 and macOS**. Extract the desktop archive and use the included **Start Satellite Station** launcher. The macOS ZIP is built for the architecture in its filename.
- **Build from source**. Use Node.js 22 or newer and a Flutter SDK that includes Dart 3.12 or newer. Follow the [desktop build instructions](desktop/README.md#build-from-source) or the CLI examples below.
- **Android**. Install the APK from the repository's Releases page. The [local-network gateway setup](mobile/README.md) covers station control, receive audio, and optional hold-to-talk.

## Contribute

Use GitHub Issues for bug reports and feature requests. Include the app version, operating system, and steps to reproduce a bug. For hardware issues, include the radio or rotator model and Hamlib version. Remove station coordinates, pairing codes, and other private details from shared logs and examples.

Open a pull request with the change and how you verified it. Run `npm test` at the repository root for the tracking engine. Run `flutter test` from `desktop/` for the app.

## Find a satellite and track it live

Install Node.js 22 or newer and run `npm ci` and `npm run build`. Copy [the example station profile](profiles/station-example.json) to `station.json` in the project directory and replace the example Denver coordinates with your station's latitude and longitude in decimal degrees and height in meters. West and south are negative.

List the amateur satellites currently above 5° elevation at your station. Results are sorted by elevation and include NORAD ID, azimuth, elevation, and any downlink frequency saved in your station profile.

```sh
npm start -- --visible --profile station.json --min-elevation 5
```

Choose a NORAD ID from the list. Here is how to track the ISS using the example profile's saved 437.800 MHz downlink. This example displays live tracking in the terminal with CAT disabled.

```sh
npm start -- --live --profile station.json --satellite 25544 --min-elevation 5
```

If the satellite has no saved downlink, add it under `satellites` in `station.json` or pass `--downlink-hz` with the nominal frequency in hertz. A saved uplink is optional and is used for display only. Visibility is based on orbit geometry. Consult the satellite operator for downlink frequencies and operating status. [ARISS station status](https://www.ariss.org/current-status-of-iss-stations.HTML) · [AMSAT satellite reports](https://status.amsat.org/)

After starting `rigctld` in VFO mode, enable automatic receive tuning by adding `--rigctld` and selecting the receive VFO. See the Hamlib setup below.

```sh
npm start -- --live --profile station.json --satellite 25544 --min-elevation 5 --rigctld 127.0.0.1:4532 --rx-vfo VFOA
```

Live mode joins a pass in progress or prints the next predicted window in UTC and waits. It searches up to 24 hours ahead. CAT connects at acquisition, tunes using the current clock and orbital elements, and stops at the end of the pass or when you press Ctrl+C. The default update is once per second. Use `--cat-step-hz` for the receiver's frequency resolution. A CAT error ends the session.

The default orbit source is AMSAT's current amateur TLE bulletin. Use `--source celestrak` on both commands for CelesTrak's amateur OMM catalog and direct NORAD lookups. Both providers are cached locally for two hours. A long wait refreshes the data and recalculates the pass. `--omm-file FILE` uses a downloaded CelesTrak GP JSON object or array instead. Live mode accepts orbital epochs up to seven days old and one day ahead of the station clock. [AMSAT TLE bulletin](https://www.amsat.org/tle/current/nasabare.txt) · [CelesTrak GP formats and update guidance](https://celestrak.org/NORAD/documentation/gp-data-formats.php)

## Follow a live pass with a rotator

Start Hamlib's dummy azimuth/elevation rotator in a second terminal for a bench test.

```sh
rotctld -m 1 -T 127.0.0.1 -t 4533
```

For a physical controller, use `rotctld -l` to find its model number and start `rotctld` with the controller's model, device, baud rate, and any required backend options. Use an azimuth/elevation controller that reports both position axes and supports stop. Set the `rotator` limits in `station.json` to match the controller's mechanical angle convention, travel limits, and cable clearance. The example below shows the defaults used when the section is omitted. [Hamlib supported rotators](https://github.com/Hamlib/Hamlib/wiki/Supported-Rotators) · [Hamlib rotctld commands](https://hamlib.sourceforge.net/html/rotctld.1.html)

```json
{
  "rotator": {
    "minAzimuthDeg": 0,
    "maxAzimuthDeg": 360,
    "minElevationDeg": 0,
    "maxElevationDeg": 90,
    "minMoveDeg": 0.5
  }
}
```

Track with the rotator alone or add the existing `--rigctld` and `--rx-vfo` options for simultaneous receive tuning. Rotator-only tracking can select a NORAD ID without a saved downlink.

```sh
npm start -- --live --profile station.json --satellite 25544 --min-elevation 5 --rotctld 127.0.0.1:4533
```

At acquisition, the app reads the mount position and checks the predicted path. It chooses one continuous azimuth range for the pass and checks every commanded target against the configured limits. A mount limited to 0°–360° cannot follow a continuous path across north. If your controller and cabling support overlap, configure the actual limits, for example 0°–450° for eligible north crossings. The mount's minimum elevation can raise the acquisition threshold. A predicted path outside the configured limits ends the run before motion. Near-zenith passes can demand faster azimuth movement than the mount can deliver.

The mount columns show the acknowledged targets. A dash marks an update skipped by the movement deadband. Once movement has been commanded, the app sends stop at the end of the pass, on Ctrl+C, or after a tracking failure. If it cannot confirm the stop, the CLI reports an error. Use the controller's stop control if the connection is lost.

## Run the offline demo

Install Node.js 22 or newer. Run these commands from this directory.

```sh
npm ci
npm run build
npm start
```

The demo replays a historical ISS pass over Denver on June 5, 2019. The bundled frequency pair is for demonstrating the tuning calculations. After installing the dependencies, replay works offline.

```sh
npm start -- --help
npm start -- --step-seconds 10 --speed 60
npm start -- --profile my-station.json --pass 2 --min-elevation 5
```

Copy [the demo profile](profiles/iss-demo.json) for your own station. Set the observer's latitude and longitude in decimal degrees, with west and south negative, and height in meters. Set the nominal spacecraft frequencies in hertz and use a UTC search start near the epoch of the orbital elements. Supply either two intact TLE lines in `tle` or replace `tle` with `omm` containing one object from a CelesTrak GP JSON response. `--from` overrides the start time. The app searches the next 24 hours and replays the selected visible pass. Pass detection samples elevation every five seconds, so very short segments that graze the elevation mask can be missed.

## Try receive-only CAT

Install Hamlib separately and start the dummy radio in a second terminal.

```sh
rigctld -m 1 -T 127.0.0.1 -t 4532 --vfo
```

Replay the pass into its VFO A.

```sh
npm start -- --rigctld 127.0.0.1:4532 --rx-vfo VFOA --speed 60 --step-seconds 30
```

The last column shows the RX frequency acknowledged by Hamlib. A dash means the frequency was unchanged after rounding and the write was skipped. `--cat-step-hz 100` is useful for a rig that accepts 100 Hz steps. Commands are sent one at a time, at least 250 ms apart. The replay stops on a rejected command, timeout, or disconnect.

For a physical receiver, use `rigctld -l` to look up its model and start `rigctld` with the matching model, device, baud rate, and any required backend settings. Keep `--vfo` enabled and choose the receiver's VFO with `--rx-vfo`. A typical Windows serial device is `COM5`, a Linux device is `/dev/ttyUSB0`, and a macOS device starts with `/dev/cu.`. Use a dedicated receiver or inhibit transmit on a transceiver during playback. The prototype writes the selected VFO's frequency. TX values are display-only, and radio mode and split are set at the rig. The selected VFO stays on the last accepted frequency when playback ends.

This is simulated time, including at `--speed 1`. With real hardware, use replay to check CAT behavior on the bench.

## Verify

```sh
npm test
```

The tests cover Doppler signs, horizon crossings, current visibility, catalog reuse, live scheduling, continuous rotator travel across north, and Hamlib pointing and stop commands.

[Satellite.js orbital elements and propagation](https://shashwatak.github.io/satellite-js/docs/intro) · [CelesTrak GP data](https://celestrak.org/NORAD/documentation/gp-data-formats.php) · [Hamlib rigctld manual](https://github.com/Hamlib/Hamlib/blob/master/doc/man1/rigctld.1)

## License

Satellite Station's original code is available under the [MIT License](LICENSE). Third-party components retain their own terms, including the [Inter font license](desktop/assets/fonts/OFL.txt), [Android notices](desktop/android/NOTICE), and [map data attributions](desktop/README.md).
