#!/bin/sh
case "$1" in -y | --yes) shift ;; esac
exec /github/_runtime/node/bun x "$@"
