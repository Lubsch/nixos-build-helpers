# What nixpkgs changed of the code in ../upstream-code.nix, against the nixpkgs a system is built
# with: a list of { options, changed, what, hash? }, where `options` can't be used if `changed`.
{
  lib,
  code,
  # Root of the nixpkgs that pkgs/… resp. nixos/… files are read from: a system's modules and its
  # pkgs can come from different checkouts.
  pkgsRoot,
  nixosRoot,
}:
let
  pathOf = file: (if lib.hasPrefix "pkgs/" file then pkgsRoot else nixosRoot) + "/${file}";
  lines =
    text:
    let
      l = lib.splitString "\n" text;
    in
    if l != [ ] && lib.last l == "" then lib.init l else l;
  withNewlines = lib.concatMapStrings (l: l + "\n");

  # sed -E -n '/^from$/,/^to$/p': `to` is looked for from the line after `from`, and a range can
  # start again after it ended.
  inRange =
    { from, to }:
    text:
    (lib.foldl' (
      acc: line:
      if acc.inside then
        {
          inside = builtins.match to line == null;
          out = acc.out ++ [ line ];
        }
      else if builtins.match from line != null then
        {
          inside = true;
          out = acc.out ++ [ line ];
        }
      else
        acc
    ) { inside = false; out = [ ]; } (lines text)).out;

  hashOf =
    { file, range, ... }:
    let
      path = pathOf file;
    in
    if !builtins.pathExists path then
      null
    else if range == null then
      builtins.hashFile "sha256" path
    else
      builtins.hashString "sha256" (withNewlines (inRange range (builtins.readFile path)));

  describe = r: r.file + lib.optionalString (r.range != null) " (from `${r.range.from}` to `${r.range.to}`)";

  reimplemented = map (r: {
    options = r.options;
    hash = hashOf r;
    changed = !lib.elem (hashOf r) r.known;
    what = describe r;
  }) code.reimplemented;

  inlineMax = with code.etcInlineContentMax; {
    options = [ "etcOverlay" ];
    changed = !(builtins.pathExists (pathOf file) && lib.hasInfix text (builtins.readFile (pathOf file)));
    what = "${file} (`${text}`, INLINE_CONTENT_MAX in build_composefs_dump.rs)";
  };

  # The lines matching system\.path\b, sorted bytewise. One without ` = ` comes after the last line
  # before it that has one: the setting it's in, e.g. `reloadTriggers = [`.
  systemPathUses = with code.systemPathUses; rec {
    options = [ "fixDependencies" ];
    changed = !lib.elem hash known;
    hash =
      let
        matches =
          file:
          let
            path = pathOf file;
          in
          if builtins.pathExists path then
            let
              all = lines (builtins.readFile path);
              isSetting = lib.hasInfix " = ";
              setting = i: lib.findFirst isSetting "" (lib.reverseList (lib.take i all));
            in
            lib.concatLists (
              lib.imap0 (
                i: l:
                lib.optional (builtins.match ".*system\\.path([^[:alnum:]_].*)?" l != null) (
                  "${file}:" + lib.optionalString (!isSetting l) (setting i) + l
                )
              ) all
            )
          else
            [ "${file}: missing" ];
      in
      builtins.hashString "sha256" (withNewlines (lib.sort (a: b: a < b) (lib.concatMap matches files)));
    what = "the uses of system.path in nixos/modules";
  };
in
reimplemented ++ [ inlineMax systemPathUses ]
