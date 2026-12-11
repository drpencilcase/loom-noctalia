{
  description = "Noctalia plugin for Roon zone control through Loom's loomd";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAll (pkgs: {
        loom-noctalia = pkgs.callPackage ./nix/package.nix {
          version = "1.1.0-${self.shortRev or self.dirtyShortRev or "dirty"}";
          src = self;
        };
        default = self.packages.${pkgs.stdenv.hostPlatform.system}.loom-noctalia;
      });

      checks = forAll (pkgs: {
        loom-noctalia = self.packages.${pkgs.stdenv.hostPlatform.system}.loom-noctalia;
        # The plugin's Luau: syntax, and any global that is not Noctalia's host API (a missing local function shows up as one).
        lint = pkgs.runCommandLocal "loom-noctalia-lint" { nativeBuildInputs = [ pkgs.luau ]; } ''
          cd ${./loom}
          host="noctalia|ui|panel|launcher|barWidget|shortcut|desktopWidget|render|update|onOpen|onClose|onIpc|onExit|onConfigChanged|onQuery|onActivate"
          fail=0
          for f in *.luau lib/*.luau; do
            msg=$(luau-analyze --mode=nonstrict "$f" 2>&1 | grep -E "SyntaxError|Unknown global" | grep -vE "Unknown global '($host)'" || true)
            if [ -n "$msg" ]; then echo "$msg"; fail=1; fi
          done
          [ $fail = 0 ]
          touch $out
        '';
        # The bridge at least compiles.
        bridge = pkgs.runCommandLocal "loom-noctalia-bridge" { nativeBuildInputs = [ pkgs.python3 ]; } ''
          python3 -c "import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])" ${./loom/bridge/loom-bridge.py}
          touch $out
        '';
      });

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            luau
            python3
          ];
        };
      });

      formatter = forAll (pkgs: pkgs.nixfmt);
    };
}
