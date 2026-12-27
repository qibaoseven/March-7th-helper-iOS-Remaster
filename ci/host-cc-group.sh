#!/bin/bash
compile_only=0
for a in "$@"; do
  case "$a" in
    -c|-E|-S|-M|-MM|-fsyntax-only|--version|-v|--help|-dumpmachine|-dumpversion|-print-*) compile_only=1 ;;
  esac
done
if [ "$compile_only" = 1 ]; then exec /usr/bin/cc "$@"; fi
exec /usr/bin/cc -Wl,--start-group "$@" -Wl,--end-group
