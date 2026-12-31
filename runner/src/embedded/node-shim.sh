#!/bin/sh
case "$1" in -v | --version) exec /github/_runtime/node/node -p process.version ;; esac
exec /github/_runtime/node/node "$@"
