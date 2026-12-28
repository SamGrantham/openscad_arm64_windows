# Windows ARM64 development build

This experimental build uses the MSYS2 CLANGARM64 environment and builds a
native ARM64 GUI. It follows upstream Windows CI's Release, snapshot and
experimental configuration. The application uses DLLs from `C:\msys64`; it
is not a standalone distribution.

## Prerequisites

Install the ARM64 MSYS2 distribution in `C:\msys64` and update it with
`pacman -Syu`. In a CLANGARM64 shell, run
`bash "$(cygpath -u 'scripts\msys2-install-dependencies.sh')"` from the source
checkout. The script installs the upstream Windows CI dependency set.

Initialize the submodules with `git submodule update --init --recursive`.
At upstream revision `b668247d849a115c11e488eca402a65fe0e202c1`, Clipper2
and Manifold need missing standard-library includes when built with MSYS2
Clang and libc++. Apply these patches once from the repository root:

```powershell
git -C submodules\Clipper2 apply ..\..\scripts\windows-arm64-clipper2.patch
git -C submodules\manifold apply ..\..\scripts\windows-arm64-manifold.patch
```

These are local submodule modifications, not changes recorded by the parent
repository. On an upstream update, inspect and reapply them only if still
needed. Avoid overwriting other submodule changes.

## Build and run

From an MSYS2 CLANGARM64 shell at the repository root:

```sh
cmake -S . -B build-arm64 -G Ninja -DCMAKE_BUILD_TYPE=Release -DEXPERIMENTAL=ON -DSNAPSHOT=ON
cmake --build build-arm64 --parallel 6
cmake --install build-arm64 --prefix 'build-arm64\install'
```

Run `scripts\run-windows-arm64.cmd` from Windows, or launch
`build-arm64\install\openscad.exe` from the CLANGARM64 shell. The launcher
adds the MSYS2 runtime directories to `PATH` for this process only.

To follow new nightly development, fetch upstream's `master` branch, integrate
it into the ARM64 development branch, update submodules, and review the patches
before rebuilding. Upstream changes can require additional compatibility work.

## GitHub-hosted build pilot

The **Windows ARM64 build pilot** workflow is manually triggered from the
Actions tab on the `windows-arm64` branch. Supply the published nightly
version corresponding to the source revision you are building. It uses a
native Windows ARM64 runner, installs and verifies a native MSYS2 toolchain,
applies the tracked submodule patches, and runs the same four focused tests
as the local updater before uploading any build.
The MSYS2 Bash helper can run under x64 emulation; the compiler, Qt runtime,
and built OpenSCAD executables must pass ARM64 architecture checks.
Rendering tests use checksummed ARM64 Mesa llvmpipe because the hosted
runner's default OpenGL does not provide framebuffer-object support. Mesa
is placed only beside the test binaries and is not included in the ZIP.

Successful runs upload a ZIP, SHA-256 checksum, provenance JSON, and dependency
package versions. Diagnostic logs are uploaded even on failure. Artifacts are
retained for 14 days. This pilot does not publish releases, update branches,
install applications, or change the local updater.

The ZIP is not standalone: it does not bundle the MSYS2 runtime DLLs or Qt
plugins. Do not feed it into the updater yet. Runtime packaging and clean-machine
validation are required before switching installation to downloaded builds.
MSYS2 packages are rolling releases; the installer hash and package list are
recorded to make failures diagnosable, not to promise reproducible binaries.
