{
  lib,
  rustPlatform,
  fetchgit,
  fetchurl,
  gzip,
  makeBinaryWrapper,
  pipewire,
  wtype,
  libnotify,
  procps,
  wl-clipboard,
  voice-overlay,
}:

let
  # tinyasr does runtime SIMD dispatch (is_x86_feature_detected!), so no
  # compile-time -C target-feature flags are needed; AVX2/FMA are used on the
  # X390's CPU automatically.
  #
  # Upstream ships only a Rust library (no CLI/daemon), so this package owns
  # the small front-end binary and pulls the library from the pinned commit.
  tinyasr = fetchgit {
    url = "https://github.com/dkaraush/tinyasr";
    rev = "70ba462fabf7683f1da0252f8223a94396aca4f6";
    sparseCheckout = [
      "Cargo.toml"
      "LICENSE"
      "src"
    ];
    hash = "sha256-Ob24OPh9rh0mZVPdIwGccdPAAdl20RWC8RORmQDYNT0=";
  };

  # The models are stored gzipped upstream; tinyasr reads them uncompressed.
  model = {
    asr = fetchurl {
      url = "https://raw.githubusercontent.com/dkaraush/tinyasr/70ba462fabf7683f1da0252f8223a94396aca4f6/models/en-ru-uk.tzf.gz";
      hash = "sha256-UhXU5skLnBGfEmeGLYODO6W26pwoxd9Ovv5CZeJvL1M=";
    };
    para = fetchurl {
      url = "https://raw.githubusercontent.com/dkaraush/tinyasr/70ba462fabf7683f1da0252f8223a94396aca4f6/models/tinypar.tpar.gz";
      hash = "sha256-6LNSErQ/1nPef9hs7YE/5EorEmEypSscOU0ifgSRf0w=";
    };
    vad = fetchurl {
      url = "https://raw.githubusercontent.com/dkaraush/tinyasr/70ba462fabf7683f1da0252f8223a94396aca4f6/models/silero_vad.onnx.gz";
      hash = "sha256-T0/QlPfQWoUtA3xcGQyR/SwLhwR/T3iNpjrXMi5/vBM=";
    };
  };

  runtimePath = lib.makeBinPath [
    pipewire
    wtype
    libnotify
    procps
    wl-clipboard
    voice-overlay
  ];
in
rustPlatform.buildRustPackage {
  pname = "voice-input";
  version = "0.1.0";

  src = ./.;

  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [
    gzip
    makeBinaryWrapper
  ];

  # `src` is this directory; the library source is copied in only at build time
  # so the repository does not vendor a second copy of upstream.
  postPatch = ''
    cp -r ${tinyasr} tinyasr
    chmod -R u+w tinyasr
  '';

  env = {
    VOICE_INPUT_MODEL_DIR = "${placeholder "out"}/share/voice-input/models";
    # The VM this was developed in has little RAM; keep rustc single-threaded.
    CARGO_BUILD_JOBS = "1";
  };

  postInstall = ''
    mkdir -p $out/share/voice-input/models
    gzip -dc ${model.asr} > $out/share/voice-input/models/en-ru-uk.tzf
    gzip -dc ${model.para} > $out/share/voice-input/models/tinypar.tpar
    gzip -dc ${model.vad} > $out/share/voice-input/models/silero_vad.onnx

    wrapProgram $out/bin/voice-input \
      --prefix PATH : ${runtimePath}
  '';

  meta = {
    description = "Local voice input for Wayland (tinyasr daemon, wtype injection)";
    homepage = "https://github.com/dkaraush/tinyasr";
    license = lib.licenses.gpl3Plus;
    mainProgram = "voice-input";
    platforms = [ "x86_64-linux" ];
  };
}
