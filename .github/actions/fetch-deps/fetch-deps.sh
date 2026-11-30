#!/usr/bin/env bash
# Fetch the Zig dependencies of each given package directory, retrying each
# one, so a transient failure on a package host (Codeberg git fetches, #130)
# does not fail the build steps that follow. Directories without a build.zig
# are skipped, so globs such as `port/*/*` can be passed as is.
set -euo pipefail

attempts=6
for dir in "$@"; do
  [[ -f "$dir/build.zig" ]] || continue
  for ((attempt = 1; ; attempt++)); do
    if (cd "$dir" && zig build --fetch); then
      break
    fi
    if ((attempt == attempts)); then
      echo "::error::fetching dependencies of $dir failed $attempts times"
      exit 1
    fi
    echo "::warning::fetching dependencies of $dir failed (attempt $attempt of $attempts); retrying"
    sleep $((attempt < 3 ? attempt * 20 : 60))
  done
done
