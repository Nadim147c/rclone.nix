{
  lib,
  buildGoModule,
}:

buildGoModule (finalAttrs: {
  pname = "rclone-config-proxy";
  version = "0-unstable-2026-12-28";

  src = lib.cleanSource (
    lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./go.mod
        ./go.sum
        ./proxy.go
      ];
    }
  );

  vendorHash = "sha256-aGq8Wc2jwN6KG68wt2KD9oxMxsQ3UIcGxIOgmybgk0I=";

  ldflags = [ "-s" ];

  meta = {
    description = "Rclone config proxy";
    homepage = "https://github.com/Nadim147c/rclone.nix";
    license = lib.licenses.mit;
    mainProgram = finalAttrs.pname;
  };
})
