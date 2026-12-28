#!/bin/sh
# Forward a Devin plugin hook or MCP launch to the Adrafinil CLI.
# Devin hooks fail open, so exit 0 quietly when Adrafinil is not installed.
# Once found, the CLI replaces this shell and its exit status passes through.

if [ -n "${ADRAFINIL_CLI:-}" ] && [ -f "$ADRAFINIL_CLI" ] && [ -x "$ADRAFINIL_CLI" ]; then
    exec "$ADRAFINIL_CLI" "$@"
fi

# Prefer the app bundle over the install symlinks and PATH, the way the app itself
# resolves hooks (CLISymlinker.hookCLIPath) and the path DevinIntegration writes: a
# stale adrafinil earlier on PATH must not shadow the installed app.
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

# The standard install symlinks created by CLISymlinker.symlinkIfNeeded.
for candidate in \
    "/usr/local/bin/adrafinil" \
    "${HOME:-}/.local/bin/adrafinil"
do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
        exec "$candidate" "$@"
    fi
done

# Last resort: PATH, with relative entries dropped so the repository Devin is working
# in cannot supply its own adrafinil through node_modules/.bin. Accept only an
# absolute path to an executable file.
absolute_path=""
rest=${PATH:-}
while [ -n "$rest" ]; do
    entry=${rest%%:*}
    case "$rest" in
        *:*) rest=${rest#*:} ;;
        *) rest="" ;;
    esac
    case "$entry" in
        /*) absolute_path=${absolute_path:+$absolute_path:}$entry ;;
    esac
done

resolved="$(
    PATH=$absolute_path
    command -v adrafinil 2>/dev/null || true
)"
case "$resolved" in
    /*) ;;
    *) resolved="" ;;
esac
if [ -n "$resolved" ] && [ -f "$resolved" ] && [ -x "$resolved" ]; then
    exec "$resolved" "$@"
fi

exit 0
