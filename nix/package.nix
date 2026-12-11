# The Noctalia plugin over loomd: loom/ verbatim in share/noctalia/plugins/loom, with lib/paths.luau rewritten to name the wrappers
# below (store paths, so nothing is looked up on PATH). Without Nix, the committed paths.luau runs loom/bin/*.sh instead.
# Link share/noctalia/plugins/loom into Noctalia's plugin dir (~/.local/share/noctalia/plugins/loom) and enable barbo/loom.
# Needs a running loomd (from the loom package); the bridge only speaks its socket, so nothing of loom is built here.
{
  lib,
  stdenvNoCC,
  python3,
  coreutils,
  util-linux,
  bash,
  writeShellScript,
  version ? "1.1.0",
  src ? lib.cleanSource ../.,
}:
let
  # The bridge reads commands from a FIFO opened read-write (runStream only reads stdout, and read-write means it never sees EOF).
  runDir = ''"''${XDG_RUNTIME_DIR:?}/noctalia-loom"'';
  bridge = writeShellScript "noctalia-loom-bridge" ''
    set -eu
    run=${runDir}
    mkdir -p "$run"
    fifo=$run/cmd
    if [ ! -p "$fifo" ]; then
      rm -f "$fifo"
      ${coreutils}/bin/mkfifo -m 600 "$fifo"
    fi
    if pid=$(cat "$run/bridge.pid" 2>/dev/null) && grep -q loom-bridge "/proc/$pid/cmdline" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
    fi
    echo $$ > "$run/bridge.pid"
    exec ${python3}/bin/python3 -I @out@/share/noctalia/plugins/loom/bridge/loom-bridge.py 0<>"$fifo"
  '';
  send = writeShellScript "noctalia-loom-send" ''
    fifo=${runDir}/cmd
    [ -p "$fifo" ] || exit 1
    exec 3<>"$fifo"
    printf '%s\n' "$1" >&3
  '';
  # Toggles the plugin off and on through Noctalia's IPC, detached so it outlives the plugin it disables.
  restart = writeShellScript "noctalia-loom-restart" ''
    exec ${util-linux}/bin/setsid -f ${bash}/bin/sh -c \
      "noctalia msg plugins disable barbo/loom; sleep 1; noctalia msg plugins enable barbo/loom" >/dev/null 2>&1 </dev/null
  '';
in
stdenvNoCC.mkDerivation {
  pname = "loom-noctalia";
  inherit version src;

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    plugin=$out/share/noctalia/plugins/loom
    mkdir -p $out/share/noctalia/plugins $out/libexec/loom-noctalia
    cp -r loom $plugin
    rm -r $plugin/bin
    substitute ${bridge} $out/libexec/loom-noctalia/noctalia-loom-bridge --subst-var out
    chmod +x $out/libexec/loom-noctalia/noctalia-loom-bridge
    cat > $plugin/lib/paths.luau <<EOF
    return {
      bridge = { "$out/libexec/loom-noctalia/noctalia-loom-bridge" },
      send = { "${send}" },
      restart = { "${restart}" },
    }
    EOF
    runHook postInstall
  '';

  meta = {
    description = "Noctalia plugin for Roon zone control through Loom's loomd";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
