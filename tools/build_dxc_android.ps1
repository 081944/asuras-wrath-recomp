# Cross-builds DXC (libdxcompiler.so) for Android on Windows (PowerShell).
# Windows counterpart to tools/build_dxc_android.sh.
#
#   .\tools\build_dxc_android.ps1                 default: arm64-v8a
#   .\tools\build_dxc_android.ps1 -Abis arm64-v8a,x86_64
#
# Uses Visual Studio 2022 (cl.exe + Ninja) to build host llvm-tblgen.exe and
# clang-tblgen.exe, then cross-compiles libdxcompiler.so with the Android NDK
# version pinned in android/app/build.gradle.kts.
param(
  [string[]]$Abis = @("arm64-v8a")
)
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
Set-Location $RepoRoot

# Support comma-separated single argument like "arm64-v8a,x86_64"
$Abis = @($Abis | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
if ($Abis.Count -eq 0) { $Abis = @("arm64-v8a") }

$DxcTag = "v1.8.2407"
$Root = Join-Path $RepoRoot "out\dxc"
$SrcDir = Join-Path $Root "src"
$HostDir = Join-Path $Root "host"

$AndroidHome = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { Join-Path $env:LOCALAPPDATA "Android\Sdk" }
$GradleText = Get-Content (Join-Path $RepoRoot "android\app\build.gradle.kts") -Raw
if ($GradleText -notmatch 'ndkVersion\s*=\s*"([^"]+)"') { throw "ndkVersion not found in android/app/build.gradle.kts" }
$NdkVersion = $Matches[1]
if ($GradleText -notmatch 'minSdk\s*=\s*(\d+)') { throw "minSdk not found in android/app/build.gradle.kts" }
$MinSdk = $Matches[1]

$Ndk = Join-Path $AndroidHome "ndk\$NdkVersion"
$Toolchain = Join-Path $Ndk "build\cmake\android.toolchain.cmake"
$Strip = Join-Path $Ndk "toolchains\llvm\prebuilt\windows-x86_64\bin\llvm-strip.exe"

if (-not (Test-Path $Strip)) {
  throw "Android NDK $NdkVersion (windows-x86_64) not found in $AndroidHome\ndk"
}

$NeedBuild = $false
foreach ($abi in $Abis) {
  $outLib = Join-Path $Root "jniLibs\$abi\libdxcompiler.so"
  if (-not (Test-Path $outLib)) { $NeedBuild = $true }
}
if (-not $NeedBuild) {
  Write-Host "[+] DXC: already built ($($Abis -join ', '))"
  exit 0
}

$SdkCmake = Join-Path $AndroidHome "cmake\3.31.6\bin\cmake.exe"
$CmakeExe = if (Test-Path $SdkCmake) { $SdkCmake } else { "cmake" }
$SdkNinja = Join-Path $AndroidHome "cmake\3.31.6\bin\ninja.exe"
$NinjaExe = if (Test-Path $SdkNinja) { $SdkNinja } else { "ninja" }

if ($CmakeExe -eq "cmake" -and -not (Get-Command "cmake" -ErrorAction SilentlyContinue)) { throw "cmake is not on PATH" }
if ($NinjaExe -eq "ninja" -and -not (Get-Command "ninja" -ErrorAction SilentlyContinue)) { throw "ninja is not on PATH" }
$GitCmd = Get-Command "git" -ErrorAction SilentlyContinue
if (-not $GitCmd) { throw "git is not on PATH" }

# DXC's GetHostTriple.cmake invokes `sh autoconf/config.guess` when cross-compiling
# with a non-MSVC compiler (Android NDK clang). Add Git's usr\bin if `sh` isn't on PATH.
if (-not (Get-Command "sh" -ErrorAction SilentlyContinue)) {
  $GitRoot = Split-Path (Split-Path $GitCmd.Source -Parent) -Parent
  $GitUsrBin = Join-Path $GitRoot "usr\bin"
  if (Test-Path (Join-Path $GitUsrBin "sh.exe")) {
    $env:PATH = "$GitUsrBin;$env:PATH"
  }
}

if (-not (Test-Path (Join-Path $SrcDir "CMakeLists.txt"))) {
  Write-Host "[*] Fetching DXC $DxcTag..."
  New-Item -ItemType Directory -Force -Path $Root | Out-Null
  git clone --depth 1 --branch $DxcTag --recurse-submodules --shallow-submodules `
    https://github.com/microsoft/DirectXShaderCompiler.git $SrcDir
  if ($LASTEXITCODE -ne 0) { throw "git clone DXC failed" }
}

$Jobs = if ($env:CMAKE_BUILD_PARALLEL_LEVEL) { $env:CMAKE_BUILD_PARALLEL_LEVEL } else { [Environment]::ProcessorCount }
$PredefinedCache = Join-Path $SrcDir "cmake\caches\PredefinedParams.cmake"
$CommonArgs = @(
  "-G", "Ninja",
  "-C", $PredefinedCache,
  "-DCMAKE_BUILD_TYPE=Release",
  "-DHLSL_INCLUDE_TESTS=OFF",
  "-DLLVM_INCLUDE_TESTS=OFF",
  "-DCLANG_INCLUDE_TESTS=OFF",
  "-DSPIRV_BUILD_TESTS=OFF",
  "-DLLVM_APPEND_VC_REV=OFF"
)

# --- Host table generators (llvm-tblgen.exe, clang-tblgen.exe) ---
$LlvmTblgen = Join-Path $HostDir "bin\llvm-tblgen.exe"
$ClangTblgen = Join-Path $HostDir "bin\clang-tblgen.exe"
if (-not (Test-Path $ClangTblgen) -or -not (Test-Path $LlvmTblgen)) {
  Write-Host "[*] DXC: building host table generators (llvm-tblgen, clang-tblgen)..."
  $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
  if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found; install Visual Studio 2022 Build Tools" }
  $vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
  if (-not $vsPath) { throw "Visual Studio C++ x64 build tools not found" }
  $vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvars64.bat"
  if (-not (Test-Path $vcvars)) { throw "vcvars64.bat not found at $vcvars" }

  $cmdConfigure = "`"$vcvars`" >nul && `"$CmakeExe`" -S `"$SrcDir`" -B `"$HostDir`" -G Ninja -DCMAKE_MAKE_PROGRAM=`"$NinjaExe`" -C `"$PredefinedCache`" -DCMAKE_BUILD_TYPE=Release -DHLSL_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF -DSPIRV_BUILD_TESTS=OFF -DLLVM_APPEND_VC_REV=OFF -DCMAKE_C_COMPILER=cl -DCMAKE_CXX_COMPILER=cl"
  cmd /c $cmdConfigure
  if ($LASTEXITCODE -ne 0) { throw "DXC host configure failed" }

  $cmdBuild = "`"$vcvars`" >nul && `"$NinjaExe`" -j $Jobs -C `"$HostDir`" llvm-tblgen clang-tblgen"
  cmd /c $cmdBuild
  if ($LASTEXITCODE -ne 0) { throw "DXC host tblgen build failed" }
}

# --- Cross-build libdxcompiler.so per Android ABI ---
foreach ($abi in $Abis) {
  $outLib = Join-Path $Root "jniLibs\$abi\libdxcompiler.so"
  if (Test-Path $outLib) { continue }

  $triple = switch ($abi) {
    "arm64-v8a" { "aarch64-linux-android" }
    "x86_64"    { "x86_64-linux-android" }
    default     { throw "Unsupported ABI: $abi" }
  }

  $abiBuild = Join-Path $Root "android-$abi"
  Write-Host "[*] DXC: cross-building $abi (this takes several minutes)..."
  $cmakeArgs = @(
    "-S", $SrcDir,
    "-B", $abiBuild,
    "-DCMAKE_MAKE_PROGRAM=$NinjaExe"
  ) + $CommonArgs + @(
    "-DCMAKE_TOOLCHAIN_FILE=$Toolchain",
    "-DANDROID_ABI=$abi",
    "-DANDROID_PLATFORM=android-$MinSdk",
    "-DANDROID_STL=c++_shared",
    "-DLLVM_TABLEGEN=$($LlvmTblgen -replace '\\','/')",
    "-DCLANG_TABLEGEN=$($ClangTblgen -replace '\\','/')",
    "-DLLVM_HOST_TRIPLE=$triple"
  )
  & $CmakeExe @cmakeArgs
  if ($LASTEXITCODE -ne 0) { throw "DXC $abi configure failed" }

  & $NinjaExe -j $Jobs -C $abiBuild dxcompiler
  if ($LASTEXITCODE -ne 0) { throw "DXC $abi build failed" }

  New-Item -ItemType Directory -Force -Path (Split-Path $outLib -Parent) | Out-Null
  $builtSo = Join-Path $abiBuild "lib\libdxcompiler.so"
  & $Strip -o $outLib $builtSo
  if ($LASTEXITCODE -ne 0) { throw "llvm-strip failed for $abi" }

  $sizeMb = [math]::Round((Get-Item $outLib).Length / 1MB, 1)
  Write-Host "[+] Built $outLib ($sizeMb MB)"
}
