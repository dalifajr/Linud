#Requires -Version 5.1
<#
.SYNOPSIS
    Launcher PowerShell untuk scripts/linud-api.sh (Linode StackScript & API v4 Orchestrator).
.EXAMPLE
    $env:LINODE_TOKEN = "your_token"
    .\linud-api.ps1 list
    .\linud-api.ps1 deploy --id 12345678 --mode windows --image "Windows 11 Pro" --dry-run
    .\linud-api.ps1 create --region ap-south --type g6-standard-2 --label win11
#>

$ErrorActionPreference = 'Stop'

function Resolve-GitBash {
    if ($env:LINUD_BASH_EXE -and (Test-Path -LiteralPath $env:LINUD_BASH_EXE)) {
        return $env:LINUD_BASH_EXE
    }

    $candidates = @(
        'C:\Program Files\Git\bin\bash.exe',
        'C:\Program Files\Git\usr\bin\bash.exe',
        'C:\Program Files (x86)\Git\bin\bash.exe',
        'C:\Program Files (x86)\Git\usr\bin\bash.exe'
    )

    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($gitCmd -and $gitCmd.Source) {
        $gitRoot = Split-Path (Split-Path $gitCmd.Source -Parent) -Parent
        $candidates = @(
            (Join-Path $gitRoot 'bin\bash.exe'),
            (Join-Path $gitRoot 'usr\bin\bash.exe')
        ) + $candidates
    }

    foreach ($path in $candidates) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            return $path
        }
    }

    return $null
}

$bashExe = Resolve-GitBash
if (-not $bashExe) {
    Write-Error "Git Bash tidak ditemukan. Instal Git for Windows (https://git-scm.com/download/win) atau set environment variable LINUD_BASH_EXE ke lokasi bash.exe."
    exit 1
}

$targetScript = Join-Path $PSScriptRoot 'scripts\linud-api.sh'
if (-not (Test-Path -LiteralPath $targetScript)) {
    Write-Error "Skrip tidak ditemukan: $targetScript"
    exit 1
}

$ErrorActionPreference = 'Continue'
if ($args.Count -gt 0) {
    & $bashExe $targetScript @args
} else {
    & $bashExe $targetScript
}

exit $LASTEXITCODE
