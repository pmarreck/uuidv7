{ pkgs }:
let
  rev = "e847b1792e4ebeab56bbdd3c4432c43632c28b23";
  fetch = name: hash: pkgs.fetchurl {
    inherit hash;
    url = "https://raw.githubusercontent.com/pmarreck/xattr_stream/${rev}/web/shared/ghostty/v1/${name}";
  };
in {
  source = fetch "LineEditor.elm" "sha256-+H6eCpHD1NW6vtiRHkPFMDZdXzPGyyDT5eCYjaQPxmc=";
  license = fetch "LICENSE" "sha256-Iz258IS7MCPDDBtGWsLOo6GMHKr2vEVcyrMWx/IxYnY=";
}
