# lib/stdenv-state.nix: a buildCommand sees the same functions, variables and shell options as with
# stdenv's setup. And lib/loadable-builtins.sh: the same results as coreutils.
{
  lib,
  stdenvNoCC,
  runCommand,
}:
let
  stdenvState = import ../lib/stdenv-state.nix { inherit lib stdenvNoCC; };
  dump = args: stdenvNoCC.mkDerivation (
    {
      name = "dump";
      __structuredAttrs = true;
      list = [ "a b" "c" ];
      buildCommand = ''
        ${stdenvState.collect}
        declare -A state
        collectState state
        mkdir "$out"
        declare -f > "$out/functions"
        for key in "''${!state[@]}"; do echo "$key: ''${state[$key]}"; done \
          | grep -vE '^var (state|buildCommand|SHLVL):' | LC_ALL=C sort | sed "s|$out|<out>|g; s|random-seed=$(basename "$out" | cut -c-10)|random-seed=<hash>|" > "$out/state"
        # Not the EXIT trap, which only prints the phase that failed
        trap -p SIGPIPE > "$out/traps"
        echo "flags $(tr -d c <<< $-)" >> "$out/state"
        echo x > replace; substituteInPlace replace --replace-fail x y; cp replace "$out"
      '';
    }
    // args
  );
in
runCommand "test-stdenv-state"
  {
    reference = dump { };
    test = dump { args = stdenvState.args { }; };
    # With inputs, their setup hooks run
    hook = stdenvNoCC.mkDerivation {
      name = "hook";
      __structuredAttrs = true;
      nativeBuildInputs = [ (runCommand "hook" { } ''mkdir -p $out/nix-support; echo 'fromHook() { echo hook; }' > $out/nix-support/setup-hook'') ];
      buildCommand = "fromHook > $out";
      args = stdenvState.args { };
    };
    # As the toplevel is built: the builtins are there
    withBuiltins = stdenvNoCC.mkDerivation {
      name = "with-builtins";
      __structuredAttrs = true;
      buildCommand = "type -t ln mkdir dirname | sort -u > $out";
      args = stdenvState.args { prelude = ". ${../lib/loadable-builtins.sh}"; };
    };
  }
  ''
    [[ $(< $withBuiltins) == function ]]
    diff -r $reference $test
    [[ $(< $hook) == hook ]]
    [[ $(wc -l < $test/functions) -gt 1000 && $(wc -l < $test/state) -gt 100 ]]

    # The same commands in two directories
    cat > commands <<'END'
    ln -s target a; ln -s target a; ln -sf other a; ln -sfn third a
    ln -s /nix/store/x "with space"; ln -s ../rel rel
    mkdir d; mkdir d; mkdir -p d; mkdir -p e/f/g; mkdir x/y; mkdir a
    ln -s target d; ln -s target d/; ln -sf /some/name d; ln -s target d/named; ln -s target missing/x
    ln -s d dirlink; ln -s one dirlink; ln -sfn two dirlink; ln -sf three e
    ln -sn t1 dl2; ln -sn t2 dl2; ln -s d dl3; ln -sn t3 dl3
    ln -s dangling dang; ln -sf x dang; ln -s y dang
    touch file; ln -s x file; ln -sf x file; ln file2 file3; touch f1; ln f1 f2
    ln -srf d/named relative; ln --symbolic a long; ln -s a b d; ln -s only/one
    mkdir --parents l1/l2; mkdir m1 m2; mkdir -m 700 m3; mkdir file/x; mkdir -p f1; mkdir -p d/; mkdir n/
    dirname /a/b/c; dirname a; dirname /; dirname a/; dirname //x; dirname /a/b/; dirname a//b; dirname /a; dirname a b; dirname .
    END
    run() {
      mkdir $1; cd $1
      while IFS= read -r line; do
        IFS=';' read -ra parts <<< "$line"
        for part in "''${parts[@]}"; do
          status=0; eval "$part" 2>/dev/null || status=$?
          echo "$part -> $((status != 0))"
        done
      done < ../commands > ../$1.log
      cd ..
      find $1 -printf '%P %y %l %m\n' | LC_ALL=C sort >> $1.log
    }
    run coreutils
    . ${../lib/loadable-builtins.sh}
    [[ $(type -t ln) == function && $(type -t mkdir) == function && $(type -t dirname) == function ]]
    run builtins
    diff coreutils.log builtins.log

    touch $out
  ''
