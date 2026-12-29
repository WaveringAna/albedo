{
  lib,
  stdenv,
  electron,
  web,
  iroh,
  makeWrapper,
  makeDesktopItem,
  copyDesktopItems,
  darwin,
  libicns,
}: let
  id = "systems.albedo.Desktop";
  icon = ../../web/public/icon-512.png;
in
  stdenv.mkDerivation {
    pname = "albedo-desktop";
    inherit (web) version;
    src = ../../desktop;
    dontBuild = true;
    nativeBuildInputs =
      [makeWrapper]
      ++ lib.optionals stdenv.hostPlatform.isLinux [copyDesktopItems]
      ++ lib.optionals stdenv.hostPlatform.isDarwin [darwin.sigtool libicns];

    desktopItems = lib.optionals stdenv.hostPlatform.isLinux [
      (makeDesktopItem {
        name = id;
        desktopName = "Albedo Desktop";
        genericName = "Coding workspace";
        exec = "albedo-desktop";
        icon = id;
        startupWMClass = id;
        categories = ["Development"];
      })
    ];
    installPhase =
      ''
        runHook preInstall
        mkdir -p "$out/bin"
      ''
      + (
        if stdenv.hostPlatform.isDarwin
        then ''
          bundle="$out/Applications/Albedo Desktop.app"
          mkdir -p "$out/Applications"
          cp -R "${electron}/Applications/Electron.app" "$bundle"
          chmod -R u+w "$bundle"
          resources="$bundle/Contents/Resources"
          rm -f "$resources/default_app.asar"
          app="$resources/app"
          plist="$bundle/Contents/Info.plist"
          /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${id}" \
            -c "Set :CFBundleName Albedo Desktop" -c "Set :CFBundleDisplayName Albedo Desktop" \
            -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $version" \
            -c "Set :CFBundleIconFile albedo.icns" "$plist"
          png2icns "$resources/albedo.icns" ${icon}
          makeWrapper "$bundle/Contents/MacOS/Electron" "$out/bin/albedo-desktop"
        ''
        else ''
          app="$out/share/albedo-desktop"
          install -Dm644 ${icon} "$out/share/icons/hicolor/512x512/apps/${id}.png"
          makeWrapper ${lib.getExe electron} "$out/bin/albedo-desktop" \
            --add-flags "$app"
        ''
      )
      + ''
        mkdir -p "$app"
        cp main.js preload.js iroh.js titlebar.css package.json "$app/"
        cp ${lib.getExe iroh} "$app/albedo-iroh"
        cp ${icon} "$app/icon.png"
        cp -R ${web} "$app/web"
      ''
      + lib.optionalString stdenv.hostPlatform.isDarwin ''
        codesign --force --sign - --preserve-metadata=entitlements "$bundle"
      ''
      + ''
        runHook postInstall
      '';
    dontFixup = stdenv.hostPlatform.isDarwin;
    meta = {
      description = "Desktop workspace for the Albedo coding agent";
      inherit (web.meta) license platforms;
      mainProgram = "albedo-desktop";
    };
  }
