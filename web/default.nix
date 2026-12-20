{ pkgs, wasm, cli }:
let
  guide = import ./elm { inherit pkgs; };
  guideTests = import ./elm/checks.nix { inherit pkgs; };
  renderer = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/pmarreck/xattr_stream/2a8de03c5ae2be483050ce973470c8e43b057d2c/web/shared/ghostty/v1/ghostty.mjs";
    hash = "sha256-3CG7IXtkSqONn3oQ4/4rXpOmhl3Pca7pR+JGvHASpv8=";
  };
  ghostty = pkgs.fetchurl {
    url = "https://registry.npmjs.org/ghostty-web/-/ghostty-web-0.4.0.tgz";
    hash = "sha256-kL9HO2x/Q6teUu6Y2CleBPscawe5KOl5VInfHoy4gC4=";
  };
in pkgs.runCommand "uuidv7-pages" {
  nativeBuildInputs = [ pkgs.nodejs pkgs.pandoc pkgs.resvg ];
  strictDeps = true;
} ''
  mkdir -p "$out" package
  test -e ${guideTests}
  tar xzf ${ghostty} package/dist/ghostty-web.umd.cjs package/LICENSE
  # Embed the same module in the standalone page and the renderer checks.
  sed 's/^export //' ${renderer} > renderer.js
  node ${./.}/check.mjs ${wasm}/bin/uuidv7.wasm ${cli}/bin/uuidv7
  node ${./.}/generate.mjs ${../README.md} ${wasm}/bin/uuidv7.wasm ${../LICENSE} "$out" ${guide}/elm.min.js
  resvg ${./icon.svg} "$out/icon.png"
  resvg --use-fonts-dir ${pkgs.dejavu_fonts}/share/fonts preview.svg "$out/preview.png"
  cp "$out/README.html" "$out/index.html"
''
