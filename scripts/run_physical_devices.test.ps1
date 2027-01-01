# Self-check for scripts/run_physical_devices.ps1 with mocked adb/flutter.
# Run:
#   powershell -ExecutionPolicy Bypass -File scripts/run_physical_devices.test.ps1
$ErrorActionPreference = 'Stop'

$script:adbCalls = @()
$script:flutterCalls = @()
$script:monkeyExit = 0
$script:flutterExit = 0

function adb {
  $CommandArgs = $args
  $script:adbCalls += , ($CommandArgs -join ' ')
  if ($CommandArgs -contains 'devices') {
    'List of devices attached'
    "emulator-5554`tdevice"
    $global:LASTEXITCODE = 0
    return
  }
  if ($CommandArgs -contains 'monkey') {
    $global:LASTEXITCODE = $script:monkeyExit
    return
  }
  $global:LASTEXITCODE = 0
}

function flutter {
  $script:flutterCalls += , ($args -join ' ')
  $global:LASTEXITCODE = $script:flutterExit
}

. "$PSScriptRoot/run_physical_devices.ps1"

function Assert-Equal($actual, $expected, $message) {
  if ($actual -ne $expected) {
    throw "FAIL: $message (expected '$expected', got '$actual')"
  }
}

function Assert-True($condition, $message) {
  if (-not $condition) { throw "FAIL: $message" }
}

function Run-Android {
  $output = Invoke-RunPhysicalDevices -Target android 6>&1
  $code = $output | Where-Object { $_ -is [int] } | Select-Object -Last 1
  $text = ($output | ForEach-Object { $_.ToString() }) -join "`n"
  return [pscustomobject]@{ Code = $code; Text = $text }
}

# Success: build, install, and launch all succeed.
$run = Run-Android
Assert-Equal $run.Code 0 'success exit code'
Assert-True ($run.Text -match 'App launched on Android device emulator-5554') 'success message'
Assert-True ($script:adbCalls -match ' install ') 'install called'
Assert-True ($script:adbCalls -match 'monkey') 'launch called'

# Failure: a failed launch must return its exit code and not report success.
$script:monkeyExit = 7
$run = Run-Android
Assert-Equal $run.Code 7 'launch failure exit code'
Assert-True (-not ($run.Text -match 'App launched')) 'no success message after failed launch'

# Failure: a failed build stops before install and launch.
$script:monkeyExit = 0
$script:flutterExit = 3
$script:adbCalls = @()
$run = Run-Android
Assert-Equal $run.Code 3 'build failure exit code'
Assert-True (-not ($script:adbCalls -match ' install ')) 'install skipped after build failure'

Write-Host 'run_physical_devices self-check passed.'
