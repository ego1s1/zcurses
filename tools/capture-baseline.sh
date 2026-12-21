#!/bin/sh
# Capture the function symbol baseline used by tools/symbol_diff.py.
#
# The checked-in baseline is a snapshot of the system Homebrew ncursesw on
# macOS arm64. Regenerate it only when the reference library changes, and say
# so in the PR that does.
set -eu

LIB="${1:-/opt/homebrew/opt/ncurses/lib/libncursesw.6.dylib}"

# nm on Mach-O prefixes C symbols with one underscore; strip exactly one so
# the file holds plain C names such as addch and _nc_access.
nm -g "$LIB" | awk '$2 == "T" { print $3 }' | sed 's/^_//' | sort -u
