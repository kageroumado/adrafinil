#!/bin/sh
# Forward a Devin plugin hook or MCP launch to the Adrafinil CLI.
# Devin hooks fail open, so exit 0 quietly when Adrafinil is not installed.

if [ -n "${ADRAFINIL_CLI:-}" ]; then
    [ -x "$ADRAFINIL_CLI" ] || exit 0
    exec "$ADRAFINIL_CLI" "$@"
fi

if command -v adrafinil >/dev/null 2>&1; then
    exec adrafinil "$@"
fi

for candidate in \
    "/Applications/Adrafinil.app/Contents/Helpers/adrafinil" \
    "${HOME:-}/Applications/Adrafinil.app/Contents/Helpers/adrafinil" \
    "/usr/local/bin/adrafinil" \
    "${HOME:-}/.local/bin/adrafinil"
do
    if [ -x "$candidate" ]; then
        exec "$candidate" "$@"
    fi
done

exit 0
