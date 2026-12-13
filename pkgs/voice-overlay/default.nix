{
  lib,
  stdenv,
  pkg-config,
  gtk3,
  gtk-layer-shell,
  cairo,
}:

stdenv.mkDerivation {
  pname = "voice-overlay";
  version = "0.1.0";

  src = ./.;

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [
    gtk3
    gtk-layer-shell
    cairo
  ];

  buildPhase = ''
    $CC -O2 -Wall $(pkg-config --cflags --libs gtk+-3.0 gtk-layer-shell-0 cairo) \
      overlay.c -o voice-overlay
  '';

  installPhase = ''
    mkdir -p $out/bin
    cp voice-overlay $out/bin/
  '';

  meta = {
    description = "Centered live preview overlay for voice-input";
    license = lib.licenses.gpl3Plus;
    mainProgram = "voice-overlay";
    platforms = lib.platforms.linux;
  };
}