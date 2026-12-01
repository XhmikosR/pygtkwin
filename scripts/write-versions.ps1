#Requires -Version 7.4
# Write the versions of the main components as a Markdown table, for the
# release notes and the job summary. Run it after build-vcpkg.ps1.
# Usage: ./scripts/write-versions.ps1 -Triplet x64-windows -Out versions.md

param(
    [Parameter(Mandatory)]
    [string]$Triplet,
    [Parameter(Mandatory)]
    [string]$Out
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$repoRoot = Split-Path -Parent $PSScriptRoot

# The version of a pip requirement, without any marker or line continuation
function Get-PinnedVersion {
    param(
        [Parameter(Mandatory)]
        [string]$File,
        [Parameter(Mandatory)]
        [string]$Package
    )

    $path = Join-Path $repoRoot $File
    $pins = Get-Content -LiteralPath $path -Raw
    $pin = [regex]::Match($pins, "(?mi)^$([regex]::Escape($Package))==([^\s\\;]+)")
    if (-not $pin.Success) {
        throw "No $Package pin in $File"
    }
    $pin.Groups[1].Value
}

$installed = & (Join-Path $repoRoot 'vcpkg/vcpkg') list --x-json | ConvertFrom-Json -AsHashtable
if (-not $installed) {
    throw 'vcpkg list returned no packages'
}

# Port: built by vcpkg. Pin: a pip requirement, so the version PyGObject was
# built and tested against rather than one shipped in the archive.
# OpenSSL, SQLite and Expat are only installed while the python3 port keeps its
# extensions feature, which a staticcrt triplet drops.
$components = [ordered]@{
    Python                  = @{ Port = 'python3' }
    OpenSSL                 = @{ Port = 'openssl' }
    SQLite                  = @{ Port = 'sqlite3' }
    Expat                   = @{ Port = 'expat' }
    GTK                     = @{ Port = 'gtk3' }
    PyGObject               = @{ Pin = 'requirements-pygobject.txt'; Package = 'pygobject' }
    pycairo                 = @{ Pin = 'requirements.txt'; Package = 'pycairo' }
    GLib                    = @{ Port = 'glib' }
    'GObject Introspection' = @{ Port = 'gobject-introspection' }
    Cairo                   = @{ Port = 'cairo' }
    Pango                   = @{ Port = 'pango' }
    Fontconfig              = @{ Port = 'fontconfig' }
    HarfBuzz                = @{ Port = 'harfbuzz' }
    FreeType                = @{ Port = 'freetype' }
    'gdk-pixbuf'            = @{ Port = 'gdk-pixbuf' }
    librsvg                 = @{ Port = 'librsvg' }
    libxml2                 = @{ Port = 'libxml2' }
}

# Every row at once, so one failed run names all of them
$rows = [ordered]@{}
$problems = @()
foreach ($name in $components.Keys) {
    $component = $components[$name]
    if ($component.Pin) {
        $rows[$name] = Get-PinnedVersion -File $component.Pin -Package $component.Package
        continue
    }

    $port = $component.Port
    $package = $installed["${port}:$Triplet"]
    if (-not $package) {
        $problems += "${port} is not installed for $Triplet"
    }
    elseif (-not $package.version) {
        $problems += "${port}:$Triplet has no version"
    }
    else {
        $rows[$name] = $package.version
    }
}
if ($problems) {
    throw "Cannot write $Out`n$($problems -join "`n")"
}

$lines = @(
    '## Versions'
    ''
    '| Component | Version |'
    '| --- | --- |'
)
foreach ($name in $rows.Keys) {
    $lines += "| $name | $($rows[$name]) |"
}
Set-Content -LiteralPath $Out -Value $lines -Encoding utf8NoBOM
