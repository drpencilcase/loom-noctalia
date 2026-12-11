--!nonstrict
-- Control-center tile: play/pause for the selected zone; right click opens the player panel.

local client = require("./lib/client.luau")

local function render()
  local zone = client.selectedZone()
  local np = zone and zone.nowPlaying
  shortcut.setLabel(np and client.truncate(np.title, 24) or "Loom")
  shortcut.setIcon("player-pause", "player-play")
  shortcut.setActive(client.isPlaying(zone))
  shortcut.setEnabled(zone ~= nil)
end

for _, key in ipairs({ "zones", "selected" }) do
  noctalia.state.watch(key, function()
    render()
  end)
end

render()

function onClick()
  client.control("playpause")
end

function onRightClick()
  client.openPanel("playing")
end
