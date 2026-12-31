#!/usr/bin/env bash
# fm-install-pi.sh - install CI's pinned Pi package with every dependency fixed.
#
# Installs @earendil-works/pi-coding-agent where `npm install -g` would put it
# (npm's global root, with `pi` in the global bin directory), from the committed
# .github/pi/package.json and package-lock.json. The lockfile names the exact
# version and integrity of every package below Pi too, so a release on the npm
# registry changes nothing here. Prints the installed version.
# npm_config_prefix selects another global prefix.
#
# To update Pi, change the version in .github/pi/package.json, run
# `fm-install-pi.sh --relock`, and commit both files.
#
# Usage:
#   fm-install-pi.sh            install the pinned package
#   fm-install-pi.sh --relock   resolve package-lock.json again from package.json
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOCK_DIR="$ROOT/.github/pi"
PACKAGE=@earendil-works/pi-coding-agent

die() { printf 'fm-install-pi.sh: %s\n' "$*" >&2; exit 1; }

STAGE=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fm-install-pi.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
cp "$LOCK_DIR/package.json" "$STAGE/"

# "shallow" nests Pi's dependencies inside Pi, the layout of a global install.
case "${1:-}" in
  '') ;;
  --relock)
    npm install --prefix "$STAGE" --package-lock-only --install-strategy=shallow \
      --ignore-scripts --no-audit --no-fund
    cp "$STAGE/package-lock.json" "$LOCK_DIR/package-lock.json"
    exit 0
    ;;
  *) die "unknown argument: $1" ;;
esac

cp "$LOCK_DIR/package-lock.json" "$STAGE/"
npm ci --prefix "$STAGE" --install-strategy=shallow --ignore-scripts --no-audit --no-fund
version=$(node -p 'require(process.argv[1]).version' "$STAGE/node_modules/$PACKAGE/package.json")
entry=$(node -p 'require(process.argv[1]).bin.pi' "$STAGE/node_modules/$PACKAGE/package.json")

global_root=$(npm root -g)
global_bin=$(npm prefix -g)/bin
target="$global_root/$PACKAGE"
mkdir -p "${target%/*}" "$global_bin"
rm -rf "${target:?}"
mv "$STAGE/node_modules/$PACKAGE" "$target"
chmod +x "$target/$entry"
ln -sfn "$target/$entry" "$global_bin/pi"
printf 'installed %s@%s from .github/pi/package-lock.json\n' "$PACKAGE" "$version"
