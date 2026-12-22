#!/usr/bin/env python3
"""Select the ports the Ports workflow has to build for a change.

usage: select_ports.py --all
       select_ports.py <base commit> <head commit>

Prints GitHub Actions step outputs:
  ports=<JSON list of port names, such as "nordic/nrf5x">
  dirs=<their package directories, space-separated>

A port is selected when the change touches its port/ or examples/ directory, or
anything those depend on. The dependencies are read from the build files: `.path`
entries in build.zig.zon, `../` paths in build.zig, and the ports an example
enables in `MicroBuild(.{ ... })`. If the diff cannot be read, every port is
selected.
"""
import json
import posixpath
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# Every build uses these.
SHARED = (
    ".gitattributes",
    ".github/actions",
    ".github/workflows/dependencies.yml",
    ".github/workflows/ports.yml",
    ".tool-versions",
    "scripts/ci",
)


def read(path):
    file = ROOT / path
    # Drop whole-line comments, which may quote example paths.
    return re.sub(r"(?m)^\s*//.*$", "", file.read_text()) if file.is_file() else ""


def resolve(package, path):
    return posixpath.normpath(posixpath.join(package, path))


def port_names():
    packages = [*ROOT.glob("port/*/*/build.zig"), *ROOT.glob("examples/*/*/build.zig")]
    return sorted({"/".join(p.parts[-3:-1]) for p in packages})


def port_options():
    """The `MicroBuild` option of each port, from the table in the root build.zig."""
    return dict(re.findall(r'\.name = "(\w+)", \.dep_name = "(port/[^"]+)"', read("build.zig")))


def direct_dependencies(package):
    manifest = re.findall(r'\.path = "([^"]+)"', read(f"{package}/build.zig.zon"))
    found = {resolve(package, path) for path in manifest}
    if package == ".":
        # The root package lists every port, but builds only the ones an example enables.
        found = {path for path in found if not path.startswith("port/")}
        found |= {"build.zig", "build.zig.zon"}
        found |= {f"tools/{p.name}" for p in (ROOT / "tools").glob("*.zig")}
    elif package.startswith(("port/", "examples/")):
        build = read(f"{package}/build.zig")
        for path in re.findall(r'"((?:\.\./)+\w[^"]*)"', build):
            path = resolve(package, path)
            # A source file can import its neighbors.
            found.add(posixpath.dirname(path) if path.endswith(".zig") else path)
        options = port_options()
        for enabled in re.findall(r"MicroBuild\(\.\{(.*?)\}\)", build, re.S):
            found |= {options[name] for name in re.findall(r"\.(\w+) = true", enabled)}
    return found


def closure(packages):
    """The packages and everything they depend on, as directories and files."""
    todo = list(packages)
    seen = set(todo)
    while todo:
        new = direct_dependencies(todo.pop()) - seen
        seen |= new
        todo += new
    return seen


def dependencies(port):
    """Every path a port's builds and tests read, as directories and files."""
    return closure([f"port/{port}", f"examples/{port}"]) - {"."}


def select(changed):
    def touches(paths):
        return any(c == p or c.startswith(p + "/") for c in changed for p in paths)

    if touches(SHARED):
        return port_names()
    return [port for port in port_names() if touches(dependencies(port))]


def changed_paths(base, head):
    def git(*args):
        return subprocess.run(("git", "-C", str(ROOT), *args), check=True, stdout=subprocess.PIPE, text=True).stdout

    merge_base = git("merge-base", base, head).strip()
    return [p for p in git("diff", "--no-renames", "--name-only", "-z", merge_base, head).split("\0") if p]


def main():
    if sys.argv[1:] == ["--all"]:
        ports = port_names()
    elif len(sys.argv) == 3:
        try:
            ports = select(changed_paths(*sys.argv[1:]))
        except subprocess.CalledProcessError as err:
            print(f"cannot read the diff, selecting every port: {err}", file=sys.stderr)
            ports = port_names()
    else:
        sys.exit(__doc__)
    print(f"ports={json.dumps(ports)}")
    print("dirs=" + " ".join(f"port/{p} examples/{p}" for p in ports))


if __name__ == "__main__":
    main()
