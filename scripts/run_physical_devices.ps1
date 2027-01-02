# Builds and launches the app on connected Android devices and Windows desktop.
# Usage:
#   powershell -ExecutionPolicy Bypass -File scripts/run_physical_devices.ps1
#   powershell -ExecutionPolicy Bypass -File scripts/run_physical_devices.ps1 -Target android
param(
  [ValidateSet('all', 'android', 'windows')]
  [string]$Target = 'all'
)
$ErrorActionPreference = 'Stop'

function Get-AndroidDeviceIds {
  $lines = & adb devices 2>$null | Select-Object -Skip 1
  $lines | Where-Object { $_ -match "^\S+\s+device\s*$" } | ForEach-Object { ($_ -split '\s+')[0] }
}

# Runs the selected targets and returns the process exit code (0 = success).
# Split out so scripts/run_physical_devices.test.ps1 can exercise it with
# mocked adb and flutter commands.
function Invoke-RunPhysicalDevices {
  param([string]$Target = 'all')

  if ($Target -in @('all', 'android')) {
    $devices = @(Get-AndroidDeviceIds)
    if ($devices.Count -eq 0) {
      Write-Host 'No Android device found. Skipping Android.'
    } elseif ($devices.Count -gt 1) {
      Write-Host "Multiple Android devices found: $($devices -join ', '). Connect one device and retry."
      return 1
    } else {
      $id = $devices[0]
      Write-Host "Building debug APK for Android device $id ..."
      flutter build apk --debug | Out-Host
      if ($LASTEXITCODE -ne 0) { return $LASTEXITCODE }
      Write-Host "Installing on $id ..."
      adb -s $id install -r build/app/outputs/flutter-apk/app-debug.apk | Out-Host
      if ($LASTEXITCODE -ne 0) { return $LASTEXITCODE }
      Write-Host "Launching on $id ..."
      adb -s $id shell monkey -p com.example.music -c android.intent.category.LAUNCHER 1 | Out-Host
      if ($LASTEXITCODE -ne 0) { return $LASTEXITCODE }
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
    flutter build windows --debug | Out-Host
    if ($LASTEXITCODE -ne 0) { return $LASTEXITCODE }
    Write-Host 'Launching Windows desktop app ...'
    Start-Process 'build/windows/x64/runner/Debug/music.exe'
    Write-Host 'App launched on Windows desktop.'
  }

  return 0
}

# Dot-sourcing (tests) must not run the build/launch flow.
if ($MyInvocation.InvocationName -ne '.') {
  Set-Location (Split-Path -Parent $PSScriptRoot)
  $exitCode = Invoke-RunPhysicalDevices -Target $Target
  exit $exitCode
}
