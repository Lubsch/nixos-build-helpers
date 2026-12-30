# stdenv's bash comes with `ln`, `mkdir` and `dirname` as builtins that can be loaded, which saves
# starting a process (~1 ms) for each. They know fewer options than coreutils', so only the common
# calls use them (e.g. its `ln -n` fails). Without them (another bash), everything stays as it is.
# (nix starts a builder without its path, so $BASH is wrong; stdenv sets $SHELL.)
if enable -f "${SHELL%/bin/*}/lib/bash/ln" ln 2>/dev/null; then
  ln() {
    if [[ $# == 3 && $1 =~ ^-sf?$ && -n $2 && -n $3 && $2 != -* && $3 != -* ]]; then
      builtin ln "$@"
    else
      env ln "$@"
    fi
  }
fi
if enable -f "${SHELL%/bin/*}/lib/bash/mkdir" mkdir 2>/dev/null; then
  mkdir() {
    if [[ $# == 1 && -n $1 && $1 != -* || $# == 2 && $1 == -p && -n $2 && $2 != -* ]]; then
      builtin mkdir "$@"
    else
      env mkdir "$@"
    fi
  }
fi
if enable -f "${SHELL%/bin/*}/lib/bash/dirname" dirname 2>/dev/null; then
  dirname() {
    if [[ $# == 1 && -n $1 && $1 != -* ]]; then
      builtin dirname "$1"
    else
      env dirname "$@"
    fi
  }
fi
