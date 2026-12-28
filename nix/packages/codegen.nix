{
  lib,
  pkgs,
  gleam,
  gleam-openapi,
  apigen,
}: let
  repo = ../..;
  openapiSpec = "${
    lib.fileset.toSource {
      root = repo + "/docs";
      fileset = repo + "/docs/openapi.yaml";
    }
  }/openapi.yaml";

  mkGleamWire = {
    pkgPath,
    specRel,
    scriptRel,
    outRel,
    isFile ? false,
  }: let
    src = lib.fileset.toSource {
      root = repo;
      fileset = lib.fileset.unions [
        (repo + "/${specRel}")
        (repo + "/${scriptRel}")
      ];
    };
    safeName = builtins.replaceStrings ["/"] ["-"] pkgPath;
  in
    pkgs.runCommand "albedo-codegen-${safeName}" {
      nativeBuildInputs = [gleam-openapi gleam pkgs.python315 pkgs.gnused pkgs.gnugrep pkgs.diffutils];
    } ''
      export HOME="$TMPDIR/home"
      mkdir -p "$HOME" work
      cp -R ${src}/. work/
      chmod -R u+w work
      mkdir -p "work/${pkgPath}/${
        if isFile
        then builtins.dirOf outRel
        else outRel
      }"
      (cd work && bash "${scriptRel}")
      ${
        if isFile
        then ''
          mkdir -p "$out/${builtins.dirOf outRel}"
          cp "work/${pkgPath}/${outRel}" "$out/${outRel}"
        ''
        else ''
          mkdir -p "$out/${outRel}"
          cp -R "work/${pkgPath}/${outRel}/." "$out/${outRel}/"
        ''
      }
    '';

  gleamWire = {
    "packages/albedo_wire" = mkGleamWire {
      pkgPath = "packages/albedo_wire";
      specRel = "docs/openapi.yaml";
      scriptRel = "packages/albedo_wire/generate.sh";
      outRel = "src";
    };
    "extensions/bedrock" = mkGleamWire {
      pkgPath = "extensions/bedrock";
      specRel = "extensions/bedrock/bedrock_converse.openapi.yaml";
      scriptRel = "extensions/bedrock/generate.sh";
      outRel = "src/albedo_ext_bedrock/generated";
    };
    "extensions/discord" = mkGleamWire {
      pkgPath = "extensions/discord";
      specRel = "extensions/discord/discord.openapi.yaml";
      scriptRel = "extensions/discord/generate.sh";
      outRel = "src/albedo_ext_discord/generated/discord_api";
    };
    "extensions/honcho" = mkGleamWire {
      pkgPath = "extensions/honcho";
      specRel = "extensions/honcho/honcho.openapi.yaml";
      scriptRel = "extensions/honcho/generate.sh";
      outRel = "src/albedo_ext_honcho/generated/v3";
    };
    "extensions/macos_messages" = mkGleamWire {
      pkgPath = "extensions/macos_messages";
      specRel = "extensions/macos_messages/bridge.openapi.yaml";
      scriptRel = "extensions/macos_messages/generate.sh";
      outRel = "src/albedo_ext_macos_messages/generated";
    };
    "extensions/mcp" = mkGleamWire {
      pkgPath = "extensions/mcp";
      specRel = "extensions/mcp/mcp_client.openapi.yaml";
      scriptRel = "extensions/mcp/generate.sh";
      outRel = "src/albedo_ext_mcp/generated/protocol";
    };
    "extensions/mistral" = mkGleamWire {
      pkgPath = "extensions/mistral";
      specRel = "extensions/mistral/mistral.openapi.yaml";
      scriptRel = "extensions/mistral/generate.sh";
      outRel = "src/albedo_ext_mistral/generated";
    };
    "packages/albedo_anthropic" = mkGleamWire {
      pkgPath = "packages/albedo_anthropic";
      specRel = "packages/albedo_anthropic/anthropic.openapi.yaml";
      scriptRel = "packages/albedo_anthropic/generate.sh";
      outRel = "src/albedo_anthropic/generated";
    };
    "packages/albedo_gemini" = mkGleamWire {
      pkgPath = "packages/albedo_gemini";
      specRel = "packages/albedo_gemini/gemini.openapi.yaml";
      scriptRel = "packages/albedo_gemini/generate.sh";
      outRel = "src/albedo_gemini/generated";
    };
    "packages/albedo_openai" = mkGleamWire {
      pkgPath = "packages/albedo_openai";
      specRel = "packages/albedo_openai/openai.openapi.yaml";
      scriptRel = "packages/albedo_openai/generate.sh";
      outRel = "src/albedo_openai/generated";
    };
    "packages/albedo_questions" = mkGleamWire {
      pkgPath = "packages/albedo_questions";
      specRel = "packages/albedo_questions/compat.openapi.yaml";
      scriptRel = "packages/albedo_questions/generate.sh";
      outRel = "src/albedo_questions/generated/compat.gleam";
      isFile = true;
    };
    "apps/albedo" = mkGleamWire {
      pkgPath = "apps/albedo";
      specRel = "apps/albedo/src/albedo/agent/acp_client/acp_client.openapi.yaml";
      scriptRel = "apps/albedo/src/albedo/agent/acp_client/generate.sh";
      outRel = "src/albedo/agent/acp_client/generated/wire";
    };
  };

  goProtocol =
    pkgs.runCommand "albedo-codegen-go-protocol" {
      nativeBuildInputs = [apigen pkgs.go_1_27];
    } ''
      export HOME="$TMPDIR/home"
      export GOCACHE="$TMPDIR/go-build"
      mkdir -p "$HOME" "$GOCACHE" "$out"
      albedo-apigen -spec ${openapiSpec} -only go -out "$out"
    '';

  gleamDigest =
    pkgs.runCommand "albedo-codegen-gleam-digest" {
      nativeBuildInputs = [apigen];
    } ''
      mkdir -p "$out"
      albedo-apigen -spec ${openapiSpec} -only gleam-digest -out "$out"
    '';

  webDigest =
    pkgs.runCommand "albedo-codegen-web-digest" {
      nativeBuildInputs = [apigen];
    } ''
      mkdir -p "$out"
      albedo-apigen -spec ${openapiSpec} -only web-digest -out "$out"
    '';
in {
  inherit gleamWire goProtocol gleamDigest webDigest;
}
