{ pkgs, wasm, cli }:
let
  guide = import ./elm { inherit pkgs; };
  guideTests = import ./elm/checks.nix { inherit pkgs; };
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
  node ${./.}/check.mjs ${wasm}/bin/uuidv7.wasm ${cli}/bin/uuidv7
  node ${./.}/generate.mjs ${../README.md} ${wasm}/bin/uuidv7.wasm ${../LICENSE} "$out" ${guide}/elm.min.js
  resvg ${./icon.svg} "$out/icon.png"
  resvg --use-fonts-dir ${pkgs.dejavu_fonts}/share/fonts preview.svg "$out/preview.png"
  cp "$out/README.html" "$out/index.html"
''
