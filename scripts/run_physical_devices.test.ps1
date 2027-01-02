# Self-check for scripts/run_physical_devices.ps1 with mocked adb/flutter.
# Run:
#   powershell -ExecutionPolicy Bypass -File scripts/run_physical_devices.test.ps1
$ErrorActionPreference = 'Stop'

$script:adbCalls = @()
$script:flutterCalls = @()
$script:startExit = 0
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
  if ($CommandArgs -contains 'start') {
    'Starting: Intent { cmp=com.example.music/.MainActivity }'
    'Status: ok'
    $global:LASTEXITCODE = $script:startExit
    return
  }
  'Success'
  $global:LASTEXITCODE = 0
}

function flutter {
  $script:flutterCalls += , ($args -join ' ')
  'Running Gradle task assembleDebug...'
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
  $text = ($output | ForEach-Object { $_.ToString() }) -join "`n"
  $success = @($output | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
  return [pscustomobject]@{ Text = $text; Success = $success }
}

function Assert-ExitCode($run, $expected, $message) {
  Assert-Equal @($run.Success).Count 1 "$message (success stream count)"
  Assert-True ($run.Success[0] -is [int]) "$message (return value is int)"
  Assert-Equal $run.Success[0] $expected "$message (exit code)"
}

# Success: build, install, and launch all succeed.
$run = Run-Android
Assert-ExitCode $run 0 'success'
Assert-True ($run.Text -match 'App launched on Android device emulator-5554') 'success message'
Assert-True ($script:adbCalls -match ' install ') 'install called'
Assert-True ($script:adbCalls -match 'am start --user 0 -W -n com\.example\.music/\.MainActivity') 'am start called'

# Failure: a failed launch must return its exit code and not report success.
$script:startExit = 7
$run = Run-Android
Assert-ExitCode $run 7 'launch failure'
Assert-True (-not ($run.Text -match 'App launched')) 'no success message after failed launch'

# Failure: a failed build stops before install and launch.
$script:startExit = 0
$script:flutterExit = 3
$script:adbCalls = @()
$run = Run-Android
Assert-ExitCode $run 3 'build failure'
Assert-True (-not ($script:adbCalls -match ' install ')) 'install skipped after build failure'

Write-Host 'run_physical_devices self-check passed.'
