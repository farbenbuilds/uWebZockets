# The H2 workflow owns this tool independently of the library build.
let
  flake = builtins.getFlake "path:${toString ../..}";
  pkgs = flake.inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
in
pkgs.nghttp2.overrideAttrs (old: {
  version = "1.70.0";
  src = pkgs.fetchurl {
    url = "https://github.com/nghttp2/nghttp2/releases/download/v1.70.0/nghttp2-1.70.0.tar.bz2";
    hash = "sha256-j6yh94qpmsO8F2ina34PazbY5qYsE4GHUbHSBfAvlAU=";
  };
  patches = (old.patches or [ ]) ++ [ ./timed_accounting.patch ];
  postBuild = (old.postBuild or "") + ''
    mv src/h2load.cc src/h2load_under_test.cc
    cp ${../../tests/h2load_timed_accounting.cc} src/h2load.cc
    make -C src h2load
    src/h2load
    mv src/h2load_under_test.cc src/h2load.cc
    touch src/h2load.cc
    make -C src h2load
  '';
})
