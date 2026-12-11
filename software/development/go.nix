{ pkgs, ... }: {
  home.packages = [
    pkgs.go
    pkgs.goland
  ];
}
