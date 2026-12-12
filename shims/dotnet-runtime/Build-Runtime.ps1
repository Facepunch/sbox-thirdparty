<#
.SYNOPSIS
Builds dotnet/runtime at a tag, with this folder's patches applied, and lays the result out as a
.NET root (host\ and shared\Microsoft.NETCore.App\<version>) for sbox's game\bin\dotnet.

.DESCRIPTION
1. Checks out -Tag (detached) in -RuntimeRepo, which must have no uncommitted changes.
2. Applies every *.patch in -PatchDir with `git am --3way`, in file name order. None is fine.
3. Builds clr+libs+packs+host with shipping versions: the framework is 11.0.1, not
   11.0.1-servicing.*, and CoreLib's informational version carries the commit.
4. Unpacks the runtime archive the build makes (the same layout an official install has) into
   each -OutputDir, replacing what was there.
5. Optionally, from the same build: the Crossgen2 pack (tools\crossgen2.exe, a self-contained
   NativeAOT executable, and the JITs it loads, all built with the patches) into each -Crossgen2Dir,
   and the symbol files of the layout's binaries into each -SymbolsDir, at their paths in the layout
   (runtime-symbols.py; it fails when a binary has no symbol file that matches it).

Windows only. Needs Visual Studio with the C++ workload (CMake and Ninja come from it) and
Python 3, from PATH or -PythonDir.

.EXAMPLE
.\Build-Runtime.ps1 -RuntimeRepo C:\rt\base -OutputDir C:\rt\layout\stock, C:\src\sbox\game\bin\dotnet -PythonDir C:\rt\tools\python
#>
[CmdletBinding()]
param(
	# dotnet/runtime clone or worktree to check out and build in. Keep it at a short path (C:\rt\...):
	# the build has paths near 260 characters.
	[Parameter( Mandatory )][string] $RuntimeRepo,

	# Where the layout goes, e.g. a pristine copy and an sbox checkout's game\bin\dotnet. Each is replaced.
	[Parameter( Mandatory )][string[]] $OutputDir,

	[string] $Tag = 'v11.0.1',

	# The *.patch series (git format-patch) applied on top of -Tag; this script's folder by default
	[string] $PatchDir,

	[ValidateSet( 'Release', 'Debug', 'Checked' )][string] $Configuration = 'Release',

	# A folder with python.exe, put first on PATH for the build
	[string] $PythonDir,

	# Leave the tree as it is (no checkout, no patches): rebuild after editing it by hand
	[switch] $SkipCheckout,

	# Lay out what the last build made, without building
	[switch] $SkipBuild,

	# Passed to the build after the standard arguments, e.g. '/p:ClrRuntimeSubset=true'
	[string[]] $ExtraBuildArgs = @(),

	# Where the Crossgen2 pack goes (tools\ with crossgen2.exe and its JITs), each replaced; none by default
	[string[]] $Crossgen2Dir = @(),

	# Where the layout's symbol files go, at the layout's paths, each replaced; none by default
	[string[]] $SymbolsDir = @()
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

function Invoke-Git
{
	& git -C $RuntimeRepo @args
	if ( $LASTEXITCODE -ne 0 ) { throw "git $($args -join ' ') failed ($LASTEXITCODE)" }
}

$RuntimeRepo = (Resolve-Path $RuntimeRepo).Path
if ( -not (Test-Path (Join-Path $RuntimeRepo 'eng\common\build.ps1')) ) { throw "$RuntimeRepo isn't a dotnet/runtime checkout" }

# Windows PowerShell leaves $PSScriptRoot empty in parameter defaults
if ( -not $PatchDir ) { $PatchDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if ( -not (Test-Path $PatchDir -PathType Container) ) { throw "No patch folder at $PatchDir" }
$PatchDir = (Resolve-Path $PatchDir).Path

#
# Check out the tag and apply the patches
#
# The series: the .patch files directly in -PatchDir, in ordinal order of their names, as the workflow's
# version hash takes them; one below it would be left out, so it's an error
$nested = @( Get-ChildItem -Path $PatchDir -Directory | ForEach-Object { Get-ChildItem -Path $_.FullName -Recurse -File -Filter *.patch } | Where-Object Extension -eq '.patch' )
if ( $nested.Count -gt 0 ) { throw "$($nested[0].FullName) is below $PatchDir, where it isn't part of the series" }
$patchNames = [string[]]@( Get-ChildItem -Path $PatchDir -Filter *.patch -File | Where-Object Extension -eq '.patch' | ForEach-Object Name )
[Array]::Sort( $patchNames, [StringComparer]::Ordinal )
$patches = @( $patchNames | ForEach-Object { Get-Item -LiteralPath (Join-Path $PatchDir $_) } )
if ( -not $SkipCheckout )
{
	if ( Invoke-Git status --porcelain --untracked-files=no ) { throw "$RuntimeRepo has uncommitted changes; commit or discard them first" }

	Invoke-Git -c advice.detachedHead=false checkout --quiet --detach "refs/tags/$Tag"
	Write-Host "Checked out $Tag ($(Invoke-Git rev-parse --short HEAD))"

	if ( $patches.Count -gt 0 )
	{
		# git am records a committer; a clone without an identity would refuse
		if ( -not (& git -C $RuntimeRepo config user.email) )
		{
			$env:GIT_COMMITTER_NAME = 'sbox runtime build'
			$env:GIT_COMMITTER_EMAIL = 'runtime-build@localhost'
		}

		# Dated as written, so the same series gives the same commits (and the same commit in CoreLib's version)
		& git -C $RuntimeRepo am --3way --keep-cr --committer-date-is-author-date @($patches.FullName)
		if ( $LASTEXITCODE -ne 0 )
		{
			& git -C $RuntimeRepo am --abort
			throw "A patch didn't apply to $Tag; the tree is back at $Tag"
		}
	}
	Write-Host "Applied $($patches.Count) patch(es) from $PatchDir"
}

$commit = Invoke-Git rev-parse HEAD
$described = Invoke-Git describe --tags --always HEAD
# What the layout records as applied: the patch files, or with -SkipCheckout, when none were applied here, what the tree has over the tag
$series = if ( $SkipCheckout ) { @( Invoke-Git log --reverse --format=%s "refs/tags/$Tag..HEAD" ) } else { @( $patches | ForEach-Object Name ) }
# The tag commit's time in UTC, in the one form both Arcade and NuGet's pack read
$tagDate = ([DateTimeOffset]::FromUnixTimeSeconds( [long](Invoke-Git log -1 --format=%ct "refs/tags/$Tag^{commit}") )).UtcDateTime.ToString( "yyyy-MM-ddTHH:mm:ssZ", [Globalization.CultureInfo]::InvariantCulture )

#
# Build
#
# eng\build.ps1 (what build.cmd runs) refuses to start unless Windows long paths are enabled. It only
# turns its switches into these arguments for eng\common\build.ps1, so call that directly. The tree
# being at a short path is what keeps the build's own paths short enough.
#
# Versioning, all through Arcade's properties:
#  - StabilizePackageVersion: the framework is 11.0.1, not 11.0.1-servicing.*
#  - DotNetUseShippingVersions: real file versions rather than a dev build's 42.42.42.42424, and the
#    commit in AssemblyInformationalVersion (11.0.1+<sha>), which sbox logs at startup
#  - DeterministicTimestamp: the date those versions are made from (and the packages' timestamps), the
#    tag's rather than today's
$buildProperties = @(
	'/p:TargetArchitecture=x64',
	'/p:Subset=clr+libs+packs+host',
	'/p:StabilizePackageVersion=true',
	'/p:DotNetUseShippingVersions=true',
	"/p:DeterministicTimestamp=$tagDate",
	'/p:FeatureDynamicCodeCompiled=true',
	'/tl:false', '/clp:ForceNoAlign'
) + $ExtraBuildArgs
$buildCommand = "eng\common\build.ps1 -restore -build -configuration $Configuration $($buildProperties -join ' ')"

if ( $PythonDir ) { $env:PATH = "$PythonDir;$(Join-Path $PythonDir 'Scripts');$env:PATH" }

if ( -not $SkipBuild )
{
	& python -c "import sys; assert sys.version_info >= (3, 8)" 2>$null
	if ( $LASTEXITCODE -ne 0 ) { throw "The build needs Python 3 on PATH (the Microsoft Store alias doesn't count); pass -PythonDir" }

	# CMake and Ninja from Visual Studio, if nothing else provides them
	if ( -not (Get-Command cmake.exe -ErrorAction SilentlyContinue) )
	{
		$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
		$vs = & $vswhere -latest -prerelease -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
		$cmake = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake'
		if ( -not $vs -or -not (Test-Path "$cmake\CMake\bin\cmake.exe") ) { throw "No cmake.exe on PATH or in Visual Studio" }
		$env:PATH = "$cmake\CMake\bin;$cmake\Ninja;$env:PATH"
	}

	# Set by eng\build.ps1 as well: the build references a targeting pack it's still adding to
	$env:DOTNETSDK_ALLOW_TARGETING_PACK_CACHING = '0'

	# The installer targets run wix.exe from its own folder by bare name, which cmd won't find with this set
	Remove-Item Env:NoDefaultCurrentDirectoryInExePath -ErrorAction SilentlyContinue

	Write-Host "Building $described ($commit): $buildCommand"
	$clock = [Diagnostics.Stopwatch]::StartNew()
	Push-Location $RuntimeRepo
	try
	{
		# Its global.json is the one that counts, not one above the current directory
		& (Join-Path $RuntimeRepo 'eng\common\build.ps1') -restore -build -configuration $Configuration @buildProperties
		if ( $LASTEXITCODE -ne 0 ) { throw "The runtime build failed ($LASTEXITCODE)" }
	}
	finally { Pop-Location }
	Write-Host "Built in $($clock.Elapsed.ToString('hh\:mm\:ss'))"
}

#
# Lay out
#
$archive = @( Get-ChildItem (Join-Path $RuntimeRepo "artifacts\packages\$Configuration\Shipping") -Filter 'dotnet-runtime-*-win-x64.zip' -File -ErrorAction SilentlyContinue |
	Where-Object Name -NotMatch 'symbols' | Sort-Object LastWriteTime -Descending )
if ( $archive.Count -eq 0 ) { throw "No dotnet-runtime-*-win-x64.zip under artifacts\packages\$Configuration\Shipping; build first" }
$archive = $archive[0]

$staging = Join-Path ([IO.Path]::GetTempPath()) "sbox-dotnet-runtime-$([Guid]::NewGuid().ToString('N'))"
Expand-Archive -Path $archive.FullName -DestinationPath $staging
try
{
	$framework = @( Get-ChildItem (Join-Path $staging 'shared\Microsoft.NETCore.App') -Directory )
	if ( $framework.Count -ne 1 ) { throw "$($archive.Name) should hold one Microsoft.NETCore.App" }
	$version = $framework[0].Name
	if ( $version -match '-' ) { Write-Warning "Microsoft.NETCore.App $version is a prerelease version: apps targeting a release won't roll forward to it" }

	# What made this layout, for whoever finds it in game\bin\dotnet
	@(
		"dotnet/runtime $described"
		"commit $commit"
		"tag $Tag"
		"patches $($series.Count)$(if ( $SkipCheckout ) { ' (the commits on the tree as built)' })"
		$series | ForEach-Object { "  $_" }
		"build $buildCommand"
		"archive $($archive.Name)"
		"Microsoft.NETCore.App $version"
	) | Set-Content -Encoding utf8 (Join-Path $staging 'sbox-runtime.txt')

	foreach ( $target in $OutputDir )
	{
		# Replaced whole, so no other framework version is left beside this one; but only something that looks like a .NET root
		if ( Test-Path $target )
		{
			$unexpected = @( Get-ChildItem $target -Force | Where-Object { $_.Name -notin 'host', 'shared', 'dotnet.exe', 'LICENSE.txt', 'ThirdPartyNotices.txt', 'sbox-runtime.txt' } )
			if ( $unexpected.Count -gt 0 ) { throw "$target has $($unexpected[0].Name), which isn't part of a .NET root; not replacing it" }
			Remove-Item $target -Recurse -Force
		}

		New-Item -ItemType Directory -Path $target -Force | Out-Null
		foreach ( $item in 'host', 'shared', 'dotnet.exe', 'LICENSE.txt', 'ThirdPartyNotices.txt', 'sbox-runtime.txt' )
		{
			if ( Test-Path (Join-Path $staging $item) ) { Copy-Item (Join-Path $staging $item) -Destination $target -Recurse }
		}
		Write-Host "Laid out Microsoft.NETCore.App $version in $target"
	}

	# The Crossgen2 pack of this build: tools\crossgen2.exe is NativeAOT-compiled, so it runs without a .NET
	# runtime, and loads the JITs beside it (clrjit_win_x64_x64.dll for windows-x64 output), built from the
	# same patched tree as the runtime's clrjit.dll. Laid out as the pack is, so the SDK's PublishReadyToRun
	# can also be pointed at it (ResolvedCrossgen2Pack's PackageDirectory).
	if ( $Crossgen2Dir.Count -gt 0 )
	{
		$pack = @( Get-ChildItem (Join-Path $RuntimeRepo "artifacts\packages\$Configuration\Shipping") -Filter "Microsoft.NETCore.App.Crossgen2.win-x64.$version.nupkg" -File -ErrorAction SilentlyContinue )
		if ( $pack.Count -ne 1 ) { throw "No Microsoft.NETCore.App.Crossgen2.win-x64.$version.nupkg under artifacts\packages\$Configuration\Shipping" }

		Add-Type -AssemblyName System.IO.Compression.FileSystem
		$packStaging = "$staging-crossgen2"
		[IO.Compression.ZipFile]::ExtractToDirectory( $pack[0].FullName, $packStaging )
		try
		{
			if ( -not (Test-Path (Join-Path $packStaging 'tools\crossgen2.exe')) ) { throw "$($pack[0].Name) has no tools\crossgen2.exe" }
			# NuGet's own files aren't part of the pack's content
			Get-ChildItem $packStaging -Force | Where-Object { $_.Name -in '_rels', 'package', '[Content_Types].xml' -or $_.Extension -eq '.nuspec' } | Remove-Item -Recurse -Force
			(Get-Content (Join-Path $staging 'sbox-runtime.txt')) + "crossgen2 $($pack[0].Name)" | Set-Content -Encoding utf8 (Join-Path $packStaging 'sbox-runtime.txt')

			foreach ( $target in $Crossgen2Dir )
			{
				if ( Test-Path $target )
				{
					if ( -not (Test-Path (Join-Path $target 'tools\crossgen2.exe')) -and @( Get-ChildItem $target -Force ).Count -gt 0 ) { throw "$target isn't a crossgen2 pack; not replacing it" }
					Remove-Item $target -Recurse -Force
				}
				New-Item -ItemType Directory -Path $target -Force | Out-Null
				Get-ChildItem $packStaging -Force | Copy-Item -Destination $target -Recurse
				Write-Host "Laid out crossgen2 from $($pack[0].Name) in $target"
			}
		}
		finally
		{
			Remove-Item $packStaging -Recurse -Force -ErrorAction SilentlyContinue
		}
	}

	# The symbol file of every binary in the layout, found among the build's outputs by its identity
	# (the PDB's GUID and age; a managed assembly's portable PDB ID), at the binary's path. The DiaSymReader
	# library comes prebuilt from a package, without a PDB this build made.
	if ( $SymbolsDir.Count -gt 0 )
	{
		& python -c "import sys; assert sys.version_info >= (3, 8)" 2>$null
		if ( $LASTEXITCODE -ne 0 ) { throw "Collecting symbols needs Python 3 on PATH; pass -PythonDir" }

		$symbolsStaging = "$staging-symbols"
		& python -I (Join-Path $PSScriptRoot 'runtime-symbols.py') --layout $staging --search (Join-Path $RuntimeRepo 'artifacts\bin') --output $symbolsStaging `
			--prebuilt Microsoft.DiaSymReader.Native.amd64.dll --require-managed System.Private.CoreLib.dll --require-managed System.Linq.dll --require-managed System.Text.Json.dll --require-managed System.IO.Compression.dll
		if ( $LASTEXITCODE -ne 0 ) { Remove-Item $symbolsStaging -Recurse -Force -ErrorAction SilentlyContinue; throw "The layout's binaries don't all have matching symbol files" }
		try
		{
			foreach ( $target in $SymbolsDir )
			{
				if ( Test-Path $target )
				{
					$unexpected = @( Get-ChildItem $target -Force | Where-Object { $_.Name -notin 'host', 'shared' -and $_.Extension -ne '.pdb' } )
					if ( $unexpected.Count -gt 0 ) { throw "$target has $($unexpected[0].Name), which isn't a symbol file of the layout; not replacing it" }
					Remove-Item $target -Recurse -Force
				}
				New-Item -ItemType Directory -Path $target -Force | Out-Null
				Get-ChildItem $symbolsStaging -Force | Copy-Item -Destination $target -Recurse
				Write-Host "Laid out the layout's symbols in $target"
			}
		}
		finally
		{
			Remove-Item $symbolsStaging -Recurse -Force -ErrorAction SilentlyContinue
		}
	}
}
finally
{
	Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
}
