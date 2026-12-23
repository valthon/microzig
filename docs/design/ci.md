# CI selection and image comparison

Covers: .github/workflows/ci.yml, .github/workflows/ports.yml, .github/workflows/drivers.yaml, .github/workflows/sim-aviron.yml, .github/workflows/dependencies.yml, .github/workflows/lint.yml, .github/actions/fetch-deps/, scripts/ci/, scripts/image_compare.sh, scripts/esp_image_strip_elf_hash.py

## Purpose

Building every port for every change is slow, and most changes reach one port. CI therefore builds
only what a pull request reaches, once the request is ready for review, and checks everything once a
week.

CI builds and unit-tests, and runs AVR samples in the Aviron simulator. It cannot run firmware on
hardware; the pull request states what ran on hardware. `scripts/image_compare.sh` is not part of
CI. It is the local tool that shows a change leaves other images alone.

## When what runs

| Event | Runs |
| --- | --- |
| Push to a draft pull request | Lint, the `zig fmt` check |
| Pull request ready for review, and each push after that | the same, plus the jobs the change reaches and the sniffer's host tests, on Linux |
| Merge to `main` | nothing but the package download, if a manifest or the fetch code changed |
| Weekly, on `main` | every job but Lint, on Linux and, where the job has it, Windows |
| Manual run | every job but Lint, on Linux and, where the job has them, Windows and macOS |

A newer push cancels the run it replaces. The cost of this policy: a break that shows only on
Windows, or only when two pull requests meet, can stay on `main` until the weekly run. Drafts get no
builds, so the author runs the steps in [`AGENTS.md`](../../AGENTS.md#building) before marking one
ready.

## Code map

- `scripts/ci/select_ports.py:select`: the ports a list of changed paths reaches
- `scripts/ci/fetch_packages.py:packages`, `fetch`: the external packages of a set of directories
- `.github/actions/fetch-deps/action.yml`: restores and completes a package set in the Actions cache
- `.github/workflows/dependencies.yml`: fills the cache, before the Ports builds and on `main`
- `.github/workflows/ports.yml`: a unit-test and a build job whose steps each have a port condition
- `.github/workflows/ci.yml`, `drivers.yaml`, `sim-aviron.yml`: tools, modules, drivers and the
  simulator, chosen by path patterns

## Invariants

1. **Unknown means everything.** If the diff cannot be read, every job runs. A change to
   `ports.yml`, `dependencies.yml`, the shared actions, `scripts/ci` or the Zig version selects
   every port.
2. **Port dependencies come from the build files,** not from a list kept by hand: `.path` entries in
   `build.zig.zon`, `../` paths in `build.zig`, and the ports an example enables in `MicroBuild(.{ …
   })`. The selector reads them as text, so a dependency written in another way is not seen. Write
   it in one of those three.
3. **Every package has its step in `ports.yml`, with a condition that names it:** each `build.zig`
   under `port/` in the unit-test job, each one under `examples/` in the build job. A missing step
   or condition fails `test_select_ports.py`, which runs before the selection.
4. **No Ports build downloads.** The package set is fetched and in the cache before a build starts,
   and a build job fails at once if its set is missing.
5. **The cache key is the set of package hashes.** A changed package is a new key; an unrelated
   change is not. Zig verifies each package against its hash, so a cached or mirrored copy cannot
   change what is built.
6. **Files under `docs/` select no port.** Any file in a directory that a port depends on does, a
   README included, because selection goes by directory.

`ci.yml`, `drivers.yaml` and `sim-aviron.yml` do use hand-written patterns. A new shared input has
to be added there.

## Packages

`zig build --fetch` skips lazy packages, and nearly every port's vendor files are lazy.
`--fetch=all` in an example that depends on the root package would fetch the packages of every port.
`fetch_packages.py` therefore reads the manifests of the selected directories and what they depend
on, and writes a temporary package that needs all of them at once. Zig fetches that in one call,
retried with a pause.

Microchip's device packs come from Microchip's server first and from the mirror in the manifests
only when that fails. The manifests name the mirror because Zig rejects the content type that
Microchip's server sends.

A pull request can read the caches of its own runs and of `main`. The Dependencies workflow also
runs on `main` when a manifest changes, and between the weekly runs because GitHub deletes a cache
that nothing has read for seven days.

## Comparing images

`scripts/image_compare.sh BASE HEAD` builds the nRF5x and ESP examples at two commits and compares
every installed image. It is the evidence for "this change leaves existing images alone" when a
change touches a shared file. It covers only those two families.
[`scripts/README.md`](../../scripts/README.md#firmware-image-comparison) has the usage.

- **Both sides build at the same path and share one cache that no other build uses.** An ELF records
  source paths, and the names of cache directories that depend on the bytes of host tools. Those
  tools do not build the same twice, so sharing a cache with other builds makes identical firmware
  look different.
- **An ELF is compared stripped, a flashed image whole.** An ESP image with an app descriptor embeds
  the hash of its ELF, so a change that only moves source lines alters it.
  `IMAGE_COMPARE_ESP_ELF_HASH=ignore` clears that hash and the checksum and digest over it, after
  checking them. Every other byte still has to match.
- **It cannot pass by comparing nothing.** Identical commits, a failed build, an image on only one
  side that is not left out by name, and an empty comparison are failures.
- **Radio images and a few others are left out of the comparison by name, each with its reason.**
  They are still built, so one that fails to build fails the run. A skipped image that HEAD no
  longer has is not noticed. `IMAGE_COMPARE_RADIO=1` compares every name on the list too, and
  accepts one that only HEAD has. A new radio example is added to the list in the script.

## Shared patterns

- [ESP RAM placement check](esp-ram-placement.md): a check of linked images that runs inside the
  ESP example build, so the Ports workflow runs it whenever that port is selected.

## Evidence

- Selection, dependency closure and step coverage: `scripts/ci/test_select_ports.py`, against the
  real build files.
- Package sets, retries and clean-up: `scripts/ci/test_fetch_packages.py`, without network.

## Open questions

- `scripts/image_compare.sh` and `esp_image_strip_elf_hash.py` have no test of their own.
