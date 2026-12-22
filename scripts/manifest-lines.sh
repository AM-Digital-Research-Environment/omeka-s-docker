#!/bin/sh
# Print the entries of module/theme manifests: one per line, trimmed, without
# comments and blank lines. The one parser for these files, used by the
# Dockerfile and by the scripts that update extensions.
#
# Usage: manifest-lines.sh <file>...        (a missing file is an error)
#        manifest-lines.sh --csv "<a,b,c>"  (EXTRA_MODULES / EXTRA_THEMES)
set -eu

clean() {
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' -e '/^#/d'
}

if [ "${1:-}" = --csv ]; then
    printf '%s\n' "${2:-}" | tr ',' '\n' | clean
    exit 0
fi
for file in "$@"; do
    [ -f "$file" ] || { echo "Manifest not found: $file" >&2; exit 1; }
    clean < "$file"
    # sed keeps a missing final newline, which would join two files' entries.
    [ -z "$(tail -c 1 "$file")" ] || echo
done | sed '/^$/d'
