{
  lib,
  stdenv,
  fetchurl,
  dpkg,
  asar,
  autoPatchelfHook,
  makeWrapper,
  wrapGAppsHook3,
  alsa-lib,
  at-spi2-atk,
  at-spi2-core,
  atk,
  cairo,
  cups,
  dbus,
  expat,
  ffmpeg,
  gdk-pixbuf,
  glib,
  gtk3,
  libappindicator-gtk3,
  libdrm,
  libgbm,
  libGL,
  libnotify,
  libpulseaudio,
  libsecret,
  libuuid,
  libva,
  libx11,
  libxcb,
  libxcomposite,
  libxcursor,
  libxdamage,
  libxext,
  libxfixes,
  libxi,
  libxkbcommon,
  libxrandr,
  libxrender,
  libxscrnsaver,
  libxshmfence,
  libxtst,
  mesa,
  nspr,
  nss,
  pango,
  pciutils,
  pipewire,
  systemd,
  vulkan-loader,
  xdg-utils,
}:
stdenv.mkDerivation rec {
  pname = "storyboarder";
  version = "3.0.0";

  src = fetchurl {
    url = "https://github.com/wonderunit/storyboarder/releases/download/v${version}/Storyboarder-${version}-linux-amd64.deb";
    hash = "sha256-YU3J971ClBdI+XVoEHvxtMaXh4hoRC7pDa2efBhig84=";
  };

  nativeBuildInputs = [
    dpkg
    asar
    autoPatchelfHook
    makeWrapper
    wrapGAppsHook3
  ];

  buildInputs = [
    stdenv.cc.cc.lib
    alsa-lib
    at-spi2-atk
    at-spi2-core
    atk
    cairo
    cups
    dbus
    expat
    gdk-pixbuf
    glib
    gtk3
    libdrm
    libgbm
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxrandr
    nspr
    nss
    pango
  ];

  runtimeDependencies = map lib.getLib [
    libappindicator-gtk3
    libGL
    libnotify
    libpulseaudio
    libsecret
    libuuid
    libva
    libxcursor
    libxi
    libxrender
    libxscrnsaver
    libxshmfence
    libxtst
    mesa
    pciutils
    pipewire
    systemd
    vulkan-loader
  ];

  appendRunpaths = ["/run/opengl-driver/lib"];

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;
  dontWrapGApps = true;

  installPhase = ''
    runHook preInstall

    dpkg-deb -x "$src" .

    # Upstream v3.0.0 Linux release was packaged on macOS and bundles
    # @ffmpeg-installer/darwin-x64 instead of linux-x64, breaking startup
    # ffmpeg detection and video/animatic export. Patch app.asar to use
    # Nix's ffmpeg directly, drop the unused macOS binary, and disable
    # electron-updater (cannot self-update a read-only Nix store install).
    asar extract opt/Storyboarder/resources/app.asar app-unpacked
    cat > app-unpacked/node_modules/@ffmpeg-installer/ffmpeg/index.js <<EOF
    'use strict';
    module.exports = {
      path: '${lib.getExe ffmpeg}',
      version: '${ffmpeg.version}',
      url: 'https://ffmpeg.org'
    };
    EOF
    cat > app-unpacked/src/js/auto-updater.js <<'EOF'
    'use strict';
    exports.init = () => {};
    EOF
    rm -rf app-unpacked/node_modules/@ffmpeg-installer/darwin-x64
    rm -rf opt/Storyboarder/resources/app.asar opt/Storyboarder/resources/app.asar.unpacked
    asar pack app-unpacked opt/Storyboarder/resources/app.asar
    rm -rf app-unpacked

    # chrome-sandbox cannot be SUID in the Nix store
    rm -f opt/Storyboarder/chrome-sandbox

    mkdir -p "$out/lib/storyboarder" "$out/bin" "$out/share"
    cp -a opt/Storyboarder/. "$out/lib/storyboarder/"
    cp -a usr/share/icons "$out/share/"
    cp -a usr/share/applications "$out/share/"

    substituteInPlace "$out/share/applications/storyboarder.desktop" \
      --replace-fail "Exec=/opt/Storyboarder/storyboarder %U" "Exec=storyboarder %U"

    runHook postInstall
  '';

  postFixup = ''
    makeWrapper "$out/lib/storyboarder/storyboarder" "$out/bin/storyboarder" \
      "''${gappsWrapperArgs[@]}" \
      --prefix PATH : "${lib.makeBinPath [ffmpeg xdg-utils]}" \
      --prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath runtimeDependencies}" \
      --add-flags "--no-sandbox"
  '';

  meta = {
    description = "The fastest way to visualize your story with storyboards and animatics";
    homepage = "https://github.com/wonderunit/storyboarder";
    downloadPage = "https://github.com/wonderunit/storyboarder/releases";
    license = lib.licenses.unfree;
    platforms = ["x86_64-linux"];
    mainProgram = "storyboarder";
  };
}
