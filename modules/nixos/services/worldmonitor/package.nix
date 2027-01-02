# World Monitor package
# Builds the static frontend + API sidecar from the public GitHub repo.
#
# The sidecar is a standalone Node.js HTTP server that:
#   - Serves the Vite-built SPA from dist/
#   - Runs all 25+ API domain handlers locally
#   - Falls back to worldmonitor.app for failed local handlers
#
# Build produces:
#   $out/share/worldmonitor/dist/     — static frontend
#   $out/share/worldmonitor/api/      — compiled API handlers
#   $out/share/worldmonitor/shared/   — shared modules the sidecar imports
#   $out/share/worldmonitor/src-tauri/sidecar/ — local API server
#   $out/bin/worldmonitor-api          — wrapper script

{ lib
, fetchFromGitHub
, buildNpmPackage
, nodejs_22
, node-gyp
, pkg-config
, vips
, python3
, makeWrapper
}:

buildNpmPackage rec {
  pname = "worldmonitor";
  # renovate: depName=koala73/worldmonitor datasource=github-releases
  version = "2.11.12";

  src = fetchFromGitHub {
    owner = "koala73";
    repo = "worldmonitor";
    # v2.11.3 is annotated tag 92a40b21b1972ddf3de2ea53de074e0208bba1f0 of this
    # commit (github-actions, 2026-10-23T03:16:04Z). GitHub release tags are
    # mutable. Renovate's regex manager rewrites `version` only, so keep the
    # commit here and move `nix-pin-version`, rev, and both hashes with it.
    # nix-pin-version: 2.11.3
    rev = "30aa0940eb6f26056400f14dd01245b2f4ea8005";
    hash = "sha256-JfsUfYUx6HKqrU6wSD5eWIlcLRPPI+kMS+XEV5b6KsY=";
  };

  npmDepsHash = "sha256-NnYNSLvnVxzOTO2xWMJ0hRnbFYj6kjBnbueI6OaFTAY=";

  # npm ci writes a temp dir inside the dependency cache. The fixed-output
  # cache is root-owned and read-only, so the install copies it first.
  makeCacheWritable = true;

  # v2.11.3 vendors braces and stream-json as `resolved: "file:…"` entries.
  # nixpkgs 25.11's prefetch-npm-deps needed a patch to skip those; 26.11's
  # skips the file scheme itself, so the default fetcher is used. npm ci
  # still installs them from vendor/.

  nodejs = nodejs_22;
  NODE_PATH = "${node-gyp}/lib/node_modules";

  # v2.11.3's postinstall is `npm run inventory:facts`, which writes the
  # gitignored api/_inventory-facts.generated.js imported by the API.
  # npm ci --ignore-scripts skips it. Drop the script so npm rebuild cannot
  # start a nested install, and generate the module in buildPhase.
  # Upstream: https://github.com/koala73/worldmonitor/blob/30aa0940eb6f26056400f14dd01245b2f4ea8005/package.json
  postPatch = ''
    ${nodejs_22}/bin/node -e '
      const fs = require("node:fs");
      const packageJson = JSON.parse(fs.readFileSync("package.json", "utf8"));
      delete packageJson.scripts.postinstall;
      fs.writeFileSync("package.json", JSON.stringify(packageJson, null, 2) + "\n");
    '
  '';

  # sharp (transitive dep via @xenova/transformers) needs:
  #   - pkg-config to detect system libvips (skips download)
  #   - vips (libvips) as the native image library
  #   - python3 for node-gyp to compile the C++ binding
  nativeBuildInputs = [ nodejs_22 node-gyp pkg-config python3 makeWrapper ];
  buildInputs = [ vips ];

  # The repo has TypeScript strict-mode errors that are non-fatal for the build
  # (the Vite build succeeds regardless). Skip the type check.
  buildPhase = ''
    runHook preBuild

    # Gitignored boot artifact. api/product-catalog.js imports it, and the
    # sidecar copies api/ into the output.
    node scripts/generate-inventory-facts.mjs

    # 1. Compile the sebuf RPC gateway (TS → single ESM bundle)
    node scripts/build-sidecar-sebuf.mjs

    # 2. Build the Vite SPA frontend → dist/
    npx vite build

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p $out/share/worldmonitor

    # Static frontend
    cp -r dist $out/share/worldmonitor/dist

    # API handlers (standalone .js files + sebuf gateway bundle)
    cp -r api $out/share/worldmonitor/api

    # Sidecar server entry point
    mkdir -p $out/share/worldmonitor/src-tauri/sidecar
    cp src-tauri/sidecar/local-api-server.mjs \
       $out/share/worldmonitor/src-tauri/sidecar/

    # Shared runtime modules. Since v2.11.x the sidecar top-level-imports
    # shared/llm-health-providers.js from its resource root (../.. from the
    # sidecar), and upstream's Tauri bundle and Dockerfile ship it. Without it
    # the sidecar exits with ERR_MODULE_NOT_FOUND before listening. Copy the
    # whole directory so other relative ../shared imports also resolve.
    # Upstream: https://github.com/koala73/worldmonitor/blob/30aa0940eb6f26056400f14dd01245b2f4ea8005/src-tauri/tauri.conf.json
    cp -r shared $out/share/worldmonitor/shared

    # Data files referenced by API handlers at runtime
    cp -r data $out/share/worldmonitor/data

    # Config files the sidecar imports
    mkdir -p $out/share/worldmonitor/src/config
    cp -r src/config/* $out/share/worldmonitor/src/config/

    # Server handler implementations (imported by sebuf gateway)
    cp -r server $out/share/worldmonitor/server

    # Runtime node_modules (needed by sidecar for @upstash/redis, etc.)
    cp -r node_modules $out/share/worldmonitor/node_modules

    # Wrapper script
    makeWrapper ${nodejs_22}/bin/node $out/bin/worldmonitor-api \
      --add-flags "$out/share/worldmonitor/src-tauri/sidecar/local-api-server.mjs"

    runHook postInstall
  '';

  # No meaningful tests to run during build
  doCheck = false;

  meta = with lib; {
    description = "World Monitor - real-time global intelligence dashboard";
    homepage = "https://github.com/koala73/worldmonitor";
    license = licenses.agpl3Only;
    maintainers = [ ];
    platforms = platforms.linux;
  };
}
