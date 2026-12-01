#Requires -Version 7.4
# Run the packaged build's own Python: the interpreter checks, the versions and
# the HTTPS smoke test. Run it after package-build.ps1; needs the pygtkwin-env
# variables. pip is not installed.
# Usage: ./scripts/test-build.ps1

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$bin = Join-Path $env:VCPKG_DIR 'bin'

& $env:PYTHON -V
& $env:PYTHON (Join-Path $PSScriptRoot 'test_python.py')
& $env:PYTHON (Join-Path $PSScriptRoot 'show_versions.py') "--dll-directory=$bin"

# Second DLL search path for the TLS test, next to its --dll-directory
$env:PATH = "$bin;$env:PATH"
& $env:PYTHON (Join-Path $PSScriptRoot 'test_https.py') "--dll-directory=$bin"
