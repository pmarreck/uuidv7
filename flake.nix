{
  description = "uuidv7 — RFC 9562 UUIDv7 in LuaJIT: true-nanosecond, strictly monotonic, with a single-threaded UDS daemon";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    let
      selection = builtins.readFile ./CANONICAL_IMPL;
      canonical =
        if selection == "zig" || selection == "zig\n" then "zig"
        else if selection == "luajit" || selection == "luajit\n" then "luajit"
        else throw "CANONICAL_IMPL must contain zig or luajit";
    in
    {
      # services.uuidv7.enable = true runs the machine-wide service (Linux, systemd).
      nixosModules.default = import ./nix/module.nix { inherit self; };
    } // flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        # LuaJIT is the only runtime dependency (ffi + bit are built in).
        runtimeTools = [ pkgs.luajit ];
        # Tools the test suites shell out to (jq validates the JSONL log).
        testTools = with pkgs; [ bashInteractive coreutils gnugrep jq ];
        # Zig 0.16 builds the pure core, its C ABI library and the uuidv7z C CLI.
        zig = pkgs.zig_0_16;

        luaCli = pkgs.stdenv.mkDerivation {
          pname = "uuidv7";
          version = "0.2.0";
          src = ./.;
          nativeBuildInputs = [ pkgs.makeWrapper ];
          buildInputs = runtimeTools;
          dontBuild = true;
          installPhase = ''
            runHook preInstall
            mkdir -p $out/bin $out/lib $out/share/uuidv7/tests
            cp bin/uuidv7 $out/bin/uuidv7
            cp lib/*.lua $out/lib/
            cp tests/uuidv7_test $out/share/uuidv7/tests/uuidv7_test
            chmod +x $out/bin/uuidv7
            patchShebangs $out/bin/uuidv7
            # The CLI, client, and daemon all require modules from $out/lib.
            wrapProgram $out/bin/uuidv7 --set LUA_PATH "$out/lib/?.lua;;"
            # systemd units for the machine-wide service (used by nixosModules.default).
            mkdir -p $out/lib/systemd/system
            cp contrib/systemd/uuidv7.socket contrib/systemd/uuidv7.service $out/lib/systemd/system/
            substituteInPlace $out/lib/systemd/system/uuidv7.service \
              --replace-fail /usr/local/bin/uuidv7 $out/bin/uuidv7
            runHook postInstall
          '';
          meta = with pkgs.lib; {
            description = "RFC 9562 UUIDv7 generator + UDS daemon (LuaJIT)";
            license = licenses.mit;
            platforms = platforms.unix;
            mainProgram = "uuidv7";
          };
        };
        # Portable products: static musl on Linux, the native target on macOS.
        zigTarget = {
          x86_64-linux = "x86_64-linux-musl";
          aarch64-linux = "aarch64-linux-musl";
        }.${system} or "native";

        zigSource = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [ ./build.zig ./build.zig.zon ./src ./include ./c ./contrib/systemd ];
        };
        # uuidv7z: Zig core + C ABI library + C CLI, built by build.zig.
        mkZigCli = profile: target: pkgs.stdenv.mkDerivation {
          pname = "uuidv7-zig";
          version = "0.2.0";
          src = zigSource;
          nativeBuildInputs = [ zig ];
          dontConfigure = true;
          dontInstall = true;
          dontStrip = target != zigTarget;
          dontPatchELF = target != zigTarget;
          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
            ${pkgs.lib.optionalString pkgs.stdenv.isDarwin "unset NIX_CFLAGS_COMPILE NIX_LDFLAGS"}
            jobs=()
            if [ "$NIX_BUILD_CORES" -gt 0 ]; then jobs=(-j"$NIX_BUILD_CORES"); fi
            zig build "''${jobs[@]}" -Doptimize=${profile} -Dtarget=${target} --prefix "$out"
            ${pkgs.lib.optionalString (pkgs.lib.hasSuffix "-linux-musl" target) ''
              mkdir -p "$out/lib/systemd/system"
              cp contrib/systemd/uuidv7.{socket,service} "$out/lib/systemd/system/"
              substituteInPlace "$out/lib/systemd/system/uuidv7.service" \
                --replace-fail /usr/local/bin/uuidv7 "$out/bin/uuidv7"
            ''}
            runHook postBuild
          '';
          meta = with pkgs.lib; {
            description = "RFC 9562 UUIDv7: pure Zig core, C ABI library and C CLI";
            license = licenses.mit;
            platforms = platforms.unix;
            mainProgram = "uuidv7";
          };
        };
        zigCli = mkZigCli "ReleaseFast" zigTarget;
        zigCliDebug = mkZigCli "Debug" zigTarget;
        wasm = mkZigCli "ReleaseSmall" "wasm32-freestanding";
        wasmCli = mkZigCli "ReleaseSmall" "wasm32-wasi";
        pages = import ./web { inherit pkgs wasm wasmCli; cli = zigCli; };
        defaultCli = if canonical == "zig" then zigCli else luaCli;
        benchmarks = pkgs.runCommand "uuidv7-benchmarks" {
          nativeBuildInputs = [ pkgs.luajit (if pkgs.stdenv.isLinux then zig else pkgs.stdenv.cc) ];
        } ''
          mkdir -p "$out/bin" "$out/lib"
          # Match the Linux archive's musl target and static executable model.
          ${if pkgs.stdenv.isLinux then ''
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
            compiler=(zig cc -target ${zigTarget} -static)
          '' else ''
            compiler=("$CC")
          ''}
          "''${compiler[@]}" -std=c11 -O3 -Wall -Wextra -Werror -I${zigCli}/include \
            ${./bench/uuidv7_bench.c} ${zigCli}/lib/libuuidv7.a -o "$out/bin/uuidv7-bench-zig"
          cp ${./lib/uuidv7_core.lua} "$out/lib/uuidv7_core.lua"
          install -m755 ${./bench/uuidv7_bench} "$out/bin/uuidv7-bench-luajit"
          patchShebangs "$out/bin/uuidv7-bench-luajit"
        '';
        zigTests = pkgs.runCommand "uuidv7z-unit-tests" { nativeBuildInputs = [ zig ]; } ''
          export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
          cd ${zigSource}
          ${pkgs.lib.optionalString pkgs.stdenv.isDarwin "unset NIX_CFLAGS_COMPILE NIX_LDFLAGS"}
          for mode in Debug ReleaseFast; do
            zig build test -Doptimize="$mode" -Dtarget=${zigTarget} --summary none
            echo "Zig core unit tests passed ($mode)"
          done
          touch "$out"
        '';

        # Mechatron Prime CI builds this on every push (x86_64-linux); it runs ./test,
        # the full suite INCLUDING the daemon black-box test, so cross-platform breakage
        # (sockaddr_un, O_NONBLOCK, accept() flag inheritance, etc.) is caught here.
        fullTests = pkgs.runCommand "uuidv7-test" {
          nativeBuildInputs = runtimeTools ++ testTools
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.systemd ];
          UUIDV7Z = "${zigCli}/bin/uuidv7";
          UUIDV7_ZIG_LIB = "${zigCli}/lib/libuuidv7${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
          uuidv7zUnitTests = zigTests;
          readmePages = pages;
        } ''
            cp -r ${./.} work
            chmod -R u+w work
            cd work
            patchShebangs bin tests test
            export HOME="$TMPDIR"
            export PATH="$PWD/bin:$PATH"
            export LUA_PATH="$PWD/lib/?.lua;;"
            export UUIDV7_TEST_FILE="$PWD/tests/uuidv7_test"
            export UUIDV7_SILENCE_INSECURE_RANDOM=1
            test -e "$uuidv7zUnitTests"
            bash ./test   # the single complete entry point (every suite)
            # Check the benchmark workloads, with no speed threshold in CI.
            ${benchmarks}/bin/uuidv7-bench-zig 50000
            ${benchmarks}/bin/uuidv7-bench-luajit 50000
            touch $out
        '';
      in pkgs.lib.recursiveUpdate {
        packages.default = defaultCli;
        packages.pages = pages;
        packages.benchmarks = benchmarks;
        checks.guide = import ./web/elm { inherit pkgs; };
        checks.elm = import ./web/elm/checks.nix { inherit pkgs; };
        packages.uuidv7-wasm = wasm;
        packages.uuidv7-wasm-cli = wasmCli;
        packages.uuidv7 = defaultCli;
        packages.uuidv7-zig = zigCli;
        packages.uuidv7-zig-debug = zigCliDebug;
        packages.uuidv7-luajit = luaCli;
        packages.uuidv7-zig-mswin-amd64 = mkZigCli "ReleaseFast" "x86_64-windows-gnu";
        packages.uuidv7-test = fullTests;
        checks.uuidv7-test = fullTests;
        checks.uuidv7z-unit = zigTests;

        devShells.default = pkgs.mkShell {
          # systemd-socket-activate drives the socket-activation suite on Linux.
          packages = runtimeTools ++ testTools ++ [ zig pkgs.file ]
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.systemd ];
        };
      } (pkgs.lib.optionalAttrs (system == "x86_64-linux") {
        # The Windows toolchain for real-host test runs (./test-windows): a static
        # LuaJIT executable needing no lua51.dll. The check inspects the binary
        # itself rather than trusting the build flags.
        packages.luajit-windows-x86_64 =
          let
            static = pkgs.pkgsCross.mingwW64.luajit.overrideAttrs (old: {
              makeFlags = old.makeFlags ++ [ "BUILDMODE=static" ];
            });
          in pkgs.runCommand "luajit-windows-x86_64" { } ''
            mkdir -p $out/bin
            cp -L ${static}/bin/luajit $out/bin/luajit.exe
          '';
        checks.luajit-windows-x86_64 = pkgs.runCommand "luajit-windows-x86_64-check"
          { nativeBuildInputs = [ pkgs.file pkgs.binutils ]; } ''
            exe=${self.packages.${system}.luajit-windows-x86_64}/bin/luajit.exe
            desc=$(file -b "$exe")
            echo "$desc"
            case "$desc" in "PE32+ executable"*console*x86-64*) ;; *) echo "not a PE32+ x86-64 console executable"; exit 1 ;; esac
            dlls=$(objdump -p "$exe" | sed -n 's/^[[:space:]]*DLL Name: //p' | tr 'A-Z' 'a-z' | sort -u | tr '\n' ' ')
            echo "imports: $dlls"
            [ "$dlls" = "kernel32.dll msvcrt.dll " ] || { echo "unexpected DLL imports"; exit 1; }
            touch $out
          '';
        # A NixOS VM with services.uuidv7 enabled (needs KVM on the builder).
        checks.service-vm = import ./nix/service_vm_test.nix { inherit self pkgs; };
      }));
}
