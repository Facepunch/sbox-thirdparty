# dotnet-runtime

A from-source build of [dotnet/runtime](https://github.com/dotnet/runtime) at tag `v11.0.1`,
with the patch series in this folder applied, laid out as a .NET root for sbox's
`game/bin/dotnet`. The `dotnet-runtime` workflow builds it for win64, linuxsteamrt64 and osxarm64
and publishes it as a release (see [Releases](#releases)); the scripts here build it locally.

The patches are `*.patch` files from `git format-patch`, applied in file name order with
`git am --3way`. Without them the build is stock 11.0.1.

| Patches | What they do |
|---------|--------------|
| 0001–0003 | `StringBuilder` stays memory-safe when calls on one instance race, so sbox gives packages the real type |
| 0004 | Calls racing on one `Decoder` or `Encoder` take their fallback bounds from the conversion that called them, so they stay in their buffers; packages get the real codecs, `StreamReader` and `BinaryReader` |
| 0005 | `Enumerable.Concat` and `SelectMany` never hand an array rented from `ArrayPool<T>.Shared` to a collection's `CopyTo`: collections that aren't an array or a `List<T>` are enumerated |
| 0006–0007 | A host marks an `AssemblyLoadContext` sandboxed before anything loads into it, and the VM knows at JIT time whether the IL it compiles is sandboxed. sbox marks its package contexts |
| 0008 | Sandboxed code gets a separate pool from `ArrayPool<T>.Shared`, which shares no array with trusted code |
| 0009–0011 | A sandboxed class declared as deriving from `Stream` gets an internal bridge class as its parent, so framework callers never hand it their own buffers or streams. A sandboxed subclass of a framework stream that overrides a buffer-taking member is refused at load |
| 0012–0014 | IL the VM generates as a sandboxed method's body counts as sandboxed. Sandboxed code can't use `UnsafeAccessor`, P/Invoke, unmanaged `calli` or COM |
| 0015–0016, 0020 | A `JsonDocument` holds arrays the GC owns, and a JSON converter that can be sandboxed code never gets a pooled or cached writer |
| 0017–0019 | `DeflateStream` keeps its buffer and zlib state until its last operation ends, and neither zlib nor the inflater keeps reading a caller's buffer after the call |
| 0021–0023 | JIT: CSE, redundant branch elimination and strength reduction never take a bounds check, a length, an element address, a type check or a null check from a different load of a field than the object being accessed, and a load of a field, static or array element is never assumed to return what the same thread last stored there |
| 0024 | The stream override refusal of 0009–0011 also covers a class that derives from a sandboxed class without being in a sandboxed module itself, which is what a script class is |
| 0025 | JIT: a loop cloned for `a[i][j]` indexes the one load of `a[i]` whose length its conditions tested, and isn't cloned for that access when the loop could change `a[i]` |
| 0026 | `OfType<T>().Select(f).Last()` runs the selector only on the element whose type it tested, when another thread changes the source array |
| 0027–0029 | The garbage collector is [Satori](https://github.com/VSadov/Satori) (its `main` at `b3f6bacda9`) instead of the stock one: the collector, its edits to CoreCLR, and its edits to NativeAOT, which the build compiles and sbox doesn't run. `DOTNET_GCName` and `DOTNET_GCPath` are ignored and no standalone GC is built |
| 0030 | Each Satori setting also has a runtime config name, `System.GC.Satori.<Name>`, so a host sets it where it sets the stock collector's, and `GC.GetConfigurationVariables()` lists it |
| 0031–0033 | Satori reports what sbox's tools read: an allocation tick for every object of 100 KB or more, generation sizes in `GC.GetGCMemoryInfo`, and the last collection's heap size without waiting for the next collection |
| 0034 | `ToFrozenSet` over a `HashSet<int>` that holds fewer items than its `Count` says, because another thread raced it, gives zeros for the missing ones rather than an earlier renter's data |
| 0035–0046 | .NET 11 JIT, loader and crossgen2 backports. Each patch names the upstream change. 0041 keeps only the bounds assertion changes. |
| 0047 | Check the length of formatted negative integers before writing |
| 0048 | Use the general JSON constructor converter for output parameters |
| 0049 | Require satellite cultures to be single path components |
| 0050 | Probe large reflection argument buffers on Linux x64 |

A runtime has one collector, chosen when it's built: with 0027–0033 it's Satori, and nothing
at run time switches back. For the stock collector, build from a folder holding every patch but
0027–0033 (`-PatchDir`). sbox's launchers set both collectors' settings and each reads only its own.

## Building

Needs Visual Studio with the C++ workload (CMake and Ninja come from it), Python 3, and a
dotnet/runtime clone at a short path such as `C:\rt\runtime`. The build has paths close to 260
characters and Windows long paths may be off. Its global.json SDK is fetched into the clone's
`.dotnet`.

```powershell
.\Build-Runtime.ps1 -RuntimeRepo C:\rt\runtime -OutputDir C:\src\sbox\game\bin\dotnet -PythonDir C:\tools\python
```

This checks out the tag, applies the patches, builds `clr+libs+packs+host` in Release, and
replaces each `-OutputDir` with `host\`, `shared\Microsoft.NETCore.App\11.0.1\`, `dotnet.exe` and
the licenses from the runtime archive the build makes. The clone must have no uncommitted changes.
`-SkipCheckout` rebuilds the tree as it is, `-SkipBuild` only lays out the last build.
`sbox-runtime.txt` in the layout records the commit, the patches and the build arguments.

The script runs `eng\common\build.ps1` itself rather than `build.cmd`, because `build.cmd`
refuses to start unless Windows long paths are enabled. It passes the arguments `build.cmd`
would, plus three versioning properties:

- `StabilizePackageVersion=true`. Without it the framework is `11.0.1-servicing.*`, a
  prerelease, which an app targeting 11.0.0 won't roll forward to while a release is beside it.
- `DotNetUseShippingVersions=true`. Without it the binaries get a dev build's file version
  (42.42.42.42424) and CoreLib's informational version has no commit (`11.0.1-dev`). With it
  that's `11.0.1-dev.<date>.1+<commit>`, which sbox logs at startup to show which runtime it got.
- `DeterministicTimestamp`, the tag's commit time, which those versions are made from.

It doesn't pass `OfficialBuildId`, which would also turn on steps meant for Microsoft's
official builds.

On Linux and macOS, `build-runtime.sh` does the same with `./build.sh`. With `ROOTFS_DIR` set,
as Microsoft's cross-build images have it, it builds with `--cross` against that rootfs.

```sh
./build-runtime.sh --runtime-repo ~/rt/runtime --output-dir ~/sbox/game/bin/dotnet
```

## Releases

`.github/workflows/dotnet-runtime.yml` builds each platform, checks the layout and runs `smoke/`
on it (a small app that allocates and collects, and fails unless it got the layout's runtime, the
collector is Satori, CoreLib carries the tree's commit and the VM has `MarkSandboxed`) before it
publishes anything:

```sh
gh workflow run dotnet-runtime.yml -f lib_version=v11.0.1                    # all platforms
gh workflow run dotnet-runtime.yml -f platform=linuxsteamrt64 -f publish=false
```

The version is the tag and the series, `v11.0.1-p<patches>-<hash>`. The hash is the first 8 hex
digits of the SHA-256 of `git ls-files -s -- ':(glob)shims/dotnet-runtime/*.patch'`, run from the
repo root: the `.patch` files directly in this folder, in name order, which is also what the build
scripts apply (a `.patch` below it fails the run). A changed series is a new release,
`dotnet-runtime-<version>`. Re-running a series replaces that release's assets, so bump `Rebuild`
in sbox's `RemoteDeps`. Each asset, `dotnet-runtime-<version>-<platform>.zip` (win64) or `.tar.gz`,
holds the layout as `dotnet/`.

More assets come from the same build job:

- `dotnet-runtime-<version>-win64-crossgen2.zip` (win64 only, where sbox precompiles) holds the
  build's Crossgen2 pack as `crossgen2/`, whose `tools/crossgen2.exe` is a NativeAOT executable that
  compiles ReadyToRun images with the patched JITs beside it. Run it directly, or point the SDK's
  `PublishReadyToRun` at it through `PackageDirectory` on `@(ResolvedCrossgen2Pack)`.
- `dotnet-runtime-<version>-<platform>-symbols.zip|tar.gz` holds `dotnet/` with the symbol file of
  every binary in the layout at its path (PDB, `.dbg` or `.dwarf`, and each managed assembly's
  portable PDB), and the layout's `sbox-runtime.txt`. `runtime-symbols.py` matches each to its binary
  by identity, and the build fails when any binary but a listed prebuilt one has no match.
- `release.json` says which run, attempt and commit each platform's assets are from, with their sizes
  and SHA-256.

Before it touches the release, the publish job checks that each platform the run built has every
archive it promises, all from one build job (the run stamp in their `sbox-runtime.txt`). A new
version is made as a draft, filled and then published, its tag on the commit the run built. A
re-run replaces each asset of a published version through a temporary name, symbols and crossgen2
before the runtime archives and `release.json` last, so a version briefly mixes two runs' assets
while that happens; `release.json` says what it holds once it's done.

The workflow also runs the series' JIT regression tests (`jittests/`, compiled from the patched
tree) on each layout with tiering off and at default tiering, and on win64 precompiled by its crossgen2.

Linux builds in Microsoft's cross-build image against its Ubuntu 18.04 rootfs, as official .NET
does, so it needs glibc 2.27 or newer. The workflow checks that and also runs the layout in the
Steam Runtime 4 SDK and on Ubuntu 20.04. macOS builds on `macos-15`, as dotnet/runtime's CI does.

## Using it

sbox pins a release of this build in `RemoteDeps`, and every engine build restores it to
`game/bin/dotnet`, which its launchers, tools and test hosts run on (the test runner starts them
with that runtime's `dotnet` explicitly). The engine's `docs/handbook/build-ops/third-party.md`
(.NET runtime) describes that side, including how to try a locally built layout in place of the
release.

`New-DotnetRoot.ps1` copies an SDK install and swaps a layout in for its runtime and host, for
running other tools or apps on a layout outside sbox: put that root first on `PATH` and in
`DOTNET_ROOT`.

```powershell
.\New-DotnetRoot.ps1 -SdkRoot C:\tools\dotnet -Layout C:\src\sbox\game\bin\dotnet -OutputDir C:\rt\dotnet-local
```

## Adding a patch

Commit the change in the runtime clone on top of the tag, then export the series here:

```powershell
git -C C:\rt\runtime format-patch v11.0.1..HEAD -o <this folder>
```
