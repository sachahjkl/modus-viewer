{
  description = "modus viewer: see and drive the screen of a distant machine, under a key that its owner allows.";

  inputs = {
    self.submodules = true;
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0.2605";
    git-hooks = {
      url = "https://flakehub.com/f/cachix/git-hooks.nix/0.1";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # The toolkit that the viewer is built on: the same commit as the ext/gui_toolkit submodule (`viewertool check` says
    # so). An input, not the submodule, for the package: a github: flake comes without its submodules
    # (src/md/infrastructure/flake.md).
    gui_toolkit = {
      url = "github:sachahjkl/gui_toolkit/29e3c99f521188599abab7ab16864295dba702aa";
      flake = false;
    };
    # The source of the system: the contract of the remote display, QUIC and TLS, the cryptography module. The viewer
    # compiles them from here (src/md/infrastructure/modus_source.md). modus publishes no FlakeHub release, and the
    # viewer needs its source only, not its flake.
    modus = {
      url = "github:sachahjkl/modus/ef64efa482ceb5d5b4ca70ab61025855a5d73b9d";
      flake = false;
    };
  };

  outputs = {
    nixpkgs,
    git-hooks,
    gui_toolkit,
    modus,
    ...
  }: let
    system = "x86_64-linux";
    pkgs = nixpkgs.legacyPackages.${system};
    inherit (pkgs) lib;

    wgpu = pkgs.fetchurl {
      url = "https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/wgpu-linux-x86_64-release.zip";
      sha256 = "95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a";
    };

    # The compiler of modus: its fork of Odin at the commit that the modus flake pins (odin.version names its release).
    # The sources of modus carry the build tag `modus` of that fork, so the compiler moves with the pin of modus. It
    # links the LLVM 18 of Nixpkgs: the patch of LLVM that modus adds makes its kernel objects the same bytes twice,
    # which no build of the viewer needs. wgpu-native goes where vendor:wgpu looks for it.
    odin = pkgs.odin.overrideAttrs (old: {
      version = "dev-2026-11a";
      src = pkgs.fetchFromGitHub {
        owner = "sachahjkl";
        repo = "Odin";
        rev = "746fb85303f7740eb4116af35a994712043fc0e1";
        hash = "sha256-3a7GUKh1796AXH+Aw/VZg+CCZ1IflJW75VFe/LnyqS8=";
      };
      # The changes are commits of the fork. The patches of Nixpkgs are for raylib and for Darwin.
      patches = [];
      postPatch = "patchShebangs --build build_odin.sh";
      nativeBuildInputs = old.nativeBuildInputs ++ [pkgs.unzip];
      # No vendor library is built: the viewer imports vendor:wgpu only, whose library is wgpu-native.
      installPhase = ''
        runHook preInstall
        mkdir -p $out/bin $out/share
        cp odin $out/bin/odin
        cp -r base core vendor shared $out/share
        dest=$out/share/vendor/wgpu/lib/wgpu-linux-x86_64-release
        mkdir -p $dest
        unzip -qo ${wgpu} -d $dest
        echo 29.0.1.1 > $dest/VERSION
        # nasm: the library of modus imports assembly for its host builds.
        wrapProgram $out/bin/odin \
          --prefix PATH : ${lib.makeBinPath (with pkgs.llvmPackages_18; [bintools llvm clang lld] ++ [pkgs.nasm])} \
          --set-default ODIN_ROOT $out/share
        runHook postInstall
      '';
    });

    # What the window opens with dlopen.
    runtime = with pkgs; [
      vulkan-loader
      mesa
      libglvnd # libEGL.so.1: wgpu's GL backend, where Vulkan has no driver
      libxkbcommon
      wayland
      libx11
      libxcb
      libxcb-cursor
      fontconfig
      freetype
      dbus
    ];

    # APP_VERSION of src/main.odin
    version = let
      line = lib.findFirst (lib.hasPrefix "APP_VERSION ::") "" (lib.splitString "\n" (builtins.readFile ./src/main.odin));
    in
      builtins.head (builtins.match ''APP_VERSION :: "([^"]+)".*'' line);

    # The host tests of the protocol client and of the rules of the interface: no window, no socket, no toolkit.
    session-tests =
      pkgs.runCommand "modus-viewer-session-tests" {
        nativeBuildInputs = [odin];
      } ''
        export HOME="$TMPDIR"
        odin test ${./src/session} -collection:modus=${modus}/src/library/modus -vet -out:"$TMPDIR/session_tests"
        odin test ${./src/layout} -vet -out:"$TMPDIR/layout_tests"
        touch $out
      '';

    # The viewer, built from this tree as the release is: viewertool build release.
    modus-viewer = pkgs.stdenv.mkDerivation {
      pname = "modus-viewer";
      inherit version;
      src = lib.fileset.toSource {
        root = ./.;
        # (the toolkit is the input's)
        fileset = lib.fileset.difference ./. (lib.fileset.unions (map lib.fileset.maybeMissing [./build ./ext/gui_toolkit]));
      };
      # the toolkit where the build looks for it
      postUnpack = ''
        mkdir -p $sourceRoot/ext
        cp -r ${gui_toolkit} $sourceRoot/ext/gui_toolkit
        chmod -R u+w $sourceRoot/ext/gui_toolkit
      '';
      # the crates of the toolkit's native library, vendored: cargo makes no request
      cargoDeps = pkgs.rustPlatform.importCargoLock {lockFile = "${gui_toolkit}/native/gt/Cargo.lock";};

      nativeBuildInputs = [odin pkgs.cargo pkgs.rustc pkgs.clang pkgs.lld pkgs.autoPatchelfHook pkgs.makeWrapper];
      buildInputs = [pkgs.fontconfig pkgs.freetype pkgs.stdenv.cc.cc.lib];
      runtimeDependencies = runtime;
      # Odin links a foreign library as -l:<absolute path> with -L/, which the purity check of the linker wrapper drops
      NIX_ENFORCE_PURITY = 0;
      MODUS_SOURCE = "${modus}";

      configurePhase = ''
        runHook preConfigure
        export HOME="$TMPDIR"
        mkdir -p "$HOME/.cargo"
        cat > "$HOME/.cargo/config.toml" <<EOF
        [source.crates-io]
        replace-with = "vendored-sources"
        [source.vendored-sources]
        directory = "$cargoDeps"
        EOF
        export CARGO_NET_OFFLINE=true
        runHook postConfigure
      '';

      buildPhase = ''
        runHook preBuild
        mkdir -p build
        odin run tools/viewertool -collection:gt=ext/gui_toolkit/src -out:build/viewertool -- build release
        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall
        install -Dm755 build/modus-viewer $out/bin/modus-viewer
        # (what the window opens with dlopen, whatever the RUNPATH says: `nix run` starts it on any system with Nix)
        wrapProgram $out/bin/modus-viewer --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtime}
        install -Dm644 -t $out/share/doc/modus-viewer LICENSE README.md CHANGELOG.md
        runHook postInstall
      '';

      meta = {
        description = "See and drive the screen of a distant machine, under a key that its owner allows.";
        license = lib.licenses.mit;
        platforms = [system];
        mainProgram = "modus-viewer";
      };
    };

    preCommitCheck = git-hooks.lib.${system}.run {
      package = pkgs.prek;
      src = ./.;
      hooks = {
        alejandra.enable = true;
        deadnix.enable = true;
        statix.enable = true;
      };
    };
  in {
    packages.${system} = {
      inherit modus-viewer odin;
      default = modus-viewer;
    };
    apps.${system}.default = {
      type = "app";
      program = "${modus-viewer}/bin/modus-viewer";
    };
    checks.${system} = {
      pre-commit = preCommitCheck;
      inherit modus-viewer session-tests;
    };
    formatter.${system} = pkgs.alejandra;

    devShells.${system}.default = pkgs.mkShell {
      packages = [odin] ++ (with pkgs; [cargo rustc]) ++ preCommitCheck.enabledPackages;
      buildInputs = [pkgs.fontconfig];
      shellHook =
        preCommitCheck.shellHook
        + ''
          export LD_LIBRARY_PATH=${lib.makeLibraryPath runtime}
          # The modus source that flake.lock pins; set it to a local checkout to build against that one.
          export MODUS_SOURCE=''${MODUS_SOURCE:-${modus}}
        '';
    };
  };
}
