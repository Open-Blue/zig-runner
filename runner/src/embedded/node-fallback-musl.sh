#!/bin/sh
LD_LIBRARY_PATH=/github/_runtime/fallback/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH} exec /github/_runtime/fallback/node-musl "$@"
