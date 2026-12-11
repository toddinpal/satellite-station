@echo off
setlocal
pushd "%~dp0"
if not exist "station.json" copy /y "profiles\station-example.json" "station.json" >nul
set "SATELLITE_NODE=%~dp0runtime\node.exe"
start "Satellite Station" "%~dp0desktop-app\satellite_station.exe"
popd
