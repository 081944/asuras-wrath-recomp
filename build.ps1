# Build Asura's Wrath Recompiled on Windows (PowerShell).
#
#   .\build.ps1                 release build for your CPU (-march=native)
#   .\build.ps1 -Config debug   debug build (also: relwithdebinfo)
#   .\build.ps1 -Portable       -msse4.1 baseline, runs on any SSE4.1 CPU (for sharing)
#   .\build.ps1 -Codegen        force a full rexglue codegen re-run
#   .\build.ps1 -Clean          wipe the build directory first
#   .\build.ps1 -Android        build Android APK(s) natively on Windows
#   .\build.ps1 -Android -Abis arm64-v8a   build one Android ABI only (default: arm64-v8a)
#
# Needs: Visual Studio 2022 Build Tools (the Windows SDK and its C runtime),
# LLVM clang 20+ on PATH, CMake 3.25+, Ninja, Git, and the Vulkan SDK. Run it
# from a "Developer PowerShell for VS 2022" (x64), so clang finds the SDK.
# CPU flags: as build.sh, passed to everything, SDK included.
param(
  [ValidateSet("release", "debug", "relwithdebinfo")] [string]$Config = "release",
  [switch]$Portable,
  [switch]$Codegen,
  [switch]$Clean,
  [switch]$Android,
  [string]$Abis = "arm64-v8a"
)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

# --- Android build (native Windows via Gradle + NDK) -------------------------
if ($Android) {
  $AndroidHome = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { Join-Path $env:LOCALAPPDATA "Android\Sdk" }
  if (-not (Test-Path (Join-Path $AndroidHome "ndk"))) {
    throw "No Android SDK/NDK found in $AndroidHome"
  }
  $env:ANDROID_HOME = $AndroidHome

  # Ensure JAVA_HOME points to JDK 17/21 (Android Studio JBR) if available
  if (-not $env:JAVA_HOME -and (Test-Path "C:\Program Files\Android\Android Studio\jbr")) {
    $env:JAVA_HOME = "C:\Program Files\Android\Android Studio\jbr"
  }
  if ($env:JAVA_HOME) {
    $env:PATH = "$env:JAVA_HOME\bin;$env:PATH"
  }

  # Ensure glslc is available (mantra_renderer host shaders)
  if (-not (Get-Command "glslc" -ErrorAction SilentlyContinue)) {
    throw "glslc is not on PATH (install Vulkan SDK)"
  }

  # Create android/local.properties if missing
  $LocalProps = Join-Path $PSScriptRoot "android\local.properties"
  if (-not (Test-Path $LocalProps)) {
    $EscSdk = ($AndroidHome -replace '\\', '\\') -replace ':', '\:'
    Set-Content -Path $LocalProps -Value "sdk.dir=$EscSdk" -Encoding ASCII
  }

  # Ensure submodules are initialized
  if (-not (Test-Path "thirdparty\rexglue\CMakeLists.txt")) {
    git submodule update --init --recursive
    if ($LASTEXITCODE -ne 0) { throw "git submodule update failed" }
  }

  # Windows git checkouts without core.symlinks=true turn libmspack's symlinks
  # into 1-line text files; materialize them from libmspack/mspack/ if needed
  # and mark them skip-worktree so the submodule stays clean in git status.
  $MspackRoot = Join-Path $PSScriptRoot "thirdparty\rexglue\thirdparty\libmspack"
  $MspackCab = Join-Path $MspackRoot "cabextract\mspack"
  $MspackReal = Join-Path $MspackRoot "libmspack\mspack"
  if ((Test-Path $MspackCab) -and (Test-Path $MspackReal)) {
    Get-ChildItem $MspackCab -File | ForEach-Object {
      $first = Get-Content $_.FullName -TotalCount 1 -ErrorAction SilentlyContinue
      if ($first -like "../../libmspack/mspack/*") {
        $src = Join-Path $MspackReal $_.Name
        if (Test-Path $src) {
          Copy-Item -Force $src $_.FullName
          git -C $MspackRoot update-index --skip-worktree "cabextract/mspack/$($_.Name)" 2>$null
        }
      }
    }
  }

  # Cross-build DXC (libdxcompiler.so) for on-phone shader cache building
  & (Join-Path $PSScriptRoot "tools\build_dxc_android.ps1") -Abis $Abis
  if ($LASTEXITCODE -ne 0) { throw "build_dxc_android.ps1 failed" }

  if ($Clean) {
    $AndroidBuildDir = Join-Path $PSScriptRoot "out\build\android-gradle"
    if (Test-Path $AndroidBuildDir) { Remove-Item -Recurse -Force $AndroidBuildDir }
  }

  $Task = if ($Config -eq "debug") { "assembleDebug" } else { "assembleRelease" }
  Push-Location (Join-Path $PSScriptRoot "android")
  try {
    & .\gradlew.bat "-Pasura.abis=$Abis" $Task
    if ($LASTEXITCODE -ne 0) { throw "Gradle $Task failed" }
  } finally {
    Pop-Location
  }

  $Kind = if ($Task -eq "assembleDebug") { "debug" } else { "release" }
  $ApkDir = Join-Path $PSScriptRoot "android\app\build\outputs\apk\$Kind"
  Get-ChildItem -Path $ApkDir -Filter "*.apk" | ForEach-Object {
    $mb = [math]::Round($_.Length / 1MB, 1)
    Write-Host "[+] APK: $($_.FullName) ($mb MB)"
  }
  exit 0
}

foreach ($tool in "cmake", "ninja", "clang++", "git") {
  if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
    throw "$tool is not on PATH (see the requirements at the top of build.ps1)"
  }
}

$Preset = "win-amd64-$Config"
$BuildDir = Join-Path $PSScriptRoot "out\build\$Preset"

# --- CPU flags ---------------------------------------------------------------
$CpuFlags = "-msse4.1"
if (-not $Portable) {
  $null = "" | clang++ -march=native -x c++ -E - 2>$null
  if ($LASTEXITCODE -eq 0) { $CpuFlags = "-march=native" }
  else { Write-Host "[!] clang++ does not accept -march=native; using the portable baseline" }
}
Write-Host "[+] Preset: $Preset, CPU flags: $CpuFlags"

# --- Submodule ---------------------------------------------------------------
if (-not (Test-Path "thirdparty\rexglue\CMakeLists.txt")) {
  git submodule update --init --recursive
  if ($LASTEXITCODE -ne 0) { throw "git submodule update failed" }
}

# --- Codegen -----------------------------------------------------------------
# The CMake build runs codegen itself when its inputs change; -Codegen drops
# the stamp to force a full re-run.
if ($Codegen) {
  Remove-Item -ErrorAction SilentlyContinue generated\default\codegen.build.stamp, generated\default\codegen.stamp
}

# --- Configure & build -------------------------------------------------------
if ($Clean -and (Test-Path $BuildDir)) { Remove-Item -Recurse -Force $BuildDir }
cmake --preset $Preset "-DCMAKE_C_FLAGS=$CpuFlags" "-DCMAKE_CXX_FLAGS=$CpuFlags"
if ($LASTEXITCODE -ne 0) { throw "configure failed" }
cmake --build $BuildDir --parallel
if ($LASTEXITCODE -ne 0) { throw "build failed" }
Write-Host "[+] Built: $BuildDir\asura_wrath.exe"
