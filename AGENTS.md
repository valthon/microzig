# Instructions for coding agents

This is a fork of [MicroZig](https://github.com/ZigEmbeddedGroup/microzig) that welcomes
LLM-assisted contributions. The quality bar is the same for everyone.

1. **Read [`NO_SLOP.md`](NO_SLOP.md) before writing or reviewing code.** It is the review
   standard for every change.
2. **Read [`ARCHITECTURE.md`](ARCHITECTURE.md)** for the codemap and the architectural invariants:
   drivers never import port code, core is port-agnostic, register definitions are generated.
3. **Never edit generated register code or vendored SVD/ATDF files.** Add a patch in the port's
   `patches/` directory.
4. **Naming:** snake_case functions, PascalCase types. Run `zig fmt` before committing.
   CI fails a PR that touches a file with an unused import
   ([zigimports](https://github.com/mattnite/zigimports): `zigimports --fix <file>`), and
   annotates naming suggestions from `tools/linter` as warnings.
5. **Toolchain:** Zig version is pinned in `.tool-versions` and `build.zig.zon`
   (`minimum_zig_version`).
6. **Testing:** run `zig build test` in the directory you changed (`drivers/`, `tools/regz`,
   `port/<vendor>/<family>`, …) and `zig build -Doptimize=ReleaseSmall` in each
   `examples/<vendor>/<family>` your change reaches; [Building](#building) says which commands to
   run while iterating and which once at the end. CI only builds firmware; it cannot run it. In a
   PR, state which evidence you have: built, unit-tested, or ran on hardware (name the board).
7. **Hardware claims cite the datasheet** (document and section), never memory.
8. **Design first:** an interrupt-driven driver, a new `drivers/src/base/` interface, or any
   feature where foreground code and an ISR or the hardware share a state machine (polled drivers
   included) gets its design reviewed before the code: the tables from
   [`DRIVER_DESIGN.md`](DRIVER_DESIGN.md) (phases, ownership, events, entry points, timing
   budget, spec rules; for an interface, a trace of every consumer) and the prior art in this
   tree. A PR that changes a documented behavior or contract updates its doc in
   [`docs/design/`](docs/design/README.md) in the same PR.
9. **Latest first:** new work starts from the latest release of the firmware, drivers, specs,
   libraries and tools it uses (vendor blobs and SDKs, datasheets and errata, dependencies),
   not from whatever version the tree already pins. Check what is newest before you start. Where an
   older version is kept, the PR says which one and why.

## Building

The root `zig build` builds only the linker-script generator. Firmware is built per examples
directory, as the Ports workflow (`.github/workflows/ports.yml`) does. While iterating, build the
smallest scope that exercises the change: one example with `-Dexample`, not a whole examples
directory.

| You changed | Run while iterating |
|---|---|
| `port/<vendor>/<family>` | `zig build test` there, then `zig build -Dexample=<name> -Doptimize=ReleaseSmall` in `examples/<vendor>/<family>` for one example that uses the code |
| an example | `zig build -Dexample=<name> -Doptimize=ReleaseSmall` in its `examples/<vendor>/<family>` |
| `drivers/`, `tools/<tool>`, `modules/<module>` | `zig build test` there, if it has a test step (`zig build --help` lists the steps) |

`-Dexample` matches by substring (`-Dexample=blinky` also builds `ws2812_blinky`), so pick a name
that no other example contains. `zig build --help` in an examples directory shows whether it has
the option; the ones without it are small enough to build whole.

Once, before you call the change done, run the Ports workflow's steps that the change reaches:
`zig build test` in every `port/<vendor>/<family>` you changed, and in `examples/espressif/esp`,
`examples/raspberrypi/rp2xxx` or `examples/silabs/efr32` if you changed a source their host tests
use (their `build.zig` lists them; the RP2xxx tests also cover sources in `examples/wch/ch32v` and
`examples/nordic/nrf5x`), and `zig build -Doptimize=ReleaseSmall` in every examples directory that
uses what you changed. A change to `core/`, `drivers/`, `tools/`, `modules/`, `build-internals/`,
the root `build.zig`, a `build.zig.zon` or `.tool-versions` reaches every port, so run every step
the Ports workflow runs.

These local runs are the only builds a draft PR gets: CI lints drafts, and builds and tests a PR on
Linux once it is ready for review. The Windows jobs run weekly
on `main`.
