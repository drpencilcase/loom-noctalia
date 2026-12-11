--!nonstrict
-- Bar widget: the DMS plugin's now-playing pill. A leading icon (note, disc, album art or none), "title • artist" at one
-- of four widths, then play-pause and next in the bar colour. Click opens the player panel, middle click plays/pauses, scroll steps the volume.
-- Shown even while idle or disconnected (dimmed) unless "Show when idle" is off; the panel has the restart button.
-- A vertical bar gets the DMS vertical pill: the icon and the play button, where middle click is previous and right click next.

local client = require("./lib/client.luau")
local perf = require("./lib/perf.luau")

local TEXT_WIDTH = { ["0"] = 0, ["1"] = 120, ["2"] = 180, ["3"] = 240 }

-- Marquee, in characters: ui.* cannot measure text, so the window is the width over an estimated bar-font advance (generous, so it never clips).
local CHAR_PX = 8
local STEP_TICKS = 3 -- one character every 300 ms
local HOLD_TICKS = 20 -- 2 s at each end, as the DMS pill holds
local marquee = { text = "", offset = 0, dir = 1, hold = HOLD_TICKS, tick = 0, scrolling = false }

local function chars(text)
  local out = {}
  for _, code in utf8.codes(text) do
    table.insert(out, utf8.char(code))
  end
  return out
end

-- The visible slice of `text` for a box of `width` px; long text scrolls back and forth while `animate` (a track is playing).
local function marqueeText(text, width, animate)
  local list = chars(text)
  local window = math.max(4, math.floor(width / CHAR_PX))
  if text ~= marquee.text then
    marquee.text, marquee.offset, marquee.dir, marquee.hold, marquee.tick = text, 0, 1, HOLD_TICKS, 0
  end
  marquee.scrolling = animate and #list > window
  if not marquee.scrolling then
    marquee.offset = 0
    return text
  end
  marquee.max = #list - window
  return table.concat(list, "", marquee.offset + 1, marquee.offset + window)
end

-- Advances the marquee by one tick; true when the visible slice changed.
local function stepMarquee()
  if not marquee.scrolling then
    return false
  end
  if marquee.hold > 0 then
    marquee.hold -= 1
    return false
  end
  marquee.tick += 1
  if marquee.tick < STEP_TICKS then
    return false
  end
  marquee.tick = 0
  marquee.offset += marquee.dir
  if marquee.offset >= marquee.max then
    marquee.offset, marquee.dir, marquee.hold = marquee.max, -1, HOLD_TICKS
  elseif marquee.offset <= 0 then
    marquee.offset, marquee.dir, marquee.hold = 0, 1, HOLD_TICKS
  end
  return true
end

-- Primary while ANY zone plays, not only the selected one: the pill is the house's "is Loom playing" light.
local function anyZonePlaying()
  for _, z in ipairs(client.zones()) do
    if z.state == "playing" then
      return true
    end
  end
  return false
end

local hoverKey = nil

local function setHover(key)
  return function(state)
    if state == "true" then
      hoverKey = key
    elseif hoverKey == key then
      hoverKey = nil
    end
    render()
  end
end

local function pillText(np)
  if np == nil then
    return ""
  end
  local fmt = noctalia.getConfig("pill_format")
  if fmt == "title" or np.artist == "" then
    return np.title
  elseif fmt == "artist-title" then
    return np.artist .. " – " .. np.title
  end
  return np.title .. " • " .. np.artist
end

-- The Roon wordmark (Simple Icons, CC0; the DMS plugin's RoonGlyph), as an SVG in the theme colour: ui.image cannot tint, so one file
-- per colour is written to the data dir, then reused.
local ROON_PATH = "M3.29045 9.19816c.138-.02376.23432-.17068.23432-.32064a.31246.31246 0 0 0-.18305-.299s-.0877-.05976-.5772-.05976C1.05931 8.51876 0 9.59844 0 11.3365v3.79832a.35555.35555 0 0 0 .71104 0v-3.79832c0-1.37753.84717-2.1881 2.1359-2.1362.08608.00351.3352.0243.4435-.00213zm17.89042-.69322c-1.64076 0-2.8316 1.19085-2.8316 2.83161v3.79832a.35555.35555 0 1 0 .71103 0v-3.79832c0-1.22151.89185-2.10808 2.12057-2.10808 1.22158 0 2.10815.88657 2.10815 2.10808v3.79832a.35549.35549 0 1 0 .71098 0v-3.79832c0-1.64076-1.18557-2.8316-2.81913-2.8316Zm-6.89807 0c-1.83654 0-3.3305 1.57798-3.3305 3.51768 0 1.91213 1.49402 3.4678 3.3305 3.4678 1.84333 0 3.34306-1.55567 3.34306-3.4678 0-1.9397-1.49967-3.51768-3.34306-3.51768zm2.61953 3.51768c0 1.53385-1.17514 2.78167-2.61953 2.78167-1.44438 0-2.61953-1.24788-2.61953-2.78167 0-1.56136 1.17515-2.83161 2.61953-2.83161 1.44439 0 2.61953 1.27024 2.61953 2.83161zM6.87328 8.50494c-1.83654 0-3.33063 1.57798-3.33063 3.51768 0 1.91213 1.49409 3.4678 3.33063 3.4678 1.84334 0 3.343-1.55567 3.343-3.4678 0-1.9397-1.49966-3.51768-3.343-3.51768zm2.61947 3.51768c0 1.53385-1.17514 2.78167-2.61953 2.78167-1.44438 0-2.61953-1.24788-2.61953-2.78167 0-1.56136 1.17515-2.83161 2.61953-2.83161 1.44439 0 2.61953 1.27024 2.61953 2.83161z"
-- Roon's app icon (selfh.st icons, the half-disc and bars), same treatment.
local ROON_ICON_PATH = "M278.5.1V512c-91.1-3.1-163.3-40.7-214.1-116.4-55.8-83.2-55.9-192.8-1.4-278C117.9 31.6 209.5-2 278.5.1m32.1 31.6h25.2v447.5h-25.2zm102.6 64h25.1v319.6h-25.1zm-51.4 255.6V159.9h25.3v191.4zm102.5-64v-63.6h25.4v63.6z"
local LOGOS = {
  roon = { name = "roon-logo", viewBox = "-0.6 8.2 25.2 7.6", path = ROON_PATH },
  roon_icon = { name = "roon-icon", viewBox = "0 0 512 512", path = ROON_ICON_PATH },
}
local logoFiles = {}

local function roonLogo(kind, role)
  local logo = LOGOS[kind]
  local hex = noctalia.getColor(role)
  if type(hex) ~= "string" or string.sub(hex, 1, 1) ~= "#" then
    return nil
  end
  local rgb = string.sub(hex, 2, 7)
  local id = logo.name .. "-" .. rgb
  if logoFiles[id] ~= nil then
    return logoFiles[id]
  end
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    return nil
  end
  local file = dir .. "/" .. id .. ".svg"
  if not noctalia.fileExists(file) then
    noctalia.writeFile(file, '<svg xmlns="http://www.w3.org/2000/svg" viewBox="' .. logo.viewBox .. '"><path fill="#' .. rgb .. '" d="' .. logo.path .. '"/></svg>')
  end
  logoFiles[id] = file
  return file
end

local function leadingIcon(playing)
  local kind = noctalia.getConfig("pill_icon")
  if kind == "none" then
    return nil
  elseif kind == "roon" or kind == "roon_icon" then
    local file = roonLogo(kind, playing and "primary" or "on_surface")
    if file ~= nil then
      local wide = kind == "roon"
      return ui.image({ key = "icon", path = file, width = wide and 36 or 16, height = wide and 11 or 16, fit = "contain" })
    end
  elseif kind == "note" then
    return ui.glyph({ key = "icon", name = "music", size = 18, color = playing and "primary" or nil })
  elseif kind == "art" then
    local art = noctalia.state.get("art")
    if type(art) == "table" and art.path ~= nil and art.path ~= "" then
      return ui.image({ key = "icon", path = art.path, width = 20, height = 20, radius = 4, fit = "cover" })
    end
    return ui.glyph({ key = "icon", name = "disc", size = 18 })
  end
  return ui.glyph({ key = "icon", name = "disc", size = 18, color = playing and "primary" or nil })
end

-- A circular hit target; the DMS pill uses 20 px side buttons that tint on hover and a 24 px filled play button.
local function roundButton(key, size, glyph, glyphSize, fill, color, enabled, action)
  return ui.row({
    key = key,
    width = size,
    height = size,
    radius = size / 2,
    align = "center",
    justify = "center",
    fill = fill or (hoverKey == key and enabled and "on_surface/0.12" or nil),
    opacity = enabled and 1 or 0.3,
    onHover = setHover(key),
    onClick = enabled and action or nil,
  }, { ui.glyph({ name = glyph, size = glyphSize, color = color }) })
end

-- Play/pause and next only, in the bar's own colour, 20 % under the DMS pill's 20 px buttons and 12 px glyphs.
local BUTTON = 16
local GLYPH = 10

local function playButton(playing)
  return roundButton("pp", BUTTON, playing and "player-pause-filled" or "player-play-filled", GLYPH, nil, nil, true, function()
    client.control("playpause")
  end)
end

local function renderNow()
  local zone = client.selectedZone()
  local status = noctalia.state.get("status") or {}
  local np = zone and zone.nowPlaying
  local playing = client.isPlaying(zone)
  local hasTrack = np ~= nil and zone.state ~= "stopped"
  local showIdle = noctalia.getConfig("show_idle") ~= false
  -- Dimmed until the bridge is paired with the Core, so a stalled bridge shows on the bar instead of hiding the pill.
  local paired = status.state == "paired"

  if not hasTrack and not showIdle then
    barWidget.setVisible(false)
    return
  end
  barWidget.setVisible(true)

  -- Text only while the selected zone is actually playing; paused, stopped or unpaired, the pill is the icon and buttons, the track in the tooltip.
  local text = pillText(playing and np or nil)

  local icon = leadingIcon(anyZonePlaying())
  local children = {}

  if barWidget.isVertical() then
    if icon then
      table.insert(children, icon)
    end
    table.insert(children, playButton(playing))
    barWidget.render(ui.column({ key = "root", gap = 4, align = "center", opacity = paired and 1 or 0.5 }, children))
  else
    if icon then
      table.insert(children, icon)
    end
    local width = TEXT_WIDTH[noctalia.getConfig("pill_size") or "2"] or 180
    if width > 0 and text ~= "" then
      local animate = playing and noctalia.getConfig("scroll_text") ~= false
      table.insert(children, ui.label({ key = "text", text = marqueeText(text, width, animate), maxLines = 1, maxWidth = width }))
    else
      marquee.scrolling = false
    end
    if noctalia.getConfig("show_controls") ~= false then
      local canNext = hasTrack and zone.isNextAllowed == true
      table.insert(children, playButton(playing))
      table.insert(children, roundButton("next", BUTTON, "player-skip-forward-filled", GLYPH, nil, nil, canNext, function()
        client.control("next")
      end))
    end
    barWidget.render(ui.row({ key = "root", gap = 4, align = "center", opacity = paired and 1 or 0.5 }, children))
  end

  local tip = { { "Zone", zone and zone.name or "none" } }
  if hasTrack then
    table.insert(tip, { "Track", np.title })
    if np.artist ~= "" then
      table.insert(tip, { "Artist", np.artist })
    end
    if np.album ~= "" then
      table.insert(tip, { "Album", np.album })
    end
  else
    table.insert(tip, { "Loom", status.message ~= "" and status.message or (status.state or "") })
  end
  barWidget.setTooltip(tip)
end

render = perf.timed("loom pill render", renderNow)

-- The bridge republishes zones on every change; state updates only mark the pill dirty and update() draws once per tick (hover renders at once).
local dirty = false
noctalia.setUpdateInterval(100)

function update()
  if stepMarquee() then
    dirty = true
  end
  if dirty then
    dirty = false
    render()
  end
end

for _, key in ipairs({ "zones", "selected", "status", "art" }) do
  noctalia.state.watch(key, function()
    dirty = true
  end)
end

render()

function onClick()
  if noctalia.getConfig("click_action") == "loom" then
    client.openLoom()
  else
    noctalia.togglePanel(client.PANEL)
  end
end

function onMiddleClick()
  if barWidget.isVertical() then
    client.control("previous")
  else
    client.control("playpause")
  end
end

function onRightClick()
  if barWidget.isVertical() then
    client.control("next")
  else
    client.control("playpause")
  end
end

local lastTrackScroll = 0

function onScroll(axis, steps)
  if axis ~= "vertical" then
    return
  end
  local action = noctalia.getConfig("scroll_action") or "volume"
  if action == "none" then
    return
  elseif action == "track" then
    -- One skip per gesture: a wheel notch or a touchpad swipe reports several steps, and skipping is not something to repeat by accident.
    local now = noctalia.nowMs()
    if now - lastTrackScroll > 400 then
      client.control(steps < 0 and "previous" or "next")
    end
    lastTrackScroll = now
    return
  end
  local dir = steps < 0 and 1 or -1
  for _ = 1, math.abs(steps) do
    client.volumeStep(client.selectedZone(), dir, noctalia.getConfig("scroll_volume_step"))
  end
end
