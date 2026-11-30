#Requires -Version 7.4
# Prepare unsigned release artifacts for Azure Artifact Signing, then copy the
# signatures to duplicate files, verify them, and package the signed artifacts.
# The catalog format is relative to the workflow workspace, so run from there.
# Usage: ./scripts/sign-release.ps1 -Phase Prepare
#        ./scripts/sign-release.ps1 -Phase Finish

param(
    [Parameter(Mandatory)]
    [ValidateSet('Prepare', 'Finish')]
    [string]$Phase,
    [string]$InputDir = 'unsigned-artifacts',
    [string]$WorkDir = 'signing-work',
    [string]$OutputDir = 'signed-artifacts',
    [string]$TestDir = 'signing-test'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$ExpectedSignerSubject = 'CN=Andrew Ziem, O=Andrew Ziem, L=Colorado Springs, S=co, C=US'
$ExpectedSignerIssuerRegex = '^CN=Microsoft ID Verified CS (AOC|EOC) CA [0-9]+,O=Microsoft Corporation,C=US$'
$ExpectedArtifactSigningProfileEku = '1.3.6.1.4.1.311.97.243976204.983822444.188245890.155243390'
$ManifestFile = 'sign-files.txt'

function Reset-Directory([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Path | Out-Null
}

function Get-TreeFiles([string]$Root) {
    return @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force)
}

function Get-SigningFiles([string]$Root) {
    return @(Get-TreeFiles $Root | Where-Object { $_.Extension -in '.exe', '.dll', '.pyd' })
}

function Get-WorkspacePaths($Files) {
    $workspace = (Get-Location).Path
    return @($Files |
        ForEach-Object { [System.IO.Path]::GetRelativePath($workspace, $_.FullName) } |
        Sort-Object)
}

function ConvertTo-NormalizedDistinguishedName([string]$Name) {
    return ($Name -replace '\s*,\s*', ',').Trim()
}

function Get-EnhancedKeyUsageOids($Certificate) {
    $oids = [System.Collections.Generic.List[string]]::new()
    foreach ($extension in $Certificate.Extensions) {
        if ($extension.Oid.Value -ne '2.5.29.37') {
            continue
        }
        $ekuExtension = [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($extension, $extension.Critical)
        foreach ($oid in $ekuExtension.EnhancedKeyUsages) {
            $oids.Add($oid.Value)
        }
    }
    return $oids.ToArray()
}

function Get-SignerCertificateErrors($Certificate) {
    $errors = @()
    $subject = ConvertTo-NormalizedDistinguishedName $Certificate.Subject
    $expectedSubject = ConvertTo-NormalizedDistinguishedName $ExpectedSignerSubject
    if ($subject -ne $expectedSubject) {
        $errors += "unexpected signer subject: $subject"
    }

    $issuer = ConvertTo-NormalizedDistinguishedName $Certificate.Issuer
    if ($issuer -notmatch $ExpectedSignerIssuerRegex) {
        $errors += "unexpected signer issuer: $issuer"
    }

    $ekus = @(Get-EnhancedKeyUsageOids $Certificate)
    if ($ekus -notcontains $ExpectedArtifactSigningProfileEku) {
        $errors += "unexpected Artifact Signing profile EKU: $($ekus -join ',')"
    }
    return $errors
}

# Run the packaged archive's own Python, so a signed binary that no longer
# loads or a broken archive fails the release instead of shipping.
function Test-SignedArchive([string]$Archive, [string]$TestRoot) {
    Reset-Directory $TestRoot
    $root = (Resolve-Path -LiteralPath $TestRoot).Path
    & 7z x -bso0 -bsp0 -y $Archive "-o$root"

    $triplets = @(Get-ChildItem -LiteralPath (Join-Path $root 'vcpkg_installed') -Directory)
    if ($triplets.Count -ne 1) {
        throw "Expected one triplet directory in $Archive, found $($triplets.Count)"
    }
    $python = Join-Path $triplets[0].FullName 'tools\python3\python.exe'
    if (-not (Test-Path -LiteralPath $python -PathType Leaf)) {
        throw "python.exe is missing from $Archive"
    }

    & $python -V
    & $python (Join-Path $PSScriptRoot 'test_python.py')
}

if ($Phase -eq 'Prepare') {
    if (-not (Test-Path -LiteralPath $InputDir -PathType Container)) {
        throw "Unsigned artifacts are missing: $InputDir"
    }

    Reset-Directory $WorkDir
    Reset-Directory $OutputDir
    $workRoot = (Resolve-Path -LiteralPath $WorkDir).Path

    # The build matrix decides what there is to sign, so take every downloaded
    # artifact rather than a list that has to track the matrix
    $downloaded = Get-TreeFiles $InputDir
    $sources = @($downloaded | Where-Object { $_.Extension -in '.7z', '.whl' } | Sort-Object FullName)
    if ($sources.Count -ne $downloaded.Count) {
        $unexpected = @($downloaded | Where-Object { $_.Extension -notin '.7z', '.whl' })
        throw "Unexpected files in ${InputDir}: $(($unexpected | ForEach-Object Name) -join ', ')"
    }

    $items = foreach ($source in $sources) {
        $extract = Join-Path $workRoot $source.BaseName
        if (Test-Path -LiteralPath $extract) {
            throw "Duplicate artifact name: $($source.Name)"
        }
        New-Item -ItemType Directory -Path $extract | Out-Null

        if ($source.Extension -eq '.7z') {
            $kind = 'gtk'
            & 7z x -bso0 -bsp0 -y $source.FullName "-o$extract"
        }
        else {
            $kind = 'wheel'
            & python (Join-Path $PSScriptRoot 'wheel_repack.py') unpack $source.FullName $extract
        }

        [pscustomobject]@{
            kind = $kind
            fileName = $source.Name
            extract = $extract
        }
    }

    # One wheel per GTK archive, so a renamed or missing artifact cannot ship a
    # partial release
    $archives = @($items | Where-Object { $_.kind -eq 'gtk' }).Count
    $wheels = @($items | Where-Object { $_.kind -eq 'wheel' }).Count
    if ($archives -lt 1 -or $archives -ne $wheels) {
        throw "Expected a wheel per GTK archive, found $archives archives and $wheels wheels"
    }

    @($items) | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath sign-state.json

    # Signing rewrites these files in place and adds none, so Finish can tell
    # anything else that wrote into the tree from the signatures
    Get-WorkspacePaths (Get-TreeFiles $workRoot) | Set-Content -LiteralPath $ManifestFile

    # vcpkg copies identical DLLs into many tools/ directories. Sign one copy
    # per unique content hash and copy the signed file back in Finish.
    $peFiles = @(Get-SigningFiles $workRoot)
    if ($peFiles.Count -eq 0) {
        throw "No PE files found in $workRoot"
    }

    $groups = $peFiles | Group-Object { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
    $map = [ordered]@{}
    foreach ($group in $groups) {
        # @() because a one-file group returns a bare string
        $paths = @(Get-WorkspacePaths $group.Group)
        $map[$paths[0]] = @($paths | Select-Object -Skip 1)
    }

    $map | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath sign-map.json
    $catalog = foreach ($path in $map.Keys) {
        './' + ($path -replace '\\', '/')
    }
    $catalog | Set-Content -LiteralPath sign-catalog.txt
    Write-Host "Artifacts: $($items.Count), files: $($peFiles.Count), unique: $($map.Count)"
    return
}

$workRoot = (Resolve-Path -LiteralPath $WorkDir).Path
$expectedPaths = @(Get-Content -LiteralPath $ManifestFile)
$changed = @(Compare-Object -ReferenceObject $expectedPaths -DifferenceObject (Get-WorkspacePaths (Get-TreeFiles $workRoot)))
if ($changed.Count -gt 0) {
    $changed | ForEach-Object {
        $label = if ($_.SideIndicator -eq '=>') { 'added' } else { 'missing' }
        Write-Warning "${label}: $($_.InputObject)"
    }
    throw 'The files to package changed while signing'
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

$bad = @(foreach ($file in Get-SigningFiles $workRoot) {
    $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
    $certificateErrors = @()
    if ($null -eq $signature.SignerCertificate) {
        $certificateErrors += 'missing signer certificate'
    }
    else {
        $certificateErrors = @(Get-SignerCertificateErrors $signature.SignerCertificate)
    }

    if ($signature.Status -ne 'Valid' -or $null -eq $signature.TimeStamperCertificate -or $certificateErrors.Count -gt 0) {
        [pscustomobject]@{
            Path = $file.FullName
            Status = $signature.Status
            HasTimestamp = ($null -ne $signature.TimeStamperCertificate)
            ValidationErrors = ($certificateErrors -join '; ')
        }
    }
})
if ($bad.Count -gt 0) {
    $bad | ForEach-Object { Write-Warning "$($_.Status), timestamp=$($_.HasTimestamp), errors=$($_.ValidationErrors): $($_.Path)" }
    throw 'Files without a valid, timestamped signature from the expected certificate profile remain'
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
        # Repacking validates the wheel's own RECORD hashes
        & python (Join-Path $PSScriptRoot 'wheel_repack.py') repack $item.extract $outputPath
    }

    if (-not (Test-Path -LiteralPath $outputPath -PathType Leaf)) {
        throw "Expected output was not created: $outputPath"
    }
    if ($item.kind -eq 'gtk') {
        Test-SignedArchive $outputPath $TestDir
    }
    $hash = (Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash.ToLower()
    Write-Host "$hash  $($item.fileName)"
}

if (Test-Path -LiteralPath $TestDir) {
    Remove-Item -LiteralPath $TestDir -Recurse -Force
}
