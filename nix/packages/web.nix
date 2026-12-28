{
  lib,
  buildNpmPackage,
  irohWeb,
  webDigest,
}:
# The browser client: one static Vite build of web/. `albedo web` serves it
# for the daemon on this machine, and a static host serves the same files for
# pairing.
let
  openapiSpec = lib.fileset.toSource {
    root = ../../docs;
    fileset = ../../docs/openapi.yaml;
  };
in
  buildNpmPackage {
    pname = "albedo-web";
    version = "1.0.0";
    src = lib.fileset.toSource {
      root = ../../web;
      fileset = lib.fileset.unions [
        ../../web/package.json
        ../../web/package-lock.json
        ../../web/index.html
        ../../web/artifact-frame
        ../../web/public
        ../../web/svelte.config.js
        ../../web/tsconfig.json
        ../../web/vite.config.ts
        ../../web/src
        ../../web/scripts/apigen.mjs
        ../../web/scripts/site-policy.mjs
      ];
    };
    npmDepsHash = "sha256-swkpyrza0lVcdktPT74154jG+gJi05qCzB+qgaAZwkc=";
    env = {
      ALBEDO_IROH_WEB = toString irohWeb;
      ALBEDO_OPENAPI_SPEC = "${openapiSpec}/openapi.yaml";
    };
    preBuild = ''
      cp ${webDigest}/api-digest.gen.ts src/lib/api-digest.gen.ts
      node scripts/apigen.mjs
    '';
    installPhase = ''
      runHook preInstall
      cp -R dist "$out"
      runHook postInstall
    '';
    meta = {
      description = "canvas web client for the albedo coding agent";
      license = with lib.licenses; [agpl3Only classpathException20];
      platforms = lib.platforms.unix;
    };
  }
