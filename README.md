# sbox-thirdparty

Native dependencies for [sbox](https://github.com/Facepunch/sbox), built from source by
GitHub Actions and published as releases. sbox downloads them during its build.

## Libraries

Versions below are each workflow's default; what sbox actually consumes is pinned in its
`RemoteDeps.cs`.

| Library | Default | Purpose |
|---------|---------|---------|
| [dav1d](https://code.videolan.org/videolan/dav1d) | 1.5.3 | AV1 decoder |
| [SVT-AV1](https://gitlab.com/AOMediaCodec/SVT-AV1) | v4.1.0 | AV1 encoder |
| [libvpx](https://github.com/webmproject/libvpx) | v1.16.0 | VP9 codec, VP8 decoder |
| [libopus](https://github.com/xiph/opus) | v1.5.2 | Opus codec |
| [libwebp](https://chromium.googlesource.com/webm/libwebp) | v1.5.0 | WebP decode/encode |
| [libwebm](https://github.com/webmproject/libwebm) | 1.0.0.32 | WebM/MKV demuxer |
| [libcurl](https://curl.se/libcurl/) | 8.12.1 | HTTP/HTTPS streaming |
| [libyuv](https://chromium.googlesource.com/libyuv/libyuv/) | 4afb965 | RGBA/I420 conversion |
| [lame](https://lame.sourceforge.io/) | 3.100 | MP3 encoding (libmp3lame) |
| [SDL3](https://github.com/libsdl-org/SDL) | 2a623fd2 | Windowing, input, audio |
| [embree](https://github.com/embree/embree) | v3.13.5 | CPU raytracing |
| [ispc_texcomp](https://github.com/GameTechDev/ISPCTextureCompressor) | master | BC6H/ASTC/BC1/BC3 compression |
| [bc7enc](https://github.com/richgel999/bc7enc_rdo) | b9438627 | BC7E compression |
| [glslang](https://github.com/KhronosGroup/glslang) | 14.3.0 | SPVRemapper, plus the SPIRV-Tools it builds as a subproject |
| [slang](https://github.com/shader-slang/slang) | v2026.24.1 | Slang shader compiler |
| [dxc](https://github.com/microsoft/DirectXShaderCompiler) | v1.9.2607 | HLSL preprocessing |
| [openexr](https://github.com/AcademySoftwareFoundation/openexr) | v2.5.8 | EXR images for lightmaps, IlmBase for alembic |
| [alembic](https://github.com/alembic/alembic) | 1.7.16 | Alembic cache import |
| [oidn](https://github.com/RenderKit/oidn) | v1.4.3 | Lightmap denoising |
| [sentry-native](https://github.com/getsentry/sentry-native) | 0.11.3 | Crash reporting |
| [openxr-loader](https://github.com/KhronosGroup/OpenXR-SDK) | release-1.1.43 | OpenXR loader and headers |
| [qt5](https://github.com/Facepunch/qt) | master | Tools UI, our fork |
| [lavapipe](https://gitlab.freedesktop.org/mesa/mesa) | 26.2.4 | Software Vulkan driver for the render tests (Mesa, static LLVM 21.1.0) |

`compressonator` also builds here but is not consumed by sbox yet.

`lavapipe` is a Vulkan driver, not a library sbox links: sbox's `render-tests` verb downloads
it on its own, outside `RemoteDeps.cs`, so it never lands in `game/bin`.

Not built here: `fbx`, `nvidia`, `ovrlipsync` and `superluminal`, which are vendor SDKs
with no buildable source, and `FidelityFX-FSR3` and `etc2comp`, whose sources are
vendored in sbox and built there.

## Platforms

| Identifier | Runner | Toolchain |
|------------|--------|-----------|
| `win64` | `windows-latest` | MSVC |
| `linuxsteamrt64` | `ubuntu-24.04` + Steam Runtime 4 SDK container | GCC |
| `linuxsteamrtarm64` | `ubuntu-24.04-arm` | GCC |
| `osxarm64` | `macos-26` | Clang |

The x64 Linux workflows use the Debian 13-based Steam Runtime 4 SDK, pinned to
`registry.gitlab.steamos.cloud/steamrt/steamrt4/sdk:4.0.20260805.254769`.
Keep this pin aligned with sbox's Linux CI workflows. The artifact identifier remains
`linuxsteamrt64`; newly built packages target Steam Runtime 4 and are not guaranteed to run
under older runtimes. The ARM64 Linux builds use the Ubuntu runner directly.

Most libraries build all four. The exceptions, and why:

| Library | Platforms | Blocker |
|---------|-----------|---------|
| `oidn` | win64, linux64, osxarm64 | 1.x has no Linux ARM neural runtime (vendored oneDNN is x64 JIT). 2.x reworks the device API `vrad3` uses. |
| `sentry-native` | win64 | sbox only builds the crash handler on Windows. |
| `lavapipe` | win64 | sbox only runs its render tests on the Windows CI job. |

## Triggering a build

Tag push or the Actions UI:

```bash
git tag dav1d-1.5.3 && git push origin dav1d-1.5.3
```

Each workflow publishes a release with `.zip` (Windows) and `.tar.gz` (Unix) archives
containing `include/` and `lib/`. Re-running an existing version replaces its assets rather
than failing.

Changing the SDK image does not rebuild existing release assets. After publishing rebuilt
packages under their existing tags, increment each affected dependency's `Rebuild` value in
sbox's `engine/Tools/SboxBuild/Native/RemoteDeps.cs` so cached checkouts fetch the new binaries.

## Notes

- **MSVC runtime.** Source 2 sets `RuntimeLibrary=MultiThreaded`, so static libraries build
  `/MT`. Libraries loaded as DLLs use `/MD` and own their own CRT.
- **MSVC version.** Windows artifacts are built with a pinned toolset, set by the `toolset`
  input of `.github/actions/setup-msvc` (currently 14.51.36231). The STL emits calls to
  vectorised helpers that only exist from the toolset that introduced them, so anything built
  here needs a local toolset at least as new to link. Keep the pin equal to `VCToolsVersion` in
  sbox's `src/Directory.Build.props` and move both together, otherwise a runner image update
  raises that floor without anyone deciding to. The build fails outright if the pinned toolset
  is missing from the runner.
- **Version floors.** `openexr`, `alembic` and `oidn` are held on their current major
  versions; the next one is a source change in sbox, not a dependency bump.
- **qt5** builds [Facepunch/qt](https://github.com/Facepunch/qt), never upstream Qt. Our
  patches are marked `s&box:`. It needs an LFS checkout and packages by hand, since Qt has
  to keep its `bin/` host tools and `plugins/` tree as a directory layout.
- **bc7enc** builds the BC7E ISPC kernel from `richgel999/bc7enc_rdo`, pinned by commit,
  plus a wrapper in `shims/` providing the entry points sbox resolves. It does not build
  upstream's RDO executable; sbox owns the RDO integration. The original `BinomialLLC/bc7e`
  repository is archived. Publish the new commit-tagged package before updating sbox's
  `RemoteDeps.cs` version; the old `bc7enc-main` release remains usable by existing checkouts.
  The build applies the unsigned-decrement workaround from upstream PR #29 for ARM targets.
  Its C ABI DLL uses MSVC 14.44 to keep the runtime requirement below the engine's toolset.

Anything more specific is commented in the workflow that needs it.
