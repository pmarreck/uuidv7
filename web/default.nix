{ pkgs, wasm, wasmCli, cli }:
let
  guide = import ./elm { inherit pkgs; };
  guideTests = import ./elm/checks.nix { inherit pkgs; };
  renderer = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/pmarreck/xattr_stream/9bc6368c499c60d5c1f307ad6afacb800ba555a2/web/shared/ghostty/v1/ghostty.mjs";
    hash = "sha256-4sC0jIh7OLUTU6kNE2cW43DKs7nJf4/pnHjfZ3X5mZI=";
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
  node ${./.}/check.mjs ${wasm}/bin/uuidv7.wasm ${cli}/bin/uuidv7 ${wasmCli}/bin/uuidv7.wasm
  node ${./.}/generate.mjs ${../README.md} ${wasm}/bin/uuidv7.wasm ${../LICENSE} "$out" ${guide}/elm.min.js ${wasmCli}/bin/uuidv7.wasm
  resvg ${./icon.svg} "$out/icon.png"
  resvg --use-fonts-dir ${pkgs.dejavu_fonts}/share/fonts preview.svg "$out/preview.png"
  cp "$out/README.html" "$out/index.html"
''
