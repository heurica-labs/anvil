#!/bin/sh
# Installs the anvil CLI on macOS or Linux from the latest GitHub release.
#
#   curl -fsSL https://github.com/heurica-labs/anvil/releases/latest/download/install.sh | sh
#
# ANVIL_VERSION=v0.2.0   install that release instead of the latest
# ANVIL_INSTALL_DIR=...  where to put the binary (default: /usr/local/bin if writable, else ~/.local/bin)
set -eu

repo="heurica-labs/anvil"

case "$(uname -s)" in
  Darwin) asset="anvil-macos-universal.tar.gz" ;;
  Linux)
    case "$(uname -m)" in
      x86_64|amd64) asset="anvil-linux-x86_64.tar.gz" ;;
      aarch64|arm64) asset="anvil-linux-aarch64.tar.gz" ;;
      *) echo "anvil: no build for $(uname -m) yet. Build from source: https://github.com/$repo#install" >&2; exit 1 ;;
    esac ;;
  *) echo "anvil: this script is for macOS and Linux. On Windows use install.ps1 (see https://github.com/$repo#install)." >&2; exit 1 ;;
esac

if [ -n "${ANVIL_VERSION:-}" ]; then
  base="https://github.com/$repo/releases/download/$ANVIL_VERSION"
else
  base="https://github.com/$repo/releases/latest/download"
fi

if [ -n "${ANVIL_INSTALL_DIR:-}" ]; then
  dir="$ANVIL_INSTALL_DIR"
elif [ -w /usr/local/bin ]; then
  dir="/usr/local/bin"
else
  dir="$HOME/.local/bin"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading $asset…"
curl -fsSL -o "$tmp/$asset" "$base/$asset"
curl -fsSL -o "$tmp/SHA256SUMS" "$base/SHA256SUMS"

expected=$(grep " $asset\$" "$tmp/SHA256SUMS" | cut -d' ' -f1)
if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$tmp/$asset" | cut -d' ' -f1)
else
  actual=$(shasum -a 256 "$tmp/$asset" | cut -d' ' -f1)
fi
if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
  echo "anvil: checksum mismatch for $asset; not installing." >&2
  exit 1
fi

tar -xzf "$tmp/$asset" -C "$tmp"
mkdir -p "$dir"
install -m 0755 "$tmp/anvil" "$dir/anvil"

echo "Installed $("$dir/anvil" --version) to $dir/anvil"
case ":$PATH:" in
  *":$dir:"*) ;;
  *) echo "Add $dir to your PATH, for example: echo 'export PATH=\"$dir:\$PATH\"' >> ~/.profile" ;;
esac
echo "Next: anvil auth rica   (or: anvil config set api-key)"
