#!/usr/bin/env bash
#
# Builds dotnet/runtime at a tag, with this folder's patches applied, and lays the result out as a
# .NET root (host/, shared/Microsoft.NETCore.App/<version>, dotnet) for sbox's game/bin/dotnet.
#
# The Linux and macOS counterpart of Build-Runtime.ps1: the same steps, subset and versioning
# properties (README.md says what each is for). Unix has no long path problem, so this runs
# ./build.sh, which adds the arguments build.cmd would.
#
#   build-runtime.sh --runtime-repo <clone> --output-dir <dir> [--output-dir <dir>...]
#                    [--crossgen2-dir <dir>...] [--symbols-dir <dir>...]
#                    [--tag v11.0.1] [--patch-dir <dir>] [--configuration Release|Debug|Checked]
#                    [--arch x64|arm64] [--skip-checkout] [--skip-build] [-- <more build.sh arguments>]
#
# --crossgen2-dir lays out the build's Crossgen2 pack (tools/crossgen2 and the JITs it loads, built with
# the patches), and --symbols-dir the symbol files of the layout's binaries at their paths in the layout,
# matched by identity (runtime-symbols.py fails when a native binary has none). A platform whose build
# makes no Crossgen2 pack gets a warning and no crossgen2 folder.
#
# --skip-checkout rebuilds the tree as it is, --skip-build only lays out the last build. With
# ROOTFS_DIR set, as Microsoft's cross-build images have it, the build is a --cross build against
# that rootfs, which is what gives official Linux builds their old glibc floor.

set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

repo=
tag=v11.0.1
patch_dir=
configuration=Release
arch=
skip_checkout=0
skip_build=0
outputs=()
crossgen2_outputs=()
symbols_outputs=()
extra=()

while [ $# -gt 0 ]; do
	case "$1" in
		--runtime-repo) repo="$2"; shift 2 ;;
		--output-dir) outputs+=("$2"); shift 2 ;;
		--crossgen2-dir) crossgen2_outputs+=("$2"); shift 2 ;;
		--symbols-dir) symbols_outputs+=("$2"); shift 2 ;;
		--tag) tag="$2"; shift 2 ;;
		--patch-dir) patch_dir="$2"; shift 2 ;;
		--configuration) configuration="$2"; shift 2 ;;
		--arch) arch="$2"; shift 2 ;;
		--skip-checkout) skip_checkout=1; shift ;;
		--skip-build) skip_build=1; shift ;;
		--) shift; extra=("$@"); break ;;
		*) die "unknown argument $1" ;;
	esac
done

[ -n "$repo" ] || die "--runtime-repo is required"
[ ${#outputs[@]} -gt 0 ] || die "--output-dir is required"
case "$configuration" in Release|Debug|Checked) ;; *) die "--configuration must be Release, Debug or Checked" ;; esac

repo="$(cd "$repo" && pwd)"
if [ ! -f "$repo/build.sh" ] || [ ! -f "$repo/eng/common/build.sh" ]; then die "$repo isn't a dotnet/runtime checkout"; fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -n "$patch_dir" ] || patch_dir="$script_dir"
[ -d "$patch_dir" ] || die "No patch folder at $patch_dir"
patch_dir="$(cd "$patch_dir" && pwd)"

case "$(uname -s)" in
	Linux) os=linux ;;
	Darwin) os=osx ;;
	*) die "Linux and macOS only; Build-Runtime.ps1 builds on Windows" ;;
esac
if [ -z "$arch" ]; then
	case "$(uname -m)" in
		x86_64|amd64) arch=x64 ;;
		aarch64|arm64) arch=arm64 ;;
		*) die "Unknown machine $(uname -m); pass --arch" ;;
	esac
fi
rid="$os-$arch"

g() { git -C "$repo" "$@"; }

#
# Check out the tag and apply the patches
#
# The names start with their number, so the glob's order is the series' order in any locale
patches=()
for patch in "$patch_dir"/*.patch; do
	[ -f "$patch" ] && patches+=("$patch")
done

if [ "$skip_checkout" = 0 ]; then
	[ -z "$(g status --porcelain --untracked-files=no)" ] || die "$repo has uncommitted changes; commit or discard them first"

	g -c advice.detachedHead=false checkout --quiet --detach "refs/tags/$tag"
	echo "Checked out $tag ($(g rev-parse --short HEAD))"

	if [ ${#patches[@]} -gt 0 ]; then
		# git am records a committer; a clone without an identity would refuse. The same identity as
		# Build-Runtime.ps1, so every platform's build of a series has the same commits.
		if [ -z "$(g config user.email || true)" ]; then
			export GIT_COMMITTER_NAME='sbox runtime build'
			export GIT_COMMITTER_EMAIL='runtime-build@localhost'
		fi

		# Dated as written, so the same series gives the same commits (and the same commit in CoreLib's version)
		if ! g am --3way --keep-cr --committer-date-is-author-date "${patches[@]}"; then
			g am --abort || true
			die "A patch didn't apply to $tag; the tree is back at $tag"
		fi
	fi
	echo "Applied ${#patches[@]} patch(es) from $patch_dir"
fi

commit="$(g rev-parse HEAD)"
described="$(g describe --tags --always HEAD)"
# What the layout records as applied: the patch files, or with --skip-checkout, when none were applied here, what the tree has over the tag
series=()
if [ "$skip_checkout" = 1 ]; then
	while IFS= read -r subject; do series+=("$subject"); done < <(g log --reverse --format=%s "refs/tags/$tag..HEAD")
else
	for patch in ${patches[@]+"${patches[@]}"}; do series+=("$(basename "$patch")"); done
fi
# The tag commit's time in UTC, in the one form both Arcade and NuGet's pack read
tag_date="$(TZ=UTC g log -1 --date=format-local:%Y-%m-%dT%H:%M:%SZ --format=%cd "refs/tags/$tag^{commit}")"

#
# Build
#
# The same subset and versioning properties as Build-Runtime.ps1; build.sh adds
# FeatureDynamicCodeCompiled=true, -tl:false and -clp:ForceNoAlign itself.
build_args=(
	--subset clr+libs+packs+host
	--configuration "$configuration"
	--arch "$arch"
	/p:StabilizePackageVersion=true
	/p:DotNetUseShippingVersions=true
	"/p:DeterministicTimestamp=$tag_date"
)
build_env=
if [ -n "${ROOTFS_DIR:-}" ]; then
	build_args+=(--cross)
	build_env="ROOTFS_DIR=$ROOTFS_DIR "
fi
build_args+=(${extra[@]+"${extra[@]}"})
build_command="${build_env}./build.sh ${build_args[*]}"

if [ "$skip_build" = 0 ]; then
	command -v python3 >/dev/null || die "The build needs python3 on PATH"
	command -v cmake >/dev/null || die "The build needs cmake on PATH"

	echo "Building $described ($commit): $build_command"
	start=$(date +%s)
	# Its global.json is the one that counts, not one above the current directory
	(cd "$repo" && ./build.sh "${build_args[@]}") || die "The runtime build failed"
	elapsed=$(( $(date +%s) - start ))
	printf 'Built in %02d:%02d:%02d\n' $((elapsed / 3600)) $((elapsed % 3600 / 60)) $((elapsed % 60))
fi

#
# Lay out
#
shipping="$repo/artifacts/packages/$configuration/Shipping"
# The version right after the name leaves out dotnet-runtime-symbols-*
archive="$(ls -t "$shipping"/dotnet-runtime-[0-9]*-"$rid".tar.gz 2>/dev/null | head -n 1 || true)"
[ -n "$archive" ] || die "No dotnet-runtime-*-$rid.tar.gz under artifacts/packages/$configuration/Shipping; build first"

staging="$(mktemp -d "${TMPDIR:-/tmp}/sbox-dotnet-runtime.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
tar -xzf "$archive" -C "$staging"

frameworks=()
for framework in "$staging"/shared/Microsoft.NETCore.App/*/; do
	[ -d "$framework" ] && frameworks+=("$framework")
done
[ ${#frameworks[@]} -eq 1 ] || die "$(basename "$archive") should hold one Microsoft.NETCore.App"
version="$(basename "${frameworks[0]}")"
case "$version" in
	*-*) echo "warning: Microsoft.NETCore.App $version is a prerelease version: apps targeting a release won't roll forward to it" >&2 ;;
esac

# What made this layout, for whoever finds it in game/bin/dotnet
{
	echo "dotnet/runtime $described"
	echo "commit $commit"
	echo "tag $tag"
	if [ "$skip_checkout" = 1 ]; then
		echo "patches ${#series[@]} (the commits on the tree as built)"
	else
		echo "patches ${#series[@]}"
	fi
	for entry in ${series[@]+"${series[@]}"}; do echo "  $entry"; done
	echo "build $build_command"
	echo "archive $(basename "$archive")"
	echo "Microsoft.NETCore.App $version"
} > "$staging/sbox-runtime.txt"

items=(host shared dotnet LICENSE.txt ThirdPartyNotices.txt sbox-runtime.txt)
for target in "${outputs[@]}"; do
	# Replaced whole, so no other framework version is left beside this one; but only something that looks like a .NET root
	if [ -e "$target" ]; then
		for entry in "$target"/* "$target"/.[!.]*; do
			[ -e "$entry" ] || [ -L "$entry" ] || continue
			name="$(basename "$entry")"
			case " ${items[*]} " in
				*" $name "*) ;;
				*) die "$target has $name, which isn't part of a .NET root; not replacing it" ;;
			esac
		done
		rm -rf "$target"
	fi

	mkdir -p "$target"
	for item in "${items[@]}"; do
		if [ -e "$staging/$item" ]; then cp -pR "$staging/$item" "$target/"; fi
	done
	echo "Laid out Microsoft.NETCore.App $version in $target"
done

# The Crossgen2 pack of this build, laid out as the pack is (tools/crossgen2, a NativeAOT executable, and
# the JITs beside it), as Build-Runtime.ps1 does. The .nupkg keeps no file modes, so crossgen2 is made
# executable again.
if [ ${#crossgen2_outputs[@]} -gt 0 ]; then
	pack="$shipping/Microsoft.NETCore.App.Crossgen2.$rid.$version.nupkg"
	if [ ! -f "$pack" ]; then
		echo "warning: no $(basename "$pack") under artifacts/packages/$configuration/Shipping; no crossgen2 laid out" >&2
	else
		command -v python3 >/dev/null || die "Laying out crossgen2 needs python3 on PATH"
		pack_staging="$staging/crossgen2"
		python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$pack" "$pack_staging"
		[ -f "$pack_staging/tools/crossgen2" ] || die "$(basename "$pack") has no tools/crossgen2"
		# NuGet's own files aren't part of the pack's content
		rm -rf "$pack_staging/_rels" "$pack_staging/package" "$pack_staging/[Content_Types].xml" "$pack_staging"/*.nuspec
		chmod +x "$pack_staging/tools/crossgen2"
		{ cat "$staging/sbox-runtime.txt"; echo "crossgen2 $(basename "$pack")"; } > "$pack_staging/sbox-runtime.txt"
		for target in "${crossgen2_outputs[@]}"; do
			if [ -e "$target" ]; then
				if [ ! -f "$target/tools/crossgen2" ] && [ -n "$(ls -A "$target")" ]; then die "$target isn't a crossgen2 pack; not replacing it"; fi
				rm -rf "$target"
			fi
			mkdir -p "$target"
			cp -pR "$pack_staging"/. "$target/"
			echo "Laid out crossgen2 from $(basename "$pack") in $target"
		done
	fi
fi

# The symbol file of every binary in the layout (.dbg on Linux, .dwarf on macOS, and the managed
# assemblies' portable PDBs), found among the build's outputs by its identity, at the binary's path
if [ ${#symbols_outputs[@]} -gt 0 ]; then
	command -v python3 >/dev/null || die "Collecting symbols needs python3 on PATH"
	symbols_staging="$staging/symbols"
	layout_staging="$staging/layout"
	mkdir -p "$layout_staging"
	for item in "${items[@]}"; do
		if [ -e "$staging/$item" ]; then cp -pR "$staging/$item" "$layout_staging/"; fi
	done
	python3 -I "$script_dir/runtime-symbols.py" --layout "$layout_staging" --search "$repo/artifacts/bin" --output "$symbols_staging" \
		--require-managed System.Private.CoreLib.dll --require-managed System.Linq.dll --require-managed System.Text.Json.dll --require-managed System.IO.Compression.dll \
		|| die "The layout's binaries don't all have matching symbol files"
	for target in "${symbols_outputs[@]}"; do
		if [ -e "$target" ]; then
			for entry in "$target"/* "$target"/.[!.]*; do
				[ -e "$entry" ] || [ -L "$entry" ] || continue
				case "$(basename "$entry")" in
					host|shared|*.dbg|*.dwarf|*.pdb) ;;
					*) die "$target has $(basename "$entry"), which isn't a symbol file of the layout; not replacing it" ;;
				esac
			done
			rm -rf "$target"
		fi
		mkdir -p "$target"
		cp -pR "$symbols_staging"/. "$target/"
		echo "Laid out the layout's symbols in $target"
	done
fi
