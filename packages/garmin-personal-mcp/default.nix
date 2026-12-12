{
  lib,
  python3Packages,
  fetchPypi,
}:

# https://github.com/Mason-Levyy/garmin-personal-mcp
# MCP server for Garmin's official, read-only Connect Personal API.

let
  # Garmin's own client for the Personal API (key -> bearer token exchange,
  # endpoint wrappers). Not in nixpkgs.
  garmin-connect-personal-api-python = python3Packages.buildPythonPackage (finalAttrs: {
    pname = "garmin-connect-personal-api-python";
    version = "1.1.0";
    pyproject = true;

    src = fetchPypi {
      pname = "garmin_connect_personal_api_python";
      inherit (finalAttrs) version;
      hash = "sha256-p3QGQvUQkKYp6+hz+MAWv6pfYpa3fL6+hJ1c28Lb23M=";
    };

    build-system = [ python3Packages.setuptools ];
    dependencies = [ python3Packages.requests ];

    pythonImportsCheck = [ "garmin_personal_api" ];

    meta = {
      description = "Python client for the Garmin Connect Personal API";
      homepage = "https://github.com/garmin/connect-personal-api-python";
      license = lib.licenses.asl20;
    };
  });
in
python3Packages.buildPythonApplication (finalAttrs: {
  pname = "garmin-personal-mcp";
  version = "0.4.0";
  pyproject = true;

  src = fetchPypi {
    pname = "garmin_personal_mcp";
    inherit (finalAttrs) version;
    hash = "sha256-Ud48Twj9OHi5sQCKC7zCbQj+fOAjOq23p3nA3bTGBa8=";
  };

  # Serve streamable HTTP without sessions. The MCP SDK drops a stateful
  # session after 30 minutes idle and answers the next call with
  # "404 Session not found", which claude.ai connectors surface as a failed
  # tool call instead of re-initialising. No tool here keeps session state.
  postPatch = ''
    substituteInPlace src/garmin_personal_mcp/cli.py \
      --replace-fail 'transport="streamable-http",' 'transport="streamable-http", stateless_http=True,'
  '';

  build-system = [ python3Packages.hatchling ];

  dependencies = [
    python3Packages.mcp
    python3Packages.platformdirs
    garmin-connect-personal-api-python
  ];

  pythonImportsCheck = [ "garmin_personal_mcp" ];

  meta = {
    description = "MCP server for Garmin Connect on Garmin's official Personal API";
    homepage = "https://github.com/Mason-Levyy/garmin-personal-mcp";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [ pinpox ];
    mainProgram = "garmin-personal-mcp";
  };
})
