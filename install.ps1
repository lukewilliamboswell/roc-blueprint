<#
.SYNOPSIS
User-level installer for Blueprint on Windows (PowerShell 5.1 and PowerShell 7+).

.DESCRIPTION
First-time install (latest stable release):
  irm https://lukewilliamboswell.github.io/roc-blueprint/install.ps1 | iex

Pin a release version:
  $env:BLUEPRINT_VERSION = '0.15.0'; irm https://lukewilliamboswell.github.io/roc-blueprint/install.ps1 | iex

Switch installed versions offline:
  blueprint-install -Use 0.14.0
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$Use = '',
    [switch]$List,
    [string]$InstallDir = '',
    [string]$BinDir = '',
    [switch]$NoModifyPath,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

function Show-Usage {
    @'
Install or switch Blueprint releases on Windows without Nix or Roc.

Usage:
  install.ps1 [OPTIONS]
  blueprint-install [OPTIONS]

Options:
  -Version <TAG>        Install and activate release TAG (default: latest stable)
  -Use <TAG>            Switch to an already-installed release TAG (offline)
  -List                 List installed versions and mark the active one
  -InstallDir <DIR>     Version storage directory (default: %LOCALAPPDATA%\Programs\blueprint)
  -BinDir <DIR>         Optional custom bin directory (copies blueprint.exe instead of using a junction)
  -NoModifyPath         Do not add the active Blueprint directory to your user PATH
  -Help                 Show this help message

Environment variables:
  BLUEPRINT_VERSION         Default value for -Version
  BLUEPRINT_USE             Default value for -Use
  BLUEPRINT_INSTALL_DIR     Default value for -InstallDir
  BLUEPRINT_BIN_DIR         Default value for -BinDir
  BLUEPRINT_NO_MODIFY_PATH  Set to 1 to skip updating user PATH
'@
}

function Fail([string]$Message) {
    throw "blueprint-install: $Message"
}

function Assert-ValidVersion([string]$Tag) {
    if ([string]::IsNullOrWhiteSpace($Tag) -or $Tag -match '\.\.' -or $Tag -match '[/\\]') {
        Fail "invalid release version: $Tag"
    }
    if ($Tag -notmatch '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$') {
        Fail "invalid release version: $Tag (expected X.Y.Z or X.Y.Z-rc.1)"
    }
}

function Test-LoopbackHttp([string]$Url) {
    return ($Url -match '^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/|$)')
}

function Assert-AllowedUrl([string]$Url) {
    if ($Url.StartsWith('https://')) {
        return
    }
    if ($Url.StartsWith('http://') -and (Test-LoopbackHttp $Url)) {
        return
    }
    Fail "refusing non-HTTPS URL: $Url"
}

function Enable-Tls12 {
    try {
        $protocols = [Net.SecurityProtocolType]::Tls12
        try {
            $protocols = $protocols -bor [Net.SecurityProtocolType]::Tls13
        } catch {
            # Tls13 may not exist on older .NET Framework runtimes.
        }
        [Net.ServicePointManager]::SecurityProtocol = $protocols
    } catch {
        # Best effort on modern .NET where OS defaults already enforce TLS 1.2+.
    }
}

function Get-WindowsSystem {
    $arch = ''
    try {
        $arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    } catch {
        $arch = ''
    }
    if ([string]::IsNullOrEmpty($arch)) {
        $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    }
    switch ($arch.ToUpperInvariant()) {
        'AMD64' { return 'x86_64-windows' }
        'X64'   { return 'x86_64-windows' }
        default { Fail "unsupported Windows architecture '$arch'; Blueprint releases binaries for x86_64-windows" }
    }
}

function Resolve-LatestVersion([string]$ReleasesUrl) {
    $latestUrl = "$($ReleasesUrl.TrimEnd('/'))/latest"
    Assert-AllowedUrl $latestUrl
    Enable-Tls12

    $current = $latestUrl
    for ($hop = 0; $hop -lt 6; $hop++) {
        Assert-AllowedUrl $current
        $request = [System.Net.HttpWebRequest]::Create($current)
        $request.Method = 'GET'
        $request.AllowAutoRedirect = $false
        $request.UserAgent = 'roc-blueprint-installer'
        $response = $null
        try {
            $response = $request.GetResponse()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $response = $_.Exception.Response
            } else {
                Fail "could not resolve latest release from ${latestUrl}: $($_.Exception.Message)"
            }
        }
        try {
            $status = [int]$response.StatusCode
            if ($status -in 301, 302, 303, 307, 308) {
                $location = $response.Headers['Location']
                if ([string]::IsNullOrEmpty($location)) {
                    Fail "redirect from $current had no Location header"
                }
                $nextUri = New-Object System.Uri((New-Object System.Uri($current)), $location)
                $current = $nextUri.AbsoluteUri
                if ($current -match '/tag/([^/?#]+)$') {
                    $tag = $Matches[1]
                    Assert-ValidVersion $tag
                    return $tag
                }
                continue
            }
            if ($status -ge 200 -and $status -lt 300) {
                $finalUrl = $response.ResponseUri.AbsoluteUri
                if ($finalUrl -match '/tag/([^/?#]+)$') {
                    $tag = $Matches[1]
                    Assert-ValidVersion $tag
                    return $tag
                }
                Fail "could not determine latest release tag from $finalUrl"
            }
            Fail "could not resolve latest release from ${latestUrl}: HTTP $status"
        } finally {
            if ($response) {
                $response.Dispose()
            }
        }
    }
    Fail "too many redirects resolving latest release from $latestUrl"
}

function Download-File([string]$Url, [string]$Destination) {
    Assert-AllowedUrl $Url
    Enable-Tls12
    $current = $Url
    for ($hop = 0; $hop -lt 6; $hop++) {
        Assert-AllowedUrl $current
        $request = [System.Net.HttpWebRequest]::Create($current)
        $request.Method = 'GET'
        $request.AllowAutoRedirect = $false
        $request.UserAgent = 'roc-blueprint-installer'
        $response = $null
        try {
            $response = $request.GetResponse()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $response = $_.Exception.Response
            } else {
                Fail "could not download ${Url}: $($_.Exception.Message)"
            }
        }
        try {
            $status = [int]$response.StatusCode
            if ($status -in 301, 302, 303, 307, 308) {
                $location = $response.Headers['Location']
                if ([string]::IsNullOrEmpty($location)) {
                    Fail "redirect from $current had no Location header"
                }
                $nextUri = New-Object System.Uri((New-Object System.Uri($current)), $location)
                $current = $nextUri.AbsoluteUri
                continue
            }
            if ($status -lt 200 -or $status -ge 300) {
                Fail "could not download ${Url}: HTTP $status"
            }
            $stream = $response.GetResponseStream()
            $fileStream = [System.IO.File]::Create($Destination)
            try {
                $stream.CopyTo($fileStream)
            } finally {
                $fileStream.Dispose()
                $stream.Dispose()
            }
            return
        } finally {
            if ($response) {
                $response.Dispose()
            }
        }
    }
    Fail "too many redirects downloading $Url"
}

function Get-FileSha256([string]$PathToHash) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($PathToHash)
    try {
        $hashBytes = $sha.ComputeHash($stream)
        return ([System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant())
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Lookup-Checksum([string]$SumsPath, [string]$AssetName) {
    foreach ($rawLine in [System.IO.File]::ReadAllLines($SumsPath)) {
        $line = $rawLine.TrimEnd("`r")
        if ($line.Length -gt 66 -and $line.Substring(64, 2) -eq '  ') {
            $digest = $line.Substring(0, 64)
            $name = $line.Substring(66)
            if ($name -eq $AssetName -and $digest -match '^[0-9a-f]{64}$') {
                return $digest
            }
        }
    }
    return ''
}

function Write-WrapperScripts([string]$TargetDir, [string]$InstallerPath) {
    $escaped = $InstallerPath.Replace("'", "''")
    $ps1Wrapper = @"
& '$escaped' @args
if (`$LASTEXITCODE) { exit `$LASTEXITCODE }
"@
    $cmdWrapper = @"
@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$InstallerPath" %*
exit /b %ERRORLEVEL%
"@
    [System.IO.File]::WriteAllText((Join-Path $TargetDir 'blueprint-install.ps1'), $ps1Wrapper, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $TargetDir 'blueprint-install.cmd'), $cmdWrapper, (New-Object System.Text.UTF8Encoding($false)))
}

function Remove-JunctionOnly([string]$PathToRemove) {
    if (Test-Path -LiteralPath $PathToRemove) {
        $item = Get-Item -LiteralPath $PathToRemove -Force
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            [System.IO.Directory]::Delete($PathToRemove, $false)
        } else {
            Fail "refusing to overwrite non-junction directory $PathToRemove"
        }
    }
}

function Switch-Junction([string]$LinkPath, [string]$TargetDir) {
    $parent = Split-Path -Parent $LinkPath
    $tmpLink = Join-Path $parent (".current-tmp-$PID-$([Guid]::NewGuid().ToString('N').Substring(0, 8))")
    $oldLink = Join-Path $parent (".current-old-$PID-$([Guid]::NewGuid().ToString('N').Substring(0, 8))")

    $created = $false
    try {
        New-Item -ItemType Junction -Path $tmpLink -Value $TargetDir -ErrorAction Stop | Out-Null
        $created = $true
    } catch {
        if (Test-Path -LiteralPath $tmpLink) {
            Remove-JunctionOnly $tmpLink
        }
        return $false
    }

    if (-not $created) {
        return $false
    }

    $movedOld = $false
    try {
        if (Test-Path -LiteralPath $LinkPath) {
            $existing = Get-Item -LiteralPath $LinkPath -Force
            if (-not ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                Remove-JunctionOnly $tmpLink
                return $false
            }
            [System.IO.Directory]::Move($LinkPath, $oldLink)
            $movedOld = $true
        }
        [System.IO.Directory]::Move($tmpLink, $LinkPath)
        if ($movedOld) {
            Remove-JunctionOnly $oldLink
        }
        return $true
    } catch {
        if ($movedOld -and -not (Test-Path -LiteralPath $LinkPath) -and (Test-Path -LiteralPath $oldLink)) {
            try { [System.IO.Directory]::Move($oldLink, $LinkPath) } catch {}
        }
        if (Test-Path -LiteralPath $tmpLink) {
            try { Remove-JunctionOnly $tmpLink } catch {}
        }
        Fail "could not update active directory junction ${LinkPath}: $($_.Exception.Message)"
    }
}

function Stage-CopyBinary([string]$SourceExe, [string]$DestDir) {
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    $destExe = Join-Path $DestDir 'blueprint.exe'
    $tmpExe = Join-Path $DestDir (".blueprint.exe.tmp-$PID-$([Guid]::NewGuid().ToString('N').Substring(0, 8))")
    try {
        Copy-Item -LiteralPath $SourceExe -Destination $tmpExe -Force
        Move-Item -LiteralPath $tmpExe -Destination $destExe -Force
    } catch {
        if (Test-Path -LiteralPath $tmpExe) {
            Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
        }
        Fail "could not place blueprint.exe in ${DestDir}: $($_.Exception.Message)"
    }
}

function Get-ActiveVersion([string]$RootDir) {
    $marker = Join-Path $RootDir 'active-version'
    if (Test-Path -LiteralPath $marker) {
        return ([System.IO.File]::ReadAllText($marker)).Trim()
    }
    return ''
}

function Activate-Version([string]$RootDir, [string]$CustomBinDir, [string]$Tag) {
    Assert-ValidVersion $Tag
    $versionDir = Join-Path (Join-Path $RootDir 'versions') $Tag
    $binary = Join-Path $versionDir 'blueprint.exe'
    if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) {
        Fail "blueprint $Tag is not installed under $versionDir"
    }
    $savedInstaller = Join-Path $RootDir 'install.ps1'

    $activeDir = ''
    if (-not [string]::IsNullOrEmpty($CustomBinDir)) {
        Stage-CopyBinary $binary $CustomBinDir
        if (Test-Path -LiteralPath $savedInstaller -PathType Leaf) {
            Write-WrapperScripts $CustomBinDir $savedInstaller
        }
        $activeDir = $CustomBinDir
    } else {
        if (Test-Path -LiteralPath $savedInstaller -PathType Leaf) {
            Write-WrapperScripts $versionDir $savedInstaller
        }
        $currentLink = Join-Path $RootDir 'current'
        if (Switch-Junction $currentLink $versionDir) {
            $activeDir = $currentLink
        } else {
            $fallbackBin = Join-Path $RootDir 'bin'
            Stage-CopyBinary $binary $fallbackBin
            if (Test-Path -LiteralPath $savedInstaller -PathType Leaf) {
                Write-WrapperScripts $fallbackBin $savedInstaller
            }
            $activeDir = $fallbackBin
        }
    }

    $markerTmp = Join-Path $RootDir ".active-version.tmp-$PID"
    [System.IO.File]::WriteAllText($markerTmp, "$Tag`n", (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $markerTmp -Destination (Join-Path $RootDir 'active-version') -Force

    [Console]::Out.WriteLine("Activated blueprint $Tag ($activeDir\blueprint.exe)")
    return $activeDir
}

function Save-Installer([string]$RootDir, [string]$ReleasesUrl, [string]$SiteInstallerUrl, [string]$Tag) {
    New-Item -ItemType Directory -Force -Path $RootDir | Out-Null
    $dest = Join-Path $RootDir 'install.ps1'
    $saved = $false
    if (-not [string]::IsNullOrEmpty($PSCommandPath) -and (Test-Path -LiteralPath $PSCommandPath -PathType Leaf)) {
        $srcFull = [System.IO.Path]::GetFullPath($PSCommandPath)
        $destFull = [System.IO.Path]::GetFullPath($dest)
        if ($srcFull.Equals($destFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            $saved = $true
        } else {
            $tmp = Join-Path $RootDir ".install.ps1.tmp-$PID"
            Copy-Item -LiteralPath $PSCommandPath -Destination $tmp -Force
            Move-Item -LiteralPath $tmp -Destination $dest -Force
            $saved = $true
        }
    }
    if (-not $saved) {
        $tmp = Join-Path $RootDir ".install.ps1.tmp-$PID"
        $releaseScript = "$($ReleasesUrl.TrimEnd('/'))/download/$Tag/install.ps1"
        try {
            Download-File $releaseScript $tmp
            Move-Item -LiteralPath $tmp -Destination $dest -Force
            $saved = $true
        } catch {
            if (Test-Path -LiteralPath $tmp) {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
            try {
                Download-File $SiteInstallerUrl $tmp
                Move-Item -LiteralPath $tmp -Destination $dest -Force
                $saved = $true
            } catch {
                if (Test-Path -LiteralPath $tmp) {
                    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    return $saved
}

function Ensure-UserPath([string]$Directory, [bool]$SkipModify) {
    $normalized = $Directory.TrimEnd('\')
    $sessionEntries = @()
    if ($env:Path) {
        $sessionEntries = $env:Path -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }
    $inSession = $false
    foreach ($entry in $sessionEntries) {
        if ($entry.TrimEnd('\').Equals($normalized, [System.StringComparison]::OrdinalIgnoreCase)) {
            $inSession = $true
            break
        }
    }

    if ($SkipModify) {
        if (-not $inSession) {
            Write-Output ""
            Write-Output "Add $Directory to your PATH to run blueprint directly."
        }
        return
    }

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $userEntries = @()
    if ($userPath) {
        $userEntries = $userPath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }
    $inUser = $false
    foreach ($entry in $userEntries) {
        if ($entry.TrimEnd('\').Equals($normalized, [System.StringComparison]::OrdinalIgnoreCase)) {
            $inUser = $true
            break
        }
    }
    if (-not $inUser) {
        $newUserPath = if ($userEntries.Count -gt 0) { ($userEntries + $Directory) -join ';' } else { $Directory }
        [Environment]::SetEnvironmentVariable('Path', $newUserPath, 'User')
        Write-Output "Added $Directory to your user PATH (new terminals will pick it up automatically)."
    }
    if (-not $inSession) {
        $env:Path = if ($env:Path) { "$Directory;$env:Path" } else { $Directory }
    }
}

function Show-InstalledVersions([string]$RootDir) {
    $versionsDir = Join-Path $RootDir 'versions'
    if (-not (Test-Path -LiteralPath $versionsDir -PathType Container)) {
        Write-Output "No versions installed in $RootDir"
        return
    }
    $current = Get-ActiveVersion $RootDir
    $entries = Get-ChildItem -LiteralPath $versionsDir -Directory | Sort-Object Name
    $found = $false
    foreach ($dir in $entries) {
        if (Test-Path -LiteralPath (Join-Path $dir.FullName 'blueprint.exe') -PathType Leaf) {
            $found = $true
            if ($dir.Name -eq $current) {
                Write-Output "* $($dir.Name) (active)"
            } else {
                Write-Output "  $($dir.Name)"
            }
        }
    }
    if (-not $found) {
        Write-Output "No versions installed in $RootDir"
    }
}

try {
    if ($Help) {
        Show-Usage
        return
    }

    $releasesUrl = if ($env:BLUEPRINT_RELEASES_URL) { $env:BLUEPRINT_RELEASES_URL } else { 'https://github.com/lukewilliamboswell/roc-blueprint/releases' }
    $siteInstallerUrl = if ($env:BLUEPRINT_INSTALLER_URL) { $env:BLUEPRINT_INSTALLER_URL } else { 'https://lukewilliamboswell.github.io/roc-blueprint/install.ps1' }

    if ([string]::IsNullOrEmpty($InstallDir)) {
        if ($env:BLUEPRINT_INSTALL_DIR) {
            $InstallDir = $env:BLUEPRINT_INSTALL_DIR
        } elseif ($env:LOCALAPPDATA) {
            $InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\blueprint'
        } else {
            Fail 'LOCALAPPDATA is unset; specify -InstallDir or BLUEPRINT_INSTALL_DIR'
        }
    }
    if ([string]::IsNullOrEmpty($BinDir) -and $env:BLUEPRINT_BIN_DIR) {
        $BinDir = $env:BLUEPRINT_BIN_DIR
    }
    $skipModifyPath = $NoModifyPath.IsPresent -or ($env:BLUEPRINT_NO_MODIFY_PATH -eq '1')

    if ($List) {
        Show-InstalledVersions $InstallDir
        return
    }

    if ([string]::IsNullOrEmpty($Use) -and [string]::IsNullOrEmpty($Version) -and $env:BLUEPRINT_USE) {
        $Use = $env:BLUEPRINT_USE
    }
    if (-not [string]::IsNullOrEmpty($Use)) {
        $activeDir = Activate-Version $InstallDir $BinDir $Use
        Ensure-UserPath $activeDir $skipModifyPath
        return
    }

    if ([string]::IsNullOrEmpty($Version) -and $env:BLUEPRINT_VERSION) {
        $Version = $env:BLUEPRINT_VERSION
    }
    if ([string]::IsNullOrEmpty($Version)) {
        $Version = Resolve-LatestVersion $releasesUrl
    } else {
        Assert-ValidVersion $Version
    }

    $system = Get-WindowsSystem
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    $tmpDir = Join-Path $InstallDir (".tmp-$([Guid]::NewGuid().ToString('N'))")
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

    try {
        $sumsUrl = "$($releasesUrl.TrimEnd('/'))/download/$Version/blueprint.sha256"
        $sumsFile = Join-Path $tmpDir 'blueprint.sha256'
        Write-Output "Downloading checksums for blueprint $Version..."
        Download-File $sumsUrl $sumsFile

        $versionedAsset = "blueprint-$system-$Version.exe"
        $legacyAsset = "blueprint-$system.exe"
        $assetName = ''
        $expectedSha = Lookup-Checksum $sumsFile $versionedAsset
        if (-not [string]::IsNullOrEmpty($expectedSha)) {
            $assetName = $versionedAsset
        } else {
            $expectedSha = Lookup-Checksum $sumsFile $legacyAsset
            if (-not [string]::IsNullOrEmpty($expectedSha)) {
                $assetName = $legacyAsset
            }
        }
        if ([string]::IsNullOrEmpty($assetName)) {
            Fail "release $Version has no checksum entry for $versionedAsset or $legacyAsset in blueprint.sha256"
        }

        $assetUrl = "$($releasesUrl.TrimEnd('/'))/download/$Version/$assetName"
        $stagedBin = Join-Path $tmpDir $assetName
        Write-Output "Downloading $assetName..."
        Download-File $assetUrl $stagedBin

        $actualSha = Get-FileSha256 $stagedBin
        if ($actualSha -ne $expectedSha) {
            Fail "SHA-256 mismatch for ${assetName}: expected $expectedSha, got $actualSha (active version left unchanged)"
        }
        Write-Output "Verified SHA-256 ($actualSha)"

        $versionDir = Join-Path (Join-Path $InstallDir 'versions') $Version
        New-Item -ItemType Directory -Force -Path $versionDir | Out-Null
        Move-Item -LiteralPath $stagedBin -Destination (Join-Path $versionDir 'blueprint.exe') -Force
    } finally {
        if (Test-Path -LiteralPath $tmpDir) {
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $null = Save-Installer $InstallDir $releasesUrl $siteInstallerUrl $Version
    $activeDir = Activate-Version $InstallDir $BinDir $Version
    Ensure-UserPath $activeDir $skipModifyPath
    [Console]::Out.WriteLine('Switch installed versions offline with: blueprint-install -Use <version>')
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    if (-not [string]::IsNullOrEmpty($PSCommandPath)) {
        exit 1
    }
    throw
}
