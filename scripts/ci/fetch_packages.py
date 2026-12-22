#!/usr/bin/env python3
"""Download every external package that a set of package directories can need.

usage: fetch_packages.py key [<directory>...]
       fetch_packages.py fetch [<directory>...]

Without a directory, the packages of every port are used.

`key` prints GitHub Actions step outputs that name the package set:
  key=<cache key of this set>
  full-key=<cache key of every port's set, which contains this one>

`fetch` leaves exactly this set, with the packages' own dependencies, in the
global Zig cache (ZIG_GLOBAL_CACHE_DIR/p). Zig reads packages from there before
it uses the network.

`zig build --fetch` in the directories themselves is not enough: it skips lazy
packages, which Zig then downloads in the middle of a build, and
`--fetch=all` in an example downloads the packages of every port.
"""
import hashlib
import http.client
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.request
import zlib
from pathlib import Path

from select_ports import closure, port_names, read

PREFIX = "zig-packages-"
# All attempts together fit in the time limit of the Dependencies job. An attempt
# that runs out of time keeps the packages it finished.
ATTEMPTS = 5
ATTEMPT_TIMEOUT_S = 10 * 60

# The packs come from Microchip's server, and from the host in the manifests only
# when that fails. The manifests cannot name Microchip's server: Zig rejects the
# Content-Type it sends for an .atpack (a zip archive).
ATPACK_HOST = "https://atpack.microzig.tech/"
ATPACK_VENDOR = "http://packs.download.atmel.com/"


def packages(directories):
    """The URL of each package the directories depend on, by hash."""
    found = {}
    for directory in closure(directories):
        manifest = read(f"{directory}/build.zig.zon")
        entries = re.findall(r'\.url = "([^"]+)",\s*\.hash = "([^"]+)"', manifest)
        if len(entries) != manifest.count(".url ="):
            sys.exit(f"{directory}/build.zig.zon: cannot read every .url and .hash pair")
        found.update({package_hash: url for url, package_hash in entries})
    return found


def every_directory():
    return [f"{top}/{port}" for port in port_names() for top in ("port", "examples")]


def cache_key(package_set):
    return PREFIX + hashlib.sha256("\n".join(sorted(package_set)).encode()).hexdigest()[:32]


def write_project(directory, package_set):
    """A Zig package that depends on the whole set, none of it lazily."""
    name = "ci_packages"
    fingerprint = zlib.crc32(name.encode()) << 32 | 1
    dependencies = "".join(
        f'        .p{i} = .{{ .url = "{url}", .hash = "{package_hash}" }},\n'
        for i, (package_hash, url) in enumerate(sorted(package_set.items()))
    )
    (directory / "build.zig").write_text('pub fn build(_: *@import("std").Build) void {}\n')
    (directory / "build.zig.zon").write_text(
        f".{{\n    .name = .{name},\n    .version = \"0.0.0\",\n    .fingerprint = {fingerprint:#x},\n"
        f"    .dependencies = .{{\n{dependencies}    }},\n    .paths = .{{\"\"}},\n}}\n"
    )


def fetch_atpacks_from_vendor(project, package_set, store):
    for package_hash, url in package_set.items():
        if not url.startswith(ATPACK_HOST) or (store / f"{package_hash}.tar.gz").exists():
            continue
        vendor_url = ATPACK_VENDOR + url.removeprefix(ATPACK_HOST)
        print(f"fetching {vendor_url}", flush=True)
        archive = project / "atpack.zip"
        try:
            with urllib.request.urlopen(vendor_url, timeout=60) as response:
                archive.write_bytes(response.read())
            # Zig stores it under the hash of its content, so other content is never used.
            subprocess.run(("zig", "fetch", str(archive)), cwd=project, check=True, timeout=ATTEMPT_TIMEOUT_S)
        except (OSError, http.client.HTTPException, subprocess.SubprocessError) as err:
            print(f"::warning::{vendor_url}: {err}", flush=True)


def fetch(package_set):
    store = Path(os.environ["ZIG_GLOBAL_CACHE_DIR"]).resolve() / "p"
    with tempfile.TemporaryDirectory(dir=os.environ.get("RUNNER_TEMP"), ignore_cleanup_errors=True) as temporary:
        project = Path(temporary)
        write_project(project, package_set)
        for attempt in range(1, ATTEMPTS + 1):
            # Not shared: an attempt that is cut off leaves partial packages here.
            unpacked = project / f"zig-pkg-{attempt}"
            environment = {**os.environ, "ZIG_LOCAL_PKG_DIR": str(unpacked)}
            fetch_atpacks_from_vendor(project, package_set, store)
            try:
                subprocess.run(
                    ("zig", "build", "--fetch=all"), cwd=project, env=environment, check=True, timeout=ATTEMPT_TIMEOUT_S
                )
                break
            except subprocess.SubprocessError as err:
                if attempt == ATTEMPTS:
                    sys.exit(f"::error::fetching the Zig packages failed {ATTEMPTS} times")
                print(f"::warning::fetching the Zig packages failed (attempt {attempt} of {ATTEMPTS}): {err}", flush=True)
            time.sleep(min(20 * attempt, 60))

        # An older cache can hold packages that nothing needs any more.
        needed = {f"{path.name}.tar.gz" for path in unpacked.iterdir()}
        for archive in store.iterdir():
            if archive.name not in needed:
                archive.unlink()
        missing = needed - {archive.name for archive in store.iterdir()}
        if missing:
            sys.exit(f"::error::not in {store}: {sorted(missing)}")
        print(f"{len(needed)} packages, {sum(a.stat().st_size for a in store.iterdir()) >> 20} MiB in {store}")


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("key", "fetch"):
        sys.exit(__doc__)
    package_set = packages(sys.argv[2:] or every_directory())
    if sys.argv[1] == "key":
        print(f"key={cache_key(package_set)}")
        print(f"full-key={cache_key(packages(every_directory()))}")
    else:
        fetch(package_set)


if __name__ == "__main__":
    main()
