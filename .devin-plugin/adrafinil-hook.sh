#!/bin/sh
# Forward a Devin plugin hook or MCP launch to the Adrafinil CLI.
# Devin hooks fail open, so exit 0 quietly when Adrafinil is not installed.

if [ -n "${ADRAFINIL_CLI:-}" ] && [ -f "$ADRAFINIL_CLI" ] && [ -x "$ADRAFINIL_CLI" ]; then
    exec "$ADRAFINIL_CLI" "$@"
fi

# command -v can match a directory on PATH (directories carry +x), so require an
# executable file before exec, like the override and bundle legs below.
if resolved="$(command -v adrafinil 2>/dev/null)" && [ -f "$resolved" ] && [ -x "$resolved" ]; then
    exec "$resolved" "$@"
fi

# Bundle layouts mirror CLISymlinker.bundledCLIPath: Contents/Helpers is the current
# location, the Contents/MacOS paths are older layouts.
for bundle in \
    "/Applications/Adrafinil.app" \
    "${HOME:-}/Applications/Adrafinil.app"
do
    for relative in \
        "Contents/Helpers/adrafinil" \
        "Contents/MacOS/adrafinil" \
        "Contents/MacOS/AdrafinilCLI"
    do
        candidate="$bundle/$relative"
        # On the default case-insensitive volume Contents/MacOS/adrafinil resolves to the app's
        # own executable Adrafinil; refuse it so the hook never launches the GUI app as the CLI.
        if [ -f "$candidate" ] && [ -x "$candidate" ] \
            && [ ! "$candidate" -ef "$bundle/Contents/MacOS/Adrafinil" ]
        then
            exec "$candidate" "$@"
        fi
    done
done

for candidate in \
    "/usr/local/bin/adrafinil" \
    "${HOME:-}/.local/bin/adrafinil"
do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
        exec "$candidate" "$@"
    fi
done

exit 0
