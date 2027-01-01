# Builds and launches the app on connected Android devices and Windows desktop.
# Usage:
#   powershell -ExecutionPolicy Bypass -File scripts/run_physical_devices.ps1
#   powershell -ExecutionPolicy Bypass -File scripts/run_physical_devices.ps1 -Target android
param(
  [ValidateSet('all', 'android', 'windows')]
  [string]$Target = 'all'
)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)

function Get-AndroidDeviceIds {
  $lines = & adb devices 2>$null | Select-Object -Skip 1
  $lines | Where-Object { $_ -match "^\S+\s+device\s*$" } | ForEach-Object { ($_ -split '\s+')[0] }
}

if ($Target -in @('all', 'android')) {
  $devices = @(Get-AndroidDeviceIds)
  if ($devices.Count -eq 0) {
    Write-Host 'No Android device found. Skipping Android.'
  } elseif ($devices.Count -gt 1) {
    Write-Host "Multiple Android devices found: $($devices -join ', '). Connect one device and retry."
    exit 1
  } else {
    $id = $devices[0]
    Write-Host "Building debug APK for Android device $id ..."
    flutter build apk --debug
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    Write-Host "Installing on $id ..."
    adb -s $id install -r build/app/outputs/flutter-apk/app-debug.apk
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    Write-Host "Launching on $id ..."
    adb -s $id shell monkey -p com.example.music -c android.intent.category.LAUNCHER 1 | Out-Null
    Write-Host "App launched on Android device $id."
  }
}

if ($Target -in @('all', 'windows')) {
  $running = Get-Process music -ErrorAction SilentlyContinue
  if ($running) {
    Write-Host 'Closing the running Pulse Studio window so the build can replace it ...'
    $running | Stop-Process
    Start-Sleep -Seconds 2
  }
  Write-Host 'Building Windows desktop app ...'
  flutter build windows --debug
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
  Write-Host 'Launching Windows desktop app ...'
  Start-Process 'build/windows/x64/runner/Debug/music.exe'
  Write-Host 'App launched on Windows desktop.'
}
