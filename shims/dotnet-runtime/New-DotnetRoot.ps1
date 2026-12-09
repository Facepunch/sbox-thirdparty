<#
.SYNOPSIS
Makes a private .NET root: a copy of an SDK install with a layout from Build-Runtime.ps1 in place of
its Microsoft.NETCore.App and host.

.DESCRIPTION
sbox's tests run on the runtime of the dotnet that runs `dotnet test`, and so does anything they start
through DOTNET_HOST_PATH or DOTNET_ROOT. Put this root first on PATH and in DOTNET_ROOT (with
DOTNET_MULTILEVEL_LOOKUP=0) to run SboxBuild's `test` on the built runtime. The SDK itself runs on it
too: the root has no other Microsoft.NETCore.App to fall back to. Its other shared frameworks
(ASP.NET Core, Windows Desktop) stay, and roll forward onto the built one.

.EXAMPLE
.\New-DotnetRoot.ps1 -SdkRoot C:\tools\dotnet -Layout C:\rt\layout\stock -OutputDir C:\rt\dotnet-stock
#>
[CmdletBinding()]
param(
	# An SDK install (has sdk\ and dotnet.exe) whose major version matches the layout's
	[Parameter( Mandatory )][string] $SdkRoot,

	# A layout made by Build-Runtime.ps1
	[Parameter( Mandatory )][string] $Layout,

	# Replaced whole
	[Parameter( Mandatory )][string] $OutputDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$SdkRoot = (Resolve-Path $SdkRoot).Path
$Layout = (Resolve-Path $Layout).Path
if ( -not (Test-Path (Join-Path $SdkRoot 'sdk')) ) { throw "$SdkRoot has no sdk folder" }
$framework = @( Get-ChildItem (Join-Path $Layout 'shared\Microsoft.NETCore.App') -Directory )
if ( $framework.Count -ne 1 -or -not (Test-Path (Join-Path $Layout 'host\fxr')) ) { throw "$Layout isn't a layout from Build-Runtime.ps1" }

if ( Test-Path $OutputDir )
{
	if ( -not (Test-Path (Join-Path $OutputDir 'sdk')) ) { throw "$OutputDir isn't a .NET root; not replacing it" }
	Remove-Item $OutputDir -Recurse -Force
}

# robocopy rather than Copy-Item: an SDK is tens of thousands of files
& robocopy $SdkRoot $OutputDir /E /NFL /NDL /NJH /NJS /NP /MT:16 | Out-Null
if ( $LASTEXITCODE -ge 8 ) { throw "Copying $SdkRoot failed (robocopy $LASTEXITCODE)" }

Remove-Item (Join-Path $OutputDir 'shared\Microsoft.NETCore.App'), (Join-Path $OutputDir 'host') -Recurse -Force
Copy-Item (Join-Path $Layout 'host') -Destination $OutputDir -Recurse
New-Item -ItemType Directory (Join-Path $OutputDir 'shared\Microsoft.NETCore.App') | Out-Null
Copy-Item $framework[0].FullName -Destination (Join-Path $OutputDir 'shared\Microsoft.NETCore.App') -Recurse
foreach ( $file in 'dotnet.exe', 'sbox-runtime.txt' )
{
	if ( Test-Path (Join-Path $Layout $file) ) { Copy-Item (Join-Path $Layout $file) -Destination $OutputDir -Force }
}

Write-Host "Made $OutputDir from $SdkRoot with Microsoft.NETCore.App $($framework[0].Name) from $Layout"
