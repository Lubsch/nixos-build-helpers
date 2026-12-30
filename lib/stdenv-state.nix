# Run a buildCommand without stdenv's setup, which takes ~40 ms: with the state the setup leaves
# behind (functions, variables, shell options, traps), saved once by a derivation that only changes
# with stdenv. tests/stdenv-state.nix compares what a buildCommand sees with and without this.
{ lib, stdenvNoCC }:
let
  # The state of a shell, by kind and name
  collect = ''
    collectState() {
      local -n _state=$1
      local _name _line _prefix
      for _prefix in _ {a..z} {A..Z}; do
        eval "_names=(\"\''${!$_prefix@}\")"
        for _name in "''${_names[@]}"; do
          case $_name in
            # Of bash itself, or of this function
            _|_state|_name|_names|_line|_prefix|BASH*|DIRSTACK|EPOCH*|FUNCNAME|GROUPS|LINENO|OPTIND|PIPESTATUS|PPID|RANDOM|SECONDS|SHELLOPTS|SRANDOM|EUID|UID) ;;
            *) if _line=$(declare -p "$_name" 2>/dev/null); then _state["var $_name"]=$_line; fi ;;
          esac
        done
      done
      while IFS= read -r _line; do _state["option ''${_line#* * }"]=$_line; done < <(shopt -p)
      while IFS= read -r _line; do _state["set ''${_line#* * }"]=$_line; done < <(set +o)
    }
  '';

  inputs = [
    "buildInputs"
    "nativeBuildInputs"
    "propagatedBuildInputs"
    "propagatedNativeBuildInputs"
    "depsBuildBuild"
    "depsBuildBuildPropagated"
    "depsBuildTarget"
    "depsBuildTargetPropagated"
    "depsHostHost"
    "depsHostHostPropagated"
    "depsTargetTarget"
    "depsTargetTargetPropagated"
  ];

  state = stdenvNoCC.mkDerivation {
    name = "stdenv-state";
    __structuredAttrs = true;
    preferLocalBuild = true;
    allowSubstitutes = false;
    args = [
      "-e"
      "-c"
      ''
        . "$NIX_ATTRS_SH_FILE"
        ${collect}
        declare -A before after
        collectState before
        source "$stdenv/setup"
        export GZIP_NO_TIMESTAMPS=1 # by genericBuild
        collectState after
        {
          declare -f | sed '/^collectState ()/,/^}/d'
          for key in "''${!after[@]}"; do
            case $key in "var before"|"var after") continue ;; esac
            [[ ''${after[$key]} == "''${before[$key]-}" ]] || printf '%s\n' "''${after[$key]}"
          done | LC_ALL=C sort
          trap -p SIGPIPE
        } > state
        # What refers to the derivation refers to the one that loads it
        text=$(< state)
        text=''${text//"$out"/'$out'}
        hash=''${out#"$NIX_STORE/"}
        text=''${text//"''${hash:0:10}"/"\''${out:$((''${#NIX_STORE} + 1)):10}"} # in -frandom-seed
        text=''${text//"$NIX_BUILD_TOP"/'$NIX_BUILD_TOP'}
        printf '%s\n' "$text" > "$out"
      ''
    ];
  };
in
{
  inherit state collect;

  # The `args` of a derivation with structured attributes and a buildCommand. One with inputs, whose
  # setup hooks could do anything, still runs stdenv's setup. `prelude` runs before the command.
  args =
    {
      prelude ? "",
    }:
    [
      "-e"
      "-c"
      ''
        . "$NIX_ATTRS_SH_FILE"
        if [[ -n "${lib.concatMapStrings (i: "\${${i}[*]-}") inputs}" ]]; then
          source "$stdenv/setup"
          genericBuild
        else
          for o in "''${!outputs[@]}"; do export "$o=''${outputs[$o]}"; done
          unset o
          . ${state}
          ${prelude}
          eval "$buildCommand"
        fi
      ''
    ];
}
