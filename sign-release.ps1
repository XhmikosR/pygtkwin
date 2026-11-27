#Requires -Version 7.4
# Prepare unsigned release artifacts for Azure Artifact Signing, then copy the
# signatures to duplicate files, verify them, and package the signed artifacts.
# The catalog format is relative to the workflow workspace, so run from there.
# Usage: ./sign-release.ps1 -Phase Prepare
#        ./sign-release.ps1 -Phase Finish

param(
    [Parameter(Mandatory)]
    [ValidateSet('Prepare', 'Finish')]
    [string]$Phase,
    [string]$InputDir = 'unsigned-artifacts',
    [string]$WorkDir = 'signing-work',
    [string]$OutputDir = 'signed-artifacts'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

function Reset-Directory([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Path | Out-Null
}

function Get-OneFile([string]$Path, [string]$Filter) {
    $files = @(Get-ChildItem -LiteralPath $Path -File -Filter $Filter -Recurse)
    if ($files.Count -ne 1) {
        throw "Expected exactly one $Filter in $Path, found $($files.Count)"
    }
    return $files[0]
}

function Get-SigningFiles([string]$Root) {
    return @(Get-ChildItem -Path $Root -Recurse -File -Include '*.exe', '*.dll', '*.pyd')
}

if ($Phase -eq 'Prepare') {
    Reset-Directory $WorkDir
    Reset-Directory $OutputDir
    $workRoot = (Resolve-Path -LiteralPath $WorkDir).Path

    $specs = @(
        [ordered]@{ Kind = 'gtk'; Name = 'x86-windows'; Source = Join-Path $InputDir 'gtk-x86-windows'; Filter = '*.7z' }
        [ordered]@{ Kind = 'gtk'; Name = 'x64-windows'; Source = Join-Path $InputDir 'gtk-x64-windows'; Filter = '*.7z' }
        [ordered]@{ Kind = 'wheel'; Name = 'win32'; Source = Join-Path $InputDir 'pygobject-win32'; Filter = '*.whl' }
        [ordered]@{ Kind = 'wheel'; Name = 'win_amd64'; Source = Join-Path $InputDir 'pygobject-win_amd64'; Filter = '*.whl' }
    )

    $items = foreach ($spec in $specs) {
        $sourceFile = Get-OneFile $spec['Source'] $spec['Filter']
        $extract = Join-Path $workRoot "$($spec['Kind'])-$($spec['Name'])"
        New-Item -ItemType Directory -Path $extract | Out-Null

        if ($spec['Kind'] -eq 'gtk') {
            & 7z x -bso0 -bsp0 -y $sourceFile.FullName "-o$extract"
        }
        else {
            & python (Join-Path $PSScriptRoot 'wheel_repack.py') unpack $sourceFile.FullName $extract
        }

        [pscustomobject]@{
            kind = $spec['Kind']
            name = $spec['Name']
            fileName = $sourceFile.Name
            extract = $extract
        }
    }

    @($items) | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath sign-state.json

    # vcpkg copies identical DLLs into many tools/ directories. Sign one copy
    # per unique content hash and copy the signed file back in Finish.
    $workspace = (Get-Location).Path
    $peFiles = @(Get-SigningFiles $workRoot)
    if ($peFiles.Count -eq 0) {
        throw "No PE files found in $workRoot"
    }

    $groups = $peFiles | Group-Object { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
    $map = [ordered]@{}
    foreach ($group in $groups) {
        $paths = @($group.Group | Sort-Object FullName | ForEach-Object {
            [System.IO.Path]::GetRelativePath($workspace, $_.FullName)
        })
        $map[$paths[0]] = @($paths | Select-Object -Skip 1)
    }

    $map | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath sign-map.json
    $catalog = foreach ($path in $map.Keys) {
        './' + ($path -replace '\\', '/')
    }
    $catalog | Set-Content -LiteralPath sign-catalog.txt
    Write-Host "Files: $($peFiles.Count), unique: $($map.Count)"
    return
}

$map = Get-Content -LiteralPath sign-map.json -Raw | ConvertFrom-Json
foreach ($property in $map.PSObject.Properties) {
    if (-not (Test-Path -LiteralPath $property.Name -PathType Leaf)) {
        throw "Signed file is missing: $($property.Name)"
    }
    foreach ($duplicate in @($property.Value)) {
        Copy-Item -LiteralPath $property.Name -Destination $duplicate -Force
    }
}

$workRoot = (Resolve-Path -LiteralPath $WorkDir).Path
$bad = @(foreach ($file in Get-SigningFiles $workRoot) {
    $signature = Get-AuthenticodeSignature -FilePath $file.FullName
    if ($signature.Status -ne 'Valid' -or $null -eq $signature.TimeStamperCertificate) {
        [pscustomobject]@{
            Path = $file.FullName
            Status = $signature.Status
            HasTimestamp = ($null -ne $signature.TimeStamperCertificate)
        }
    }
})
if ($bad.Count -gt 0) {
    $bad | ForEach-Object { Write-Warning "$($_.Status), timestamp=$($_.HasTimestamp): $($_.Path)" }
    throw 'Files without a valid, timestamped signature remain'
}

$items = @(Get-Content -LiteralPath sign-state.json -Raw | ConvertFrom-Json)
$outputRoot = (Resolve-Path -LiteralPath $OutputDir).Path
foreach ($item in $items) {
    $outputPath = Join-Path $outputRoot $item.fileName
    if (Test-Path -LiteralPath $outputPath) {
        Remove-Item -LiteralPath $outputPath -Force
    }

    if ($item.kind -eq 'gtk') {
        $tree = Join-Path $item.extract 'vcpkg_installed'
        if (-not (Test-Path -LiteralPath $tree -PathType Container)) {
            throw "GTK archive contents are missing: $tree"
        }
        Push-Location $item.extract
        try {
            & 7z a -bso0 -bsp0 -t7z -m0=LZMA2 '-mx=9' '-mmt=on' $outputPath vcpkg_installed
        }
        finally {
            Pop-Location
        }
    }
    else {
        & python (Join-Path $PSScriptRoot 'wheel_repack.py') repack $item.extract $outputPath
    }

    if (-not (Test-Path -LiteralPath $outputPath -PathType Leaf)) {
        throw "Expected output was not created: $outputPath"
    }
    $hash = (Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash.ToLower()
    Write-Host "$hash  $($item.fileName)"
}
