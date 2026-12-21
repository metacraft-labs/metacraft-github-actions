# The pinned POSIX development shell keeps Windows support flake-free.
let
  source = builtins.fetchTree {
    type = "github";
    owner = "NixOS";
    repo = "nixpkgs";
    rev = "b40629efe5d6ec48dd1efba650c797ddbd39ace0";
    narHash = "sha256-TJ3lSQtW0E2JrznGVm8hOQGVpXjJyXY2guAxku2O9A4=";
  };
  pkgs = import source.outPath { };
  tools = with pkgs; [
    git
    bashInteractive
    # PyYAML: tools/check-app-key-flow.py parses workflows with line numbers.
    (python3.withPackages (ps: [ ps.pyyaml ]))
    # Real isolated Nix configuration controls for the shared auth helper.
    nix
    # Exercise private Git dependencies through the real Cargo acquisition path.
    cargo
    rustc
    rustup
    uv
    prek
    editorconfig-checker
    nixfmt-rfc-style
    opentofu
    prettier
    shellcheck
    actionlint
    # Match the workflow guard action runtime and its real launcher tests.
    nodejs_24
    dpkg
    rpm
    libarchive
    # Real pwsh for the Linux runs of the Windows-step suites.
    powershell
  ];
in
pkgs.mkShell {
  packages = tools;
  PREK_NO_FAST_PATH = "1";
  GHA_NIX_AUTH_NODE = "${pkgs.nodejs_24}/bin/node";
  # A missing pwsh in this shell fails those suites. Outside it, a suite
  # that skips when pwsh is absent keeps skipping.
  REQUIRE_PWSH = "1";
  shellHook = ''
    export PATH="${pkgs.lib.makeBinPath tools}:$PATH"
  '';
}
