{
  description = "Vela: RISC-V operating system for Milk-V Duo 64M/256M and QEMU";
  inputs.nixpkgs.url = "github:nixos/nixpkgs?ref=nixos-unstable";
  outputs =
    {
      nixpkgs,
      ...
    }:
    let
      supportedSystems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      perSystem =
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          devShells.default = pkgs.mkShellNoCC {
            name = "vela";
            packages = with pkgs; [
              zig
              zls
              qemu
              lldb
              python3
              perl
              llvmPackages.bintools # for objdump and symbolizer
            ];
          };
        };
    in
    {
      devShells = nixpkgs.lib.genAttrs supportedSystems (system: (perSystem system).devShells);
    };
}
