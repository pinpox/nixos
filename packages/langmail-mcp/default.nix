{
  lib,
  buildNpmPackage,
  fetchurl,
  jq,
  nodejs,
}:

# https://github.com/langmail/langmail-mcp
# MCP server for the mail, calendar, contacts and files of one Stalwart
# account, over JMAP/CalDAV/CardDAV/WebDAV.
#
# Built from the npm tarball: its dist/ is already bundled by upstream (bun),
# only the runtime dependencies are installed here. The tarball has no lock
# file, so package-lock.json is generated from its package.json with
# devDependencies and scripts removed (prepack would call bun). To update:
#
#   curl -sL https://registry.npmjs.org/langmail-mcp/-/langmail-mcp-<v>.tgz | tar xz
#   cd package && jq 'del(.devDependencies, .scripts)' package.json | sponge package.json
#   npm install --package-lock-only --ignore-scripts
#
# then copy package-lock.json here and update both hashes.
buildNpmPackage (finalAttrs: {
  pname = "langmail-mcp";
  version = "0.20.1";

  src = fetchurl {
    url = "https://registry.npmjs.org/langmail-mcp/-/langmail-mcp-${finalAttrs.version}.tgz";
    hash = "sha256-0ZHh1ckfoBDFBdmIYJm0hBLgI4PJtx3ItMfvdggJNTo=";
  };

  postPatch = ''
    ${lib.getExe jq} 'del(.devDependencies, .scripts)' package.json > package.json.new
    mv package.json.new package.json
    cp ${./package-lock.json} package-lock.json
  '';

  npmDepsHash = "sha256-+Ym5Sxsod9cQkxg3p61FjXDluJAOGJZ4dnXD0ecQXts=";

  inherit nodejs;
  dontNpmBuild = true;

  meta = {
    description = "MCP server for the mail, calendar and contacts of a Stalwart mailbox";
    homepage = "https://github.com/langmail/langmail-mcp";
    license = with lib.licenses; [
      asl20
      mit
    ];
    maintainers = with lib.maintainers; [ pinpox ];
    mainProgram = "langmail-mcp";
  };
})
