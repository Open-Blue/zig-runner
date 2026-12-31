#!/bin/sh
LD_LIBRARY_PATH=/github/_runtime/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH} exec /github/_runtime/musl/node "$@"
