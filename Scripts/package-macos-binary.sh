#!/usr/bin/env bash
# Builds the release binary and packages it as mutest-swift-vVERSION-macos-arm64.tar.gz
# with a SHA-256 file, then checks that the unpacked program runs.
#
# Usage: Scripts/package-macos-binary.sh VERSION OUTPUT_DIRECTORY
#
# The release workflow and the macOS CI both run this script, so the release only repeats
# a path that CI already exercised. VERSION is checked against the program's own version.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 VERSION OUTPUT_DIRECTORY" >&2
  exit 2
fi
version="$1"
output="$2"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
  echo "Version must look like 0.3.1 (without a v prefix)." >&2
  exit 2
fi

if [[ "${MUTEST_PACKAGE_ANY_PLATFORM:-}" != "1" ]]; then
  if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "This archive is for macOS on Apple silicon; run it on an arm64 Mac." >&2
    exit 1
  fi
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
name="mutest-swift-v$version-macos-arm64"
archive="$name.tar.gz"

sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi
}

cd "$root"
swift build -c release --product swift-mutation-testing --force-resolved-versions
binary="$(swift build -c release --product swift-mutation-testing --show-bin-path)/swift-mutation-testing"

reported="$("$binary" version)"
if [[ "$reported" != "mutest-swift $version" ]]; then
  echo "The program reports '$reported', expected 'mutest-swift $version'." >&2
  exit 1
fi

mkdir -p "$output"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/$name"
install -m 755 "$binary" "$staging/$name/swift-mutation-testing"
for file in LICENSE THIRD_PARTY_LICENSES.md PRIVACY.md; do
  install -m 644 "$root/$file" "$staging/$name/$file"
done

# Fixed owner and file order keep the archive contents the same for the same binary.
tar -C "$staging" --uid 0 --gid 0 -czf "$output/$archive" "$name" 2>/dev/null \
  || tar -C "$staging" -czf "$output/$archive" "$name"
(cd "$output" && sha256 "$archive" > "$archive.sha256")

# Unpack the archive as a user would and run the program from there.
check="$(mktemp -d)"
trap 'rm -rf "$staging" "$check"' EXIT
tar -xzf "$output/$archive" -C "$check"
unpacked="$("$check/$name/swift-mutation-testing" version)"
if [[ "$unpacked" != "mutest-swift $version" ]]; then
  echo "The unpacked program reports '$unpacked'." >&2
  exit 1
fi

echo "Packaged $output/$archive"
cat "$output/$archive.sha256"
