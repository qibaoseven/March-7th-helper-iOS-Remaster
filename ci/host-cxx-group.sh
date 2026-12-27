#!/bin/bash
# Host C++ compiler wrapper used in CI: wraps GNU ld link lines in --start-group/--end-group
# so circular dependencies between V8's static archive targets link correctly.
compile_only=0
for a in "$@"; do
  case "$a" in
    -c|-E|-S|-M|-MM|-fsyntax-only|--version|-v|--help|-dumpmachine|-dumpversion|-print-*) compile_only=1 ;;
  esac
done
if [ "$compile_only" = 1 ]; then exec /usr/bin/c++ "$@"; fi
exec /usr/bin/c++ -Wl,--start-group "$@" -Wl,--end-group
