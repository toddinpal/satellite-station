import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { bundleWindowsRuntime } from "./windows-runtime.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const out = resolve(process.argv[2] ?? "release-output");
const { version } = JSON.parse(readFileSync(join(root, "package.json"), "utf8"));
const win = process.platform === "win32";
const mac = process.platform === "darwin";
if (!win && !mac && process.platform !== "linux") throw new Error("Unsupported desktop host.");
if (win && process.arch !== "x64") throw new Error("This Windows release targets x64.");
const platform = win ? "Windows" : mac ? "macOS" : "Linux";
const arch = process.arch === "arm64" ? "arm64" : "x64";
const name = ["Satellite-Station", version, platform, arch].join("-");
const stage = join(out, name);
mkdirSync(out, { recursive: true });
mkdirSync(stage);
const copy = (source, target) => cpSync(source, target, { recursive: true, verbatimSymlinks: true });

for (const file of ["package.json", "package-lock.json", "LICENSE", "dist", "profiles", "README.md", "docs"]) {
  copy(join(root, file), join(stage, file));
}
copy(join(root, "desktop", "README.md"), join(stage, "Desktop-README.md"));
const nodeBin = dirname(process.execPath);
const nodeLicense = [join(nodeBin, "LICENSE"), join(nodeBin, "..", "LICENSE")].find(existsSync);
if (!nodeLicense) throw new Error("The bundled Node.js distribution has no LICENSE file.");
const runtime = join(stage, "runtime");
mkdirSync(runtime);
copy(nodeLicense, join(runtime, "LICENSE"));
copy(process.execPath, join(runtime, win ? "node.exe" : "node"));

if (win) {
  const desktop = join(stage, "desktop-app");
  copy(join(root, "desktop", "build", "windows", "x64", "runner", "Release"), desktop);
  bundleWindowsRuntime(desktop);
  const mobile = join(stage, "mobile");
  mkdirSync(mobile);
  for (const file of ["README.md", "Start-MobileStation.ps1"]) copy(join(root, "mobile", file), join(mobile, file));
  execFileSync("dotnet", ["publish", join(root, "mobile", "StationAudio"), "-c", "Release",
    "-r", "win-x64", "--self-contained", "true", "-o", join(mobile, "audio")], { stdio: "inherit" });
  if (!existsSync(join(mobile, "audio", "StationAudio.exe"))) throw new Error("Windows audio helper is missing.");
  copy(join(root, "release", "Start Satellite Station.cmd"), join(stage, "Start Satellite Station.cmd"));
} else {
  const build = join(root, "desktop", "build");
  if (mac) {
    copy(join(build, "macos", "Build", "Products", "Release", "satellite_station.app"),
      join(stage, "Satellite Station.app"));
    const executable = join(stage, "Satellite Station.app", "Contents", "MacOS", "satellite_station");
    const arches = execFileSync("lipo", ["-archs", executable], { encoding: "utf8" }).trim().split(/\s+/);
    if (!arches.includes(arch === "x64" ? "x86_64" : "arm64")) throw new Error("Wrong macOS architecture.");
    execFileSync("codesign", ["--verify", "--deep", "--strict", join(stage, "Satellite Station.app")], { stdio: "inherit" });
  } else {
    copy(join(build, "linux", arch, "release", "bundle"), join(stage, "desktop-app"));
  }
  const launcher = join(root, "release", "Start Satellite Station.sh");
  writeFileSync(join(stage, mac ? "Start Satellite Station.command" : "Start Satellite Station"),
    readFileSync(launcher), { mode: 0o755 });
}

// The release includes runtime dependencies, with their upstream license files.
execFileSync(win ? "npm.cmd" : "npm", ["ci", "--omit=dev", "--ignore-scripts", "--no-audit", "--no-fund"],
  { cwd: stage, stdio: "inherit", shell: win });
execFileSync(join(runtime, win ? "node.exe" : "node"), ["dist/cli.js", "--help"], { cwd: stage, stdio: "ignore" });

const archive = join(out, name + (win || mac ? ".zip" : ".tar.gz"));
if (mac) execFileSync("ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", stage, archive], { stdio: "inherit" });
else if (win) execFileSync("tar.exe", ["-a", "-cf", archive, "-C", out, name], { stdio: "inherit" });
else execFileSync("tar", ["-czf", archive, "-C", out, name], { stdio: "inherit" });
console.log(archive);
