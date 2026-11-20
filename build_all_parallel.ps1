<#
.SYNOPSIS
    Runs all local CMake toolchain builds in parallel PowerShell background jobs.
.DESCRIPTION
    Launches MSVC (2005, 2022, 2026), MinGW, Cygwin, Ubuntu Docker, and Alpine Docker
    builds in parallel. Includes the OpenWatcom + Bento/QEMU MS-DOS matrix only when
    opted in via `-Msdos`, `$env:MSDOS_TESTING`, or `msdos_testing: true` inside
    `.github/workflows/*.yml`.
.PARAMETER Msdos
    Explicitly opt into running the MS-DOS OpenWatcom build-and-test matrix.
#>
param(
    [switch]$Msdos
)

$scriptDir = $PSScriptRoot
$scripts = @(
    "build_msvc2005.cmd",
    "build_msvc2022.cmd",
    "build_msvc2026.cmd",
    "build_mingw.cmd",
    "build_cygwin.cmd",
    "build_docker_ubuntu.cmd",
    "build_docker_alpine.cmd"
)

$optInMsdos = $Msdos.IsPresent -or ($env:MSDOS_TESTING -match '^(1|true|yes|on)$')
if (-not $optInMsdos -and (Test-Path ".github/workflows")) {
    $wfFiles = Get-ChildItem -Path ".github/workflows" -Include "*.yml", "*.yaml" -File -ErrorAction SilentlyContinue
    foreach ($wf in $wfFiles) {
        if (Select-String -Path $wf.FullName -Pattern '^\s*msdos_testing\s*:\s*true\b' -Quiet) {
            $optInMsdos = $true
            break
        }
    }
}

if ($optInMsdos) {
    $scripts += "build_dos_watcom.cmd --test"
}

$jobs = @()
$cwd = (Get-Location).Path

foreach ($script in $scripts) {
    $parts = $script -split ' ', 2
    $scriptName = $parts[0]
    $extraArgs = if ($parts.Count -gt 1) { $parts[1] } else { "" }
    $scriptPath = Join-Path $scriptDir $scriptName
    Write-Host "Starting job for $script..."
    $jobs += Start-Job -ScriptBlock {
        param($path, $argStr, $pwd)
        Set-Location $pwd
        if ($argStr) {
            & cmd.exe /c "`"$path`" $argStr"
        } else {
            & cmd.exe /c $path
        }
    } -ArgumentList $scriptPath, $extraArgs, $cwd
}

Wait-Job -Job $jobs
Receive-Job -Job $jobs
