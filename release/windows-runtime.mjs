import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const runtimeFiles = ["msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll"];

export function bundleWindowsRuntime(directory) {
  const programFiles = process.env["ProgramFiles(x86)"];
  if (!programFiles) throw new Error("The Windows x64 release requires Visual Studio C++ build tools.");
  const vswhere = join(programFiles, "Microsoft Visual Studio", "Installer", "vswhere.exe");
  if (!existsSync(vswhere)) throw new Error("Could not find the Visual Studio installer (vswhere.exe).");

  const matches = execFileSync(vswhere, [
    "-latest", "-products", "*", "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
    "-find", "VC\\Redist\\MSVC\\*\\x64\\Microsoft.VC*.CRT\\msvcp140.dll",
  ], { encoding: "utf8" }).trim().split(/\r?\n/).filter(Boolean);
  const runtime = matches.sort((a, b) => b.localeCompare(a, "en", { numeric: true }))
    .map(dirname)
    .find(folder => runtimeFiles.every(file => existsSync(join(folder, file))));
  if (!runtime) throw new Error("Visual Studio's x64 Visual C++ redistributable DLLs are missing.");

  for (const file of runtimeFiles) copyFileSync(join(runtime, file), join(directory, file));
  writeFileSync(join(directory, "Microsoft Visual C++ Runtime.txt"),
    "Microsoft Visual C++ x64 runtime. Copyright Microsoft Corporation.\n" +
    "These DLLs are distributed under Microsoft's terms for Visual Studio redistributable code.\n" +
    "https://learn.microsoft.com/en-us/cpp/windows/redistributing-visual-cpp-files\n");
}
