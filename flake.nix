{
  description = "albedo coding agent and terminal client";

  nixConfig = {
    extra-substituters = [
      "https://albedo.cachix.org"
      "https://tg.cachix.org"
    ];
    extra-trusted-public-keys = [
      "albedo.cachix.org-1:IS9j0mxv++EvWfedcgFRTQFBUBL+H/ahWy0LzK67qJ0="
      "tg.cachix.org-1:e2ux5xNOJcVN2s4iA0+Q1Ptc50scVTx63EDRr8S6B+Q="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    import-tree.url = "github:vic/import-tree";
    flake-parts.url = "github:hercules-ci/flake-parts";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    gomod2nix = {
      url = "github:nix-community/gomod2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.uv2nix.follows = "uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
    };

    # Pinned Zig usage CLI consumed by the daemon as a non-flake source tree.
    usage-core = {
      url = "git+https://tangled.org/ptr.pet/provide-usage?ref=main&rev=4d3aaca676265ee8f9000508b1b15d94d4edd240";
      flake = false;
    };

    # Regenerates packages/albedo_wire from docs/openapi.yaml.
    gleam-openapi = {
      url = "git+https://tangled.org/albedo.sh/gleam-openapi?ref=main&rev=172fc92d1ead129d6f631d21fd6f73b84d63335e";
      flake = false;
    };

    # tg, the Tangled CLI, for the dev shell.
    # A source input built with its own nix/tg.nix: its flake would bring
    # its own development tooling into this lock for one Go binary. Pinned to a
    # release: tg's main can require a Go newer than this nixpkgs carries.
    tg = {
      url = "git+https://tangled.org/aly.codes/tg?ref=refs/tags/v0.13.0";
      flake = false;
    };
  };

  outputs = inputs @ {flake-parts, ...}:
    flake-parts.lib.mkFlake {inherit inputs;} {
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];

      imports = [
        (inputs.import-tree.filter (path: builtins.baseNameOf path == "package.nix") [./apps ./packages ./extensions ./tools ./python])
        ./nix
        inputs.treefmt-nix.flakeModule
      ];
    };
}
