#!/usr/bin/env bash
# zink installer.
#
#   curl -fsSL https://raw.githubusercontent.com/fgtechnologysol/zink.sh/main/install.sh | sudo bash
#   curl -fsSL .../install.sh | sudo ZINK_EMAIL=you@example.com bash
#
# Also works from a checkout:  sudo ./install.sh
set -Eeuo pipefail

RAW="${ZINK_REPO_RAW:-https://raw.githubusercontent.com/fgtechnologysol/zink.sh/main}"
BIN="${ZINK_BIN:-/usr/local/bin/zink}"
LIB="${ZINK_LIB:-/usr/local/lib/zink}"

die() { echo "error: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root (use sudo)"
command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl ca-certificates; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

here=""
if [[ -n ${BASH_SOURCE[0]:-} && -f ${BASH_SOURCE[0]} ]]; then here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); fi

for f in zink zink-webhook.py; do
  if [[ -n $here && -f $here/$f ]]; then cp "$here/$f" "$tmp/$f"
  else curl -fsSL "$RAW/$f" -o "$tmp/$f" || die "could not download $f"; fi
done

bash -n "$tmp/zink" || die "zink failed a syntax check; refusing to install"
install -m 755 "$tmp/zink" "$BIN"
install -d -m 755 "$LIB"
install -m 755 "$tmp/zink-webhook.py" "$LIB/zink-webhook.py"

echo "==> installed $("$BIN" version)"
args=()
if [[ -n ${ZINK_EMAIL:-} ]]; then args+=(--email "$ZINK_EMAIL"); fi
"$BIN" init "${args[@]}"
