# Builds the web app with the Firebase web config baked in as --dart-define.
# Usage:
#   $env:FIREBASE_WEB_API_KEY="..."; $env:FIREBASE_WEB_APP_ID="...";
#   $env:FIREBASE_WEB_MESSAGING_SENDER_ID="..."; $env:FIREBASE_WEB_PROJECT_ID="...";
#   powershell -ExecutionPolicy Bypass -File scripts/build_web.ps1
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)

$required = @(
  'FIREBASE_WEB_API_KEY',
  'FIREBASE_WEB_APP_ID',
  'FIREBASE_WEB_MESSAGING_SENDER_ID',
  'FIREBASE_WEB_PROJECT_ID'
)
$missing = $required | Where-Object { -not (Get-Item "env:$_" -ErrorAction SilentlyContinue) }
if ($missing) {
  throw "Missing environment variables: $($missing -join ', ')"
}

flutter build web --release --no-web-resources-cdn `
  "--dart-define=FIREBASE_WEB_API_KEY=$env:FIREBASE_WEB_API_KEY" `
  "--dart-define=FIREBASE_WEB_APP_ID=$env:FIREBASE_WEB_APP_ID" `
  "--dart-define=FIREBASE_WEB_MESSAGING_SENDER_ID=$env:FIREBASE_WEB_MESSAGING_SENDER_ID" `
  "--dart-define=FIREBASE_WEB_PROJECT_ID=$env:FIREBASE_WEB_PROJECT_ID"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
