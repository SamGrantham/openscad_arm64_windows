# OpenSCAD Nightly ARM64 updater

This Windows updater checks the latest **published Windows nightly**, identifies
its upstream commit, and downloads the matching validated ARM64 GitHub release
before replacing the per-user ARM64 build. GitHub performs the compilation,
tests, source publication, and runtime packaging. The local updater never
silently falls back to compilation. It never removes separate x64 or stable
OpenSCAD installations.

The checker reads the revision embedded in OpenSCAD's published x64 ZIP without
executing it. It verifies the ZIP against OpenSCAD's SHA-256 file, but the
checksum and ZIP come from the same server; this is not independent signature
verification. Source is fetched from OpenSCAD's GitHub repository. The nightly
revision must be on upstream master and descend from the installed revision;
rewrites, ambiguous revisions, changed patch contexts, and missing tests stop
the update. The ARM64 branch contains the compatibility changes and submodule
patches needed for MSYS2 ARM64; the build is not byte-identical to the
upstream x64 nightly.

The existing source checkout only receives an upstream fetch; its branch,
working tree, and locally modified submodules are not changed. GitHub builds
the merged candidate in an isolated checkout, applies its tracked submodule
patches, and runs these tests:
`render-cgal_cube-tests`, `render-manifold_cube-tests`, `render-stl_cube10`, and
`validatestl_binary_solid`. It also verifies the PE machine is ARM64, checks
the reported version, and hashes every file copied into the installation.
These checks do not replace testing the GUI or validate future settings
migrations.

After installation, the updater creates or refreshes `OpenSCAD.lnk` on the
current user's desktop to launch the installed ARM64 build. It also checks the
shortcut on later up-to-date runs, retrying if a prior shortcut update failed.
It refuses to overwrite a shortcut pointing elsewhere or with custom arguments.
A shortcut failure is reported; it does not roll back an already installed
build. Check-only and validation-only runs do not change the shortcut.

## Requirements and setup

Use PowerShell 7, Git for Windows, and existing GitHub credentials available
noninteractively through Git Credential Manager. The portable GitHub package
includes runtime DLLs, Qt plugins, and font configuration; no local MSYS2
installation is required for downloaded builds. Local compilation with
`-BuildLocally` still requires the MSYS2 CLANGARM64 toolchain and dependencies
from `C:\src\openscad_arm64_windows\doc\windows-arm64.md`.
The source checkout must have an `upstream` remote pointing to
`https://github.com/openscad/openscad.git`.

The per-user install is `%LOCALAPPDATA%\Programs\OpenSCAD Nightly ARM64`.
Before registration, explicitly initialize the installed build's upstream
commit. Initialization refuses an existing state file and checks that the
installed binaries match the source checkout's build, its embedded Git commit
matches HEAD, and the supplied upstream commit is that HEAD's upstream merge
base. Use the actual verified commit, not the example blindly:

```powershell
pwsh -NoProfile -File .\Update-OpenSCADNightly.ps1 -InitializeInstalledCommit <upstream-commit>
pwsh -NoProfile -File .\Update-OpenSCADNightly.ps1 -ValidateOnly
pwsh -NoProfile -File .\Register-OpenSCADNightlyTask.ps1
```

Registration deploys the scripts to `%LOCALAPPDATA%\OpenSCADNightlyUpdater`
and schedules the task at 4 AM and one minute after sign-in, using the current
user's limited interactive token. Missed runs start when available. It does
not wake the computer and skips while OpenSCAD is open; it never closes it.
Re-register after changing the scripts; each registration creates a separate
deployment so an interrupted copy cannot alter the existing task. A task may
take several hours on a first build; the configured limit is eight hours.

```powershell
pwsh -NoProfile -File .\Update-OpenSCADNightly.ps1 -CheckOnly
pwsh -NoProfile -File .\Update-OpenSCADNightly.ps1
pwsh -NoProfile -File .\Test-Nightly.ps1
pwsh -NoProfile -File .\Test-Candidate.ps1
pwsh -NoProfile -File .\Test-Download.ps1
pwsh -NoProfile -File .\Test-Updater.ps1
pwsh -NoProfile -File .\Test-Registration.ps1
```

`-ValidateOnly` downloads and verifies the matching release without replacing
the application. `-CheckOnly` checks nightly, release, workflow, and source
metadata without downloading the ZIP or installing. To deliberately build
locally, add `-BuildLocally`; with `-ValidateOnly`, this runs a real isolated
build and tests. The scheduled task uses downloads by default.

## GitHub source tracking

The GitHub workflow checks the published nightly every four hours, merges its
source into the ARM64 branch, and builds it natively. All four tests and a
separate fresh-runner package validation must pass before the workflow
fast-forward pushes the tested candidate and creates an immutable
`windows-arm64-build-YYYY.MM.DD-<12-character-commit>` source tag. It uploads
release assets to a draft, then publishes the prerelease. Scheduled runs skip
an already-released candidate; conflicts and concurrent branch changes stop
publication.

The updater accepts only a portable release matching the current published
nightly. It verifies GitHub asset digests, source-tag ancestry, successful
workflow provenance, build tests, clean-runtime results, ZIP size and checksum,
archive paths, every packaged file hash, and ARM64 binaries. These checks trust
your GitHub repository and its workflow; checksums are not independent signing.
Unreleased or failed builds produce a `waiting_for_build` notice and never
replace the installed version. Releases are searched in at most 100 recent
entries. The old local-build installation is replaced once by a portable
release even if its upstream nightly is unchanged.

The order is GitHub build/test/publish, local download/verification,
installation, then shortcut update. The stable launcher comes from the
validated package and uses bundled dependencies. Source, release URL, and
archive hash are recorded in state. `-PublishSource` remains compatible with
existing task configurations; downloaded builds are already published, while
explicit local builds still publish their tested source before installation.

## Recovery

The updater stages a complete verified copy before switching directories. The
previous installation is moved to a sibling `OpenSCAD Nightly ARM64.backup-*`
directory, not deleted, so any files added there are retained for recovery.
Build trees, logs, failed stages, and backups are not automatically deleted
and can consume substantial disk space. Settings and documents are not
intentionally modified; OpenSCAD itself may migrate settings when launched.

Private state, `updater.jsonl`, build logs, and queued notices are under
`%LOCALAPPDATA%\OpenSCADNightlyUpdater`. A `needs-attention.json` file blocks
future installs after an interrupted switch or a failure during switching.
Close OpenSCAD, inspect the latch and recorded paths, restore the intended
installation and matching `state.json`, and remove the latch only after
resolving the problem. No automatic cleanup or blind restore is performed.

When an OpenSCAD process blocks an update, `skipped_running` events record the
detection stage, process ID, parent ID, start time, session, executable path,
and command line when Windows provides them. A process may exit or deny access
before its details can be read; unavailable details are noted. Logs may contain
private document paths or command-line arguments; review them before sharing.

```powershell
Disable-ScheduledTask -TaskName 'OpenSCAD Nightly ARM64 Update'
Unregister-ScheduledTask -TaskName 'OpenSCAD Nightly ARM64 Update' -Confirm:$false
```
