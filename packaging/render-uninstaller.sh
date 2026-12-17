#!/bin/bash
# Build tool only. No system mutation; output is sealed in a signed package.
set -euo pipefail
[ "$#" -eq 2 ] || { echo 'usage: render-uninstaller.sh full|preserve output' >&2; exit 2; }
case "$1" in full) mode=0 ;; preserve) mode=1 ;; *) echo 'invalid uninstall mode' >&2; exit 2 ;; esac
source_file="$(cd "$(dirname "$0")" && pwd)/uninstall-postinstall"
[ "$(grep -c '^KEEP_USER_DATA=0$' "$source_file")" = 1 ] || { echo 'invalid mode anchor' >&2; exit 1; }
# Never modify the shared source or an existing output (including a symlink).
(set -o noclobber; sed "s/^KEEP_USER_DATA=0$/KEEP_USER_DATA=$mode/" "$source_file" > "$2")
chmod 755 "$2"
