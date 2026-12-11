#!/bin/sh
set -eu
cd -- "$(dirname -- "$0")"
station_root=$(pwd)
if [ ! -e station.json ]; then
  cp profiles/station-example.json station.json
fi
export SATELLITE_NODE="$station_root/runtime/node"
case "$(uname -s)" in
  Darwin) exec "$station_root/Satellite Station.app/Contents/MacOS/satellite_station" ;;
  *) exec "$station_root/desktop-app/satellite_station" ;;
esac
