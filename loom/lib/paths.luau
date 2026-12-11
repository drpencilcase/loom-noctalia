--!nonstrict
-- The helper scripts the plugin runs, as argv prefixes. This default runs the copies in bin/ through sh (an install that drops the
-- exec bit still works) and finds python3, mkfifo, setsid and noctalia on PATH. The Nix package overwrites this file with
-- store-path wrappers instead.
local dir = noctalia.pluginDir() or "."

return {
  bridge = { "sh", dir .. "/bin/bridge.sh" },
  send = { "sh", dir .. "/bin/send.sh" },
  restart = { "sh", dir .. "/bin/restart.sh" },
}
