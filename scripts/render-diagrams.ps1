#Requires -Version 7.0
<#
.SYNOPSIS
    Regenerates docs/az-gcp-interconnect.svg and -dark.svg from the drawio source.

.DESCRIPTION
    Not a lab-lifecycle script, so it deliberately sits outside the NN-verb.ps1 numbering
    and has no bash twin - it needs the draw.io desktop app.

    Two things about this export are non-obvious:

    1. Icons referenced as img/lib/azure2/... live inside draw.io's app.asar, and the CLI
       writes them out as file:///C:/Users/<you>/AppData/... references that render as
       broken images for everyone else and leak a local path. The drawio source avoids
       this by embedding the official Azure icons as data URIs; the Google Cloud icons are
       built-in vector stencils (mxgraph.gcp2.*). This script fails if a file:/// href
       ever reappears.
    2. There is no --background flag (passing one makes draw.io treat the colour as an
       input file), so the background is written into the root <svg style> afterwards.

.EXAMPLE
    pwsh scripts/render-diagrams.ps1
#>
[CmdletBinding()]
param(
    # Path to the draw.io desktop executable.
    [string]$DrawioPath = "$env:LOCALAPPDATA\Programs\draw.io\draw.io.exe"
)

$ErrorActionPreference = 'Stop'

$repoRoot = (git rev-parse --show-toplevel).Trim()
$source   = Join-Path $repoRoot 'docs\az-gcp-interconnect.drawio'

$targets = @(
    [pscustomobject]@{ Theme = 'light'; File = 'docs/az-gcp-interconnect.svg';      Background = '#ffffff' }
    [pscustomobject]@{ Theme = 'dark';  File = 'docs/az-gcp-interconnect-dark.svg'; Background = '#0d1117' }
)

if (-not (Test-Path $DrawioPath)) { throw "draw.io not found at '$DrawioPath'. Install it or pass -DrawioPath." }
if (-not (Test-Path $source))     { throw "Diagram source not found at '$source'." }

foreach ($t in $targets) {
    $outPath = Join-Path $repoRoot ($t.File -replace '/', '\')
    $tmp     = Join-Path ([System.IO.Path]::GetTempPath()) "mcilab-$($t.Theme)-$PID.svg"

    Write-Host "==> exporting $($t.Theme) theme" -ForegroundColor Cyan
    & $DrawioPath --export --format svg --svg-theme $t.Theme --border 12 --scale 1 `
        --output $tmp $source | Out-Null
    if (-not (Test-Path $tmp)) { throw "draw.io produced no output for the $($t.Theme) theme." }

    $svg = [System.IO.File]::ReadAllText($tmp)
    Remove-Item $tmp -ErrorAction SilentlyContinue

    $leaked = [regex]::Matches($svg, 'xlink:href="file:///[^"]*"').Count
    if ($leaked -gt 0) {
        throw "$($t.File) would contain $leaked local file:/// reference(s). Embed the icon as a data URI in the drawio source instead of an img/lib path."
    }

    $bg  = $t.Background
    $svg = [regex]::Replace($svg, '(<svg[^>]*?style=")([^"]*)(")', {
        param($m)
        $style = [regex]::Replace($m.Groups[2].Value, 'background(-color)?:\s*[^;]+;', '').Trim()
        "$($m.Groups[1].Value)$style background: $bg; background-color: $bg;$($m.Groups[3].Value)"
    }, 1)

    # draw.io salts gradient/clip-path ids with a fresh token per export; pin it so an
    # unchanged diagram produces an unchanged file.
    $salt = [regex]::Match($svg, 'id="drawio-svg-(.{20})-')
    if ($salt.Success) {
        $svg = $svg.Replace("drawio-svg-$($salt.Groups[1].Value)", 'drawio-svg-mcilab')
    }

    [System.IO.File]::WriteAllText($outPath, $svg)
    Write-Host ("    {0}  {1:N0} bytes" -f $t.File, $svg.Length) -ForegroundColor Green
}

Write-Host "`nDone. Both SVGs regenerated - review them before committing." -ForegroundColor Green
