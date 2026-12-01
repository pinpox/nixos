# Stalwart 1.1.1, mirroring stalwart_1 from NixOS/nixpkgs#582349 (merged to
# master 2026-11-18). The nixpkgs stalwart_1_0 is still 1.0.0, which cannot
# open the store migrated from 0.16 (stalwart-migrate writes stores for 1.0.3
# and later).
# TODO: drop (with rocksdb.nix) and use pkgs.stalwart_1 once nixos-unstable
# contains 8370dc40d6df4d236eeaf88f8ca03afbf57916c5.
{
  lib,
  stdenv,
  rustPlatform,
  fetchFromGitHub,

  aws-lc,
  bzip2,
  pkg-config,
  rocksdb,
  rust-jemalloc-sys-unprefixed,
  sqlite,
  zstd,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "stalwart";
  version = "1.1.1";

  __structuredAttrs = true;

  src = fetchFromGitHub {
    owner = "stalwartlabs";
    repo = "stalwart";
    tag = "v${finalAttrs.version}";
    hash = "sha256-qspkVWx2myrPzctMRrPse3m1tniRe5L7+cAOr8avML8=";
  };

  cargoHash = "sha256-Wdqv6GAsQZNlt6xdiM/iEyP8WBYK26z0d3fA7iedVoU=";

  env = {
    ROCKSDB_INCLUDE_DIR = "${rocksdb}/include";
    ROCKSDB_LIB_DIR = "${rocksdb}/lib";
  }
  //
    lib.optionalAttrs
      (stdenv.hostPlatform.isLinux && (stdenv.hostPlatform.isAarch64 || stdenv.hostPlatform.isArmv7))
      {
        # Required to fix Stalwart on ARM systems with 16 KB page size.
        JEMALLOC_SYS_WITH_LG_PAGE = 16;
      };

  # for jieba-rs's include-flate proc macro
  depsBuildBuild = [
    pkg-config
    zstd
  ];

  nativeBuildInputs = [
    pkg-config
    rustPlatform.bindgenHook
  ];

  buildInputs = [
    aws-lc
    bzip2
    rust-jemalloc-sys-unprefixed
    sqlite
    zstd
  ];

  # Issue: https://github.com/stalwartlabs/stalwart/issues/1104
  buildNoDefaultFeatures = true;
  buildFeatures = [
    "sqlite"
    "postgres"
    "mysql"
    "rocks"
    "s3"
    "redis"
    "azure"
    "nats"
    "keep"
  ];

  cargoBuildFlags = [
    "-p"
    "stalwart"
  ];

  # Upstream moved the test suites to a private repository with 1.0.
  doCheck = false;

  passthru = { inherit rocksdb; };

  meta = {
    description = "Secure, modern, all-in-one mail and collaboration server";
    homepage = "https://github.com/stalwartlabs/stalwart";
    changelog = "https://github.com/stalwartlabs/stalwart/blob/${finalAttrs.src.tag}/CHANGELOG.md";
    license = lib.licenses.agpl3Only;
    mainProgram = "stalwart";
  };
})
