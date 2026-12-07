#!/usr/bin/env bash
# Install memsafe into a bin folder (default ~/.local/bin). No root needed.
#
#   curl -fsSL https://raw.githubusercontent.com/oncologylab/memsafe/main/install.sh | bash
#   curl -fsSL .../install.sh | bash -s -- --version v1.0.0 --prefix /opt/tools/bin
#   ./install.sh --local            (inside a git checkout: install bin/memsafe from this folder)
set -euo pipefail
REPO=${MEMSAFE_REPO:-oncologylab/memsafe}
PREFIX=${MEMSAFE_PREFIX:-$HOME/.local/bin}
VERSION=latest; LOCAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX=$2; shift 2 ;;
    --version) VERSION=$2; shift 2 ;;
    --local) LOCAL=1; shift ;;
    -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install.sh: unknown option $1" >&2; exit 2 ;;
  esac
done
[ "$(uname -s)" = Linux ] || { echo "memsafe needs Linux (cgroup v2 + systemd)" >&2; exit 1; }
mkdir -p "$PREFIX"
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
if [ "$LOCAL" -eq 1 ]; then
  cp "$(cd "$(dirname "$0")" && pwd)/bin/memsafe" "$tmp"
else
  if [ "$VERSION" = latest ]; then url=https://github.com/$REPO/releases/latest/download/memsafe
  else url=https://github.com/$REPO/releases/download/$VERSION/memsafe; fi
  echo "downloading $url"
  curl -fsSL "$url" -o "$tmp"
fi
head -1 "$tmp" | grep -q '^#!/usr/bin/env bash' || { echo "install.sh: download is not the memsafe script" >&2; exit 1; }
install -m 755 "$tmp" "$PREFIX/memsafe"
echo "installed $("$PREFIX/memsafe" version) -> $PREFIX/memsafe"
case ":$PATH:" in *":$PREFIX:"*) ;; *) echo "note: add $PREFIX to PATH (e.g. in ~/.bashrc: export PATH=\"$PREFIX:\$PATH\")" ;; esac
"$PREFIX/memsafe" doctor || true
