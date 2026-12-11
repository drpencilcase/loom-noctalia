--!nonstrict
-- Desktop card: album art with title, artist and transport for the selected zone, or art alone (setting art_only).

local client = require("./lib/client.luau")
local perf = require("./lib/perf.luau")

local function renderNow()
  local zone = client.selectedZone()
  local np = zone and zone.nowPlaying
  local art = noctalia.state.get("art") or {}
  local playing = client.isPlaying(zone)
  local artNode
  if art.path ~= nil and art.path ~= "" then
    artNode = ui.image({ path = art.path, width = 220, height = 220, radius = 12, fit = "cover" })
  else
    artNode = ui.column({ width = 220, height = 220, radius = 12, fill = "surface_variant", align = "center", justify = "center" }, {
      ui.glyph({ name = "disc", size = 64, color = "on_surface_variant" }),
    })
  end
  if noctalia.getConfig("art_only") == true then
    desktopWidget.render(artNode)
    return
  end
  local opacity = math.max(0, math.min(100, tonumber(noctalia.getConfig("bg_opacity")) or 75)) / 100
  desktopWidget.render(ui.column({ gap = 10, padding = 14, radius = 16, fill = "surface/" .. tostring(opacity), align = "center" }, {
    artNode,
    ui.label({ text = np and np.title or (zone and zone.name or "Loom"), fontSize = 15, fontWeight = "bold", maxLines = 1, maxWidth = 220, textAlign = "center" }),
    ui.label({ text = np and np.artist or "", color = "on_surface_variant", maxLines = 1, maxWidth = 220, textAlign = "center" }),
    ui.row({ gap = 6, justify = "center" }, {
      ui.button({ glyph = "player-skip-back", variant = "ghost", enabled = zone ~= nil and zone.isPreviousAllowed, onClick = function() client.control("previous") end }),
      ui.button({ glyph = playing and "player-pause-filled" or "player-play-filled", variant = "primary", enabled = zone ~= nil, onClick = function() client.control("playpause") end }),
      ui.button({ glyph = "player-skip-forward", variant = "ghost", enabled = zone ~= nil and zone.isNextAllowed, onClick = function() client.control("next") end }),
    }),
  }))
end

local render = perf.timed("loom card render", renderNow)

-- State changes only mark the card dirty; update() draws once per tick instead of on every bridge message (and not on idle ticks).
local dirty = false
noctalia.setUpdateInterval(250)

for _, key in ipairs({ "zones", "selected", "art" }) do
  noctalia.state.watch(key, function()
    dirty = true
  end)
end

function update()
  if dirty then
    dirty = false
    render()
  end
end

render()

function onConfigChanged()
  render()
end
