# RocksDB 11.8.1, required by Stalwart 1.1 (rocksdb_11_8 from NixOS/nixpkgs#582349).
{
  lib,
  fetchFromGitHub,
  stdenv,
  rocksdb,
  sse42Support ? stdenv.hostPlatform.sse4_2Support,
}:
rocksdb.overrideAttrs (
  finalAttrs: previousAttrs: {
    version = "11.8.1";
    src = fetchFromGitHub {
      inherit (previousAttrs.src) owner repo;
      tag = "v${finalAttrs.version}";
      hash = "sha256-zjOo0H8/qA879Lcw5wHp2BZzOhl+/wYluxKD9RCfQ+0=";
    };

    __structuredAttrs = true;
    strictDeps = true;
    cmakeFlags =
      (lib.lists.filter (flag: !lib.isList flag) previousAttrs.cmakeFlags)
      ++ lib.optional sse42Support "-DFORCE_SSE42=1";
  }
)
