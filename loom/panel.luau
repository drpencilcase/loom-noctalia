--!nonstrict
-- The player panel: five tabs over the selected zone. Playing (art, waveform seek, transport, radio and queue chips, volume), Lyrics (synced,
-- click a line to seek), Queue (play from here), Browse (search, play) and Zones (select, transfer).
-- Opened by the bar widget or `noctalia msg panel-open barbo/loom:player <playing|lyrics|queue|browse|zones>`.

local client = require("./lib/client.luau")
local perf = require("./lib/perf.luau")

local TABS = {
  { id = "playing", glyph = "disc", label = "Playing" },
  { id = "lyrics", glyph = "microphone-2", label = "Lyrics" },
  { id = "queue", glyph = "list-numbers", label = "Queue" },
  { id = "browse", glyph = "album", label = "Browse" },
  { id = "zones", glyph = "device-speaker", label = "Zones" },
}

local isOpen = false
local tab = "playing"
local thumbs = {}
local dragging = {}

local render
local browsePageId = nil -- the browse request the open page answers; nil until Browse is first shown
local requestRender

local browseLoad

-- Local art path for a list row, fetched on first sight; re-renders when it lands. thumbs[k] is the path once fetched,
-- else the time (ms) before which not to try again: a fetch in flight, or one that failed (retried after RETRY_MS).
-- A row without a URL is not remembered at all, so the same key with a URL in a later reply is fetched.
local RETRY_MS = 30000
local function thumb(imageKey, url, size)
  if imageKey == nil or imageKey == "" or url == nil or url == "" then
    return nil
  end
  local cacheKey = imageKey .. "@" .. tostring(size)
  local hit = thumbs[cacheKey]
  if type(hit) == "string" then
    return hit
  end
  local now = noctalia.nowMs()
  if type(hit) == "number" and now < hit then
    return nil
  end
  thumbs[cacheKey] = now + RETRY_MS
  client.art(imageKey, client.resize(url, size), size, function(path)
    if path ~= nil then
      thumbs[cacheKey] = path
      if isOpen then
        requestRender()
      end
    end
  end)
  return nil
end

local function artBox(path, size, radius)
  if path ~= nil and path ~= "" then
    return ui.image({ path = path, width = size, height = size, radius = radius, fit = "cover" })
  end
  return ui.column({ width = size, height = size, radius = radius, fill = "surface_variant", align = "center", justify = "center" }, {
    ui.glyph({ name = "disc", size = math.floor(size / 2.5), color = "on_surface_variant" }),
  })
end

-- Tabs -----------------------------------------------------------------------------------------------------------------

local function header(zone)
  local tabs = {}
  -- As the DMS popout's tab bar: tabs sharing the width (flexGrow; a fixed width is not grown), the icon over a small label, an accent
  -- bar under the open one.
  local showLabels = noctalia.getConfig("tab_labels") ~= false
  for _, t in ipairs(TABS) do
    local on = t.id == tab
    table.insert(tabs, ui.column({
      key = "tab-" .. t.id, flexGrow = 1, gap = 3, align = "center", paddingV = 4, radius = 8, tooltip = not showLabels and t.label or nil,
      onClick = function()
        tab = t.id
        if tab == "browse" and browsePageId == nil then
          browseLoad(false)
          return
        end
        render()
      end,
    }, {
      ui.glyph({ name = t.glyph, size = 20, color = on and "primary" or "on_surface_variant" }),
      ui.label({ text = t.label, fontSize = 12, maxLines = 1, fontWeight = on and "bold" or nil, color = on and "primary" or "on_surface_variant",
        visible = showLabels }),
      ui.box({ width = 28, height = 3, radius = 1.5, fill = on and "primary" or nil }),
    }))
  end
  local status = noctalia.state.get("status") or {}
  local sub = zone and zone.name or (status.message ~= "" and status.message or "No zone")
  return ui.column({ gap = 10 }, {
    ui.row({ align = "center", gap = 8 }, {
      -- The selected zone's Roon icon, as on the Zones tab; the disc while there is no zone.
      ui.glyph({ name = zone and client.zoneGlyph(zone.iconKey or "") or "disc", size = 18, color = "primary" }),
      ui.column({ flexGrow = 1, gap = 0 }, {
        ui.label({ text = "Loom", fontSize = 15, fontWeight = "bold" }),
        ui.label({ text = sub, color = "on_surface_variant", maxLines = 1 }),
      }),
      ui.button({ glyph = "external-link", variant = "ghost", tooltip = "Open Loom", onClick = function() client.openLoom() end }),
      ui.button({ glyph = "refresh", variant = "ghost", tooltip = "Reconnect to loomd",
        enabled = status.state ~= "restarting", onClick = function() client.restart() end }),
      ui.button({ glyph = "x", variant = "ghost", onClick = function() panel.close() end }),
    }),
    ui.row({ gap = 0 }, tabs),
    ui.separator({ thickness = 1, color = "outline_variant" }),
  })
end

local function volumeRows(zone)
  local rows = {}
  for _, out in ipairs(zone.outputs or {}) do
    local v = out.volume
    if v ~= nil and v.min ~= nil and v.max ~= nil then
      local value = dragging[out.outputId] or v.value or v.min
      table.insert(rows, ui.row({ key = "vol-" .. out.outputId, gap = 8, align = "center" }, {
        ui.button({
          glyph = v.isMuted and "volume-off" or "volume", variant = "ghost", controlSize = "sm",
          tooltip = out.name, onClick = function() client.send({ type = "mute", outputId = out.outputId, how = "toggle" }) end,
        }),
        ui.slider({
          min = v.min, max = v.max, step = v.step or 1, value = value, controlSize = "sm", flexGrow = 1,
          onChange = function(val)
            dragging[out.outputId] = tonumber(val)
          end,
          onDragEnd = function(val)
            local target = tonumber(val) or dragging[out.outputId]
            dragging[out.outputId] = nil
            if target ~= nil then
              client.send({ type = "volume", outputId = out.outputId, how = "absolute", value = target })
            end
          end,
        }),
        ui.label({ text = tostring(math.floor((value or 0) + 0.5)), width = 34, textAlign = "end", color = "on_surface_variant" }),
      }))
      if #(zone.outputs or {}) > 1 then
        table.insert(rows, ui.label({ key = "voln-" .. out.outputId, text = out.name, color = "on_surface_variant", fontSize = 11 }))
      end
    end
  end
  return rows
end

-- Spectrum seek bar: Roon's waveform of the track as hairline bars growing from the centre line, as the DMS popout draws it: the played
-- part in the accent colour, the rest a faint tint of it, and a playhead line between them.
-- nil when the style is Flat or the Core has no waveform for the track (not analysed yet, streaming), and the slider is drawn instead.
local WAVE_HEIGHT = 34

local function waveformSeek(zone, position, length)
  if noctalia.getConfig("seek_style") == "flat" then
    return nil
  end
  local wave = noctalia.state.get("waveform") or {}
  local bars = wave.zoneId == zone.zoneId and wave.bars or nil
  if bars == nil or #bars == 0 then
    return nil
  end
  local n = #bars
  local played = position / length
  local nodes = {}
  local headDone = false
  for i, b in ipairs(bars) do
    local isPlayed = (i - 0.5) / n <= played
    if not isPlayed and not headDone then
      headDone = true
      table.insert(nodes, ui.box({ key = "head", width = 3, height = WAVE_HEIGHT, radius = 1.5, fill = "primary" }))
    end
    table.insert(nodes, ui.box({
      key = "w" .. i, flexGrow = 1, height = math.max(2, math.floor(b * WAVE_HEIGHT * 0.9)),
      fill = isPlayed and "primary" or "primary/0.3",
    }))
  end
  return ui.row({ key = "wave", gap = 1, align = "center", height = WAVE_HEIGHT }, nodes)
end

local function seekSlider(zone, shown, extra)
  local props = {
    min = 0, max = zone.nowPlaying.length, step = 1, value = shown, controlSize = "sm", enabled = zone.isSeekAllowed,
    onChange = function(val)
      -- The host also reports the value a re-render set; only a value the user moved to is a drag.
      local v = tonumber(val)
      if v ~= nil and math.abs(v - shown) >= 1 then
        dragging.seek = v
        dragging.seekAt = noctalia.nowMs()
        requestRender()
      end
    end,
    onDragEnd = function(val)
      local target = tonumber(val) or dragging.seek
      dragging.seek = nil
      if target ~= nil then
        client.send({ type = "seek", how = "absolute", seconds = math.floor(target) })
      end
    end,
  }
  for k, v in pairs(extra or {}) do
    props[k] = v
  end
  return ui.slider(props)
end

-- Graphs and boxes only report clicks, not presses or drags, so in Spectrum style the seek slider is laid over the whole waveform, all but
-- transparent: a negative gap stacks it on the waveform in the layout itself (as noctalia-media-capsule stacks its hover graph), so it takes
-- click and drag where it is drawn, and the waveform shows the position it is dragged to.
local function seekControl(zone, shown, length)
  local wave = waveformSeek(zone, shown, length)
  if wave == nil then
    return seekSlider(zone, shown)
  end
  return ui.column({ key = "seek", gap = -WAVE_HEIGHT, height = WAVE_HEIGHT }, {
    wave,
    seekSlider(zone, shown, { key = "seek-overlay", height = WAVE_HEIGHT, opacity = 0.02 }),
  })
end

-- A pill-shaped toggle under the transport, like the DMS popout's "Roon Radio" and "N in queue".
local function chip(key, glyph, text, on, action)
  return ui.row({
    key = key, gap = 6, align = "center", paddingH = 12, paddingV = 5, radius = 14,
    fill = on and "secondary_container" or nil, border = on and nil or "outline_variant", borderWidth = on and 0 or 1,
    onClick = action,
  }, {
    ui.glyph({ name = glyph, size = 14, color = on and "on_secondary_container" or "on_surface_variant" }),
    ui.label({ text = text, fontSize = 12, color = on and "on_secondary_container" or "on_surface_variant" }),
  })
end

-- The cover fills the height the rest of the Playing tab leaves, so the tab fits the 660 px panel without scrolling. ui.* cannot measure,
-- so the rest is counted: ART_FIT is the size that fits with tab labels, the waveform and one volume row without a name (measured), and
-- each other layout gives back or takes what its parts are taller or shorter by.
local ART_FIT = 221
local function artSize(zone, length)
  local size = ART_FIT
  if noctalia.getConfig("tab_labels") == false then
    size += 16 -- icon-only tabs
  end
  local wave = noctalia.state.get("waveform") or {}
  local hasWave = noctalia.getConfig("seek_style") ~= "flat" and wave.zoneId == zone.zoneId and #(wave.bars or {}) > 0
  if zone.nowPlaying == nil or length <= 0 then
    size += 62 -- no seek bar or times
  elseif not hasWave then
    size += 14 -- the slider is lower than the waveform
  end
  local outputs = 0
  for _, out in ipairs(zone.outputs or {}) do
    if out.volume ~= nil and out.volume.min ~= nil and out.volume.max ~= nil then
      outputs += 1
    end
  end
  if outputs == 0 then
    size += 44
  elseif outputs > 1 then
    size -= 26 + (outputs - 1) * 70 -- each output's row and its name
  end
  return math.max(120, math.min(300, size))
end

local function playingTab(zone)
  if zone == nil then
    local status = noctalia.state.get("status") or {}
    return ui.column({ flexGrow = 1, align = "center", justify = "center", gap = 8 }, {
      ui.glyph({ name = "plug-connected-x", size = 40, color = "on_surface_variant" }),
      ui.label({ text = status.message ~= "" and status.message or "No Roon zone yet", color = "on_surface_variant", textAlign = "center", maxWidth = 380 }),
      ui.button({ glyph = "refresh", text = "Restart", variant = "outline", enabled = status.state ~= "restarting",
        onClick = function() client.restart() end }),
    })
  end
  local np = zone.nowPlaying
  local art = noctalia.state.get("art") or {}
  local playing = client.isPlaying(zone)
  local settings = zone.settings or {}
  local pos = noctalia.state.get("position")
  local position = (pos and pos.zoneId == zone.zoneId) and pos.position or (np and np.position or 0)
  -- A drag only holds the slider while it is live: onDragEnd can be missed (pointer released outside the panel), so a stale one expires.
  if dragging.seek ~= nil and noctalia.nowMs() - (dragging.seekAt or 0) > 2000 then
    dragging.seek = nil
  end
  position = dragging.seek or position
  local length = np and np.length or 0
  local shown = math.min(position, length)

  local loopGlyph = settings.loop == "loop_one" and "repeat-once" or (settings.loop == "loop" and "repeat" or "repeat-off")
  local children = {
    ui.row({ justify = "center" }, { artBox(art.path, artSize(zone, length), 14) }),
    ui.column({ gap = 2, align = "center" }, {
      ui.label({ text = np and np.title or "Nothing playing", fontSize = 16, fontWeight = "bold", maxLines = 2, maxWidth = 400, textAlign = "center" }),
      ui.label({ text = np and np.artist or "", color = "on_surface_variant", maxLines = 1, maxWidth = 400, textAlign = "center" }),
      ui.label({ text = np and np.album or "", color = "on_surface_variant", fontSize = 11, maxLines = 1, maxWidth = 400, textAlign = "center" }),
    }),
  }
  if np ~= nil and length > 0 then
    table.insert(children, ui.column({ gap = 2 }, {
      seekControl(zone, shown, length),
      ui.row({ justify = "space_between" }, {
        ui.label({ text = client.fmtTime(position), color = "on_surface_variant", fontSize = 11 }),
        ui.label({ text = dragging.seek ~= nil and client.fmtTime(dragging.seek) or "", color = "primary", fontSize = 11 }),
        ui.label({ text = client.fmtTime(length), color = "on_surface_variant", fontSize = 11 }),
      }),
    }))
  end
  table.insert(children, ui.row({ justify = "center", align = "center", gap = 10 }, {
    ui.button({ glyph = "arrows-shuffle", variant = settings.shuffle and "secondary" or "ghost", tooltip = "Shuffle",
      onClick = function() client.send({ type = "settings", shuffle = not settings.shuffle }) end }),
    ui.button({ glyph = "player-skip-back", variant = "ghost", enabled = zone.isPreviousAllowed, onClick = function() client.control("previous") end }),
    ui.button({ glyph = playing and "player-pause-filled" or "player-play-filled", variant = "primary", controlSize = "lg",
      onClick = function() client.control("playpause") end }),
    ui.button({ glyph = "player-skip-forward", variant = "ghost", enabled = zone.isNextAllowed, onClick = function() client.control("next") end }),
    ui.button({ glyph = loopGlyph, variant = settings.loop ~= "disabled" and settings.loop ~= nil and "secondary" or "ghost", tooltip = "Repeat",
      onClick = function() client.send({ type = "settings", loop = "next" }) end }),
  }))
  local info = noctalia.state.get("info") or {}
  if info.zoneId ~= zone.zoneId then
    info = {}
  end
  local chips = {
    chip("radio", "radio", info.radioRunning and info.radioSeed ~= "" and client.truncate("Radio: " .. info.radioSeed, 28) or "Roon Radio",
      settings.autoRadio == true, function() client.send({ type = "settings", autoRadio = not settings.autoRadio }) end),
  }
  if (info.queueRemaining or 0) > 0 then
    table.insert(chips, chip("inqueue", "playlist", tostring(info.queueRemaining) .. " in queue", false, function()
      tab = "queue"
      render()
    end))
  end
  table.insert(children, ui.row({ justify = "center", gap = 8 }, chips))
  for _, row in ipairs(volumeRows(zone)) do
    table.insert(children, row)
  end
  return ui.scroll({ flexGrow = 1, gap = 12 }, children)
end

-- Lyrics: synced lines follow playback (the current one highlighted and kept in view) and seek on click; unsynced ones are plain text.
local function lyricsTab(zone)
  local ly = noctalia.state.get("lyrics") or {}
  local lines = (zone ~= nil and ly.zoneId == zone.zoneId) and ly.lines or {}
  if zone == nil or zone.nowPlaying == nil or #lines == 0 then
    return ui.column({ flexGrow = 1, align = "center", justify = "center", gap = 8 }, {
      ui.glyph({ name = "microphone-2-off", size = 36, color = "on_surface_variant" }),
      ui.label({ text = zone and zone.nowPlaying and "No lyrics for this track" or "Nothing playing", color = "on_surface_variant" }),
    })
  end
  local pos = noctalia.state.get("position")
  local position = (pos and pos.zoneId == zone.zoneId) and pos.position or (zone.nowPlaying.position or 0)
  local current = 0
  if ly.synced then
    for i, l in ipairs(lines) do
      if l.t <= position + 0.5 then
        current = i
      else
        break
      end
    end
  end
  local rows = {}
  for i, l in ipairs(lines) do
    local isCur = i == current
    local text = l.text ~= "" and l.text or "♪"
    table.insert(rows, ui.row({
      key = "ly-" .. i, justify = "center", paddingV = 4, radius = 8,
      onClick = ly.synced and zone.isSeekAllowed and function()
        client.send({ type = "seek", how = "absolute", seconds = math.floor(l.t) })
      end or nil,
    }, {
      ui.label({
        text = text, fontSize = isCur and 17 or 15, fontWeight = isCur and "bold" or nil, textAlign = "center", maxWidth = 400,
        color = isCur and "primary" or ((ly.synced and i < current) and "on_surface_variant/0.6" or "on_surface_variant"),
      }),
    }))
  end
  local credit = {}
  if (ly.author or "") ~= "" then
    table.insert(credit, ly.author)
  end
  if (ly.publisher or "") ~= "" then
    table.insert(credit, "(" .. ly.publisher .. ")")
  end
  table.insert(rows, ui.label({
    key = "ly-credit", fontSize = 11, color = "on_surface_variant/0.7", textAlign = "center", maxWidth = 400,
    text = (ly.synced and "" or "Unsynced lyrics · ") .. (#credit > 0 and (table.concat(credit, " ") .. " · ") or "") .. "Lyrics from " .. (ly.source ~= "" and ly.source or "Roon"),
  }))
  return ui.scroll({ key = "lyrics", flexGrow = 1, gap = 2, revealKey = current > 0 and ("ly-" .. current) or nil }, rows)
end

local function queueTab(zone)
  local queue = noctalia.state.get("queue") or {}
  local items = (zone ~= nil and queue.zoneId == zone.zoneId) and queue.items or {}
  if #items == 0 then
    return ui.column({ flexGrow = 1, align = "center", justify = "center" }, {
      ui.label({ text = zone and "The queue is empty" or "No zone selected", color = "on_surface_variant" }),
    })
  end
  -- Roon's queue header: "N tracks remaining (m:ss)", the time from the playing position on, and its clear link.
  local info = noctalia.state.get("info") or {}
  if info.zoneId ~= zone.zoneId then
    info = {}
  end
  local pos = noctalia.state.get("position")
  local position = (pos and pos.zoneId == zone.zoneId) and pos.position or 0
  local remaining = info.queueRemaining or #items
  local left = math.max(0, (info.queueSecondsRemaining or 0) - position)
  local headerText = (remaining == 1 and "1 track remaining" or (tostring(remaining) .. " tracks remaining")) ..
    (left > 0 and (" · " .. client.fmtTime(left)) or "")
  local rows = {
    ui.row({ key = "q-header", align = "center", gap = 8, paddingH = 8, paddingV = 2 }, {
      ui.label({ text = headerText, color = "on_surface_variant", fontSize = 12, flexGrow = 1 }),
      ui.button({ key = "q-clear", glyph = "clear-all", text = info.clearLabel ~= "" and info.clearLabel or "Clear", variant = "ghost",
        controlSize = "sm", visible = (info.clearLabel or "") ~= "", onClick = function() client.send({ type = "queue_clear" }) end }),
    }),
  }
  for i, item in ipairs(items) do
    table.insert(rows, ui.row({
      key = "q-" .. tostring(item.queueItemId), gap = 10, align = "center", paddingH = 8, paddingV = 6, radius = 10,
      fill = i == 1 and "primary/0.12" or nil,
      onClick = function() client.send({ type = "play_from_here", queueItemId = item.queueItemId }) end,
      tooltip = "Play from here",
    }, {
      artBox(thumb(item.imageKey, item.artUrl, 96), 40, 6),
      ui.column({ flexGrow = 1, gap = 0 }, {
        ui.label({ text = item.title, maxLines = 1, fontWeight = i == 1 and "bold" or nil }),
        ui.label({ text = item.subtitle, color = "on_surface_variant", fontSize = 11, maxLines = 1 }),
      }),
      ui.label({ text = item.length > 0 and client.fmtTime(item.length) or "", color = "on_surface_variant", fontSize = 11 }),
    }))
  end
  return ui.scroll({ flexGrow = 1, gap = 2 }, rows)
end

-- Browse: an Explore tree like Roon's (Library, Playlists, My Live Radio, Genres, Qobuz) drilling into albums, artists, genres and
-- playlists. The bridge builds every page from loomd (see Browser in loom-bridge.py) and sends it again as it fills in; the panel keeps
-- the stack of pages for back / home and the breadcrumb. Rows open their page on click, or play when they have none; the ⋮ button
-- (and a detail page's header) has Roon's play actions.

local ROOT = { kind = "root", title = "Explore" }
local stack = { ROOT }
local page = nil -- the bridge's page for the top of the stack
local expanded = nil -- row whose play actions (⋮) are open

function browseLoad(refresh)
  page = nil
  expanded = nil
  browsePageId = client.request("panel", { type = "browse", page = stack[#stack], refresh = refresh or nil })
  render()
end

local function browseGo(p)
  table.insert(stack, p)
  browseLoad(false)
end

noctalia.state.watch("page", function(msg)
  if type(msg) == "table" and msg.id == browsePageId then
    page = msg
    requestRender()
  end
end)

-- The launcher opens an album, artist or playlist here: Explore, then that page.
noctalia.state.watch("browseOpen", function(req)
  if type(req) == "table" and type(req.page) == "table" then
    stack = { ROOT, req.page }
    tab = "browse"
    browseLoad(false)
  end
end)

local function browsePlay(desc, how)
  client.send({ type = "browse_play", play = desc, how = how or "now" })
end

-- Roon's play actions, as far as each kind of thing has them.
local function playActions(desc)
  local via = desc.via
  if via == "station" then
    return { { id = "now", label = "Play station" } }
  elseif via == "genre" then
    return { { id = "now", label = "Start radio" } }
  elseif via == "albumTrack" or via == "playlistTrack" then
    return { { id = "now", label = "Play from here" }, { id = "next", label = "Add next" }, { id = "queue", label = "Add to queue" },
      { id = "radio", label = "Start radio" } }
  end
  return { { id = "now", label = "Play now" }, { id = "shuffle", label = "Shuffle" }, { id = "next", label = "Add next" },
    { id = "queue", label = "Add to queue" }, { id = "radio", label = "Start radio" } }
end

local function menuButton(key, desc)
  return ui.button({ key = key .. "-menu", glyph = "dots-vertical", variant = expanded == key and "secondary" or "ghost", controlSize = "sm",
    tooltip = "Play actions", onClick = function()
      expanded = expanded ~= key and key or nil
      render()
    end })
end

local ACTION_GLYPH = { now = "player-play", shuffle = "arrows-shuffle", next = "corner-down-right", queue = "playlist-add",
  radio = "radio" }

local function actionGlyph(desc, id)
  if desc.via == "station" or desc.via == "genre" then
    return "radio"
  end
  return ACTION_GLYPH[id] or "player-play"
end

-- A row's play actions, opened by its ⋮: icon buttons with the action as tooltip, under the row on the right.
local function inlineActions(key, desc)
  local buttons = {}
  for _, a in ipairs(playActions(desc)) do
    table.insert(buttons, ui.button({
      key = key .. "-" .. a.id, glyph = actionGlyph(desc, a.id), variant = "ghost", controlSize = "sm", tooltip = a.label,
      onClick = function()
        expanded = nil
        browsePlay(desc, a.id)
        render()
      end,
    }))
  end
  return ui.row({ key = key .. "-actions", gap = 2, justify = "end", paddingH = 8 }, buttons)
end

local function browseRow(item, key, out)
  local leading
  if item.kind == "nav" then
    leading = ui.column({ width = 40, height = 40, radius = 8, fill = "surface_variant", align = "center", justify = "center" }, {
      ui.glyph({ name = item.glyph or "folder", size = 18, color = "on_surface_variant" }),
    })
  elseif item.number ~= nil and (item.imageKey or "") == "" then
    leading = ui.label({ text = tostring(item.number), width = 22, textAlign = "end", color = "on_surface_variant", fontSize = 12 })
  else
    leading = artBox(thumb(item.imageKey, item.artUrl, 96), 40, item.kind == "artist" and 20 or 6)
  end
  local children = {
    leading,
    ui.column({ flexGrow = 1, gap = 0 }, {
      ui.label({ text = item.title or "", maxLines = 1 }),
      ui.label({ text = item.subtitle or "", color = "on_surface_variant", fontSize = 11, maxLines = 1, visible = (item.subtitle or "") ~= "" }),
    }),
  }
  if (item.length or 0) > 0 then
    table.insert(children, ui.label({ text = client.fmtTime(item.length), color = "on_surface_variant", fontSize = 11 }))
  end
  if item.play ~= nil then
    table.insert(children, menuButton(key, item.play))
  end
  if item.open ~= nil then
    table.insert(children, ui.glyph({ name = "chevron-right", size = 16, color = "on_surface_variant" }))
  end
  table.insert(out, ui.row({
    key = key, gap = 10, align = "center", paddingH = 8, paddingV = 4, radius = 10,
    onClick = function()
      if item.open ~= nil then
        browseGo(item.open)
      elseif item.play ~= nil then
        browsePlay(item.play, "now")
      end
    end,
  }, children))
  if expanded == key and item.play ~= nil then
    table.insert(out, inlineActions(key, item.play))
  end
end

-- Album, artist, playlist and genre pages: art, names and the play buttons.
local function detailHeader(p)
  local kind = stack[#stack].kind
  local buttons = {}
  if p.play ~= nil then
    local radioOnly = p.play.via == "genre"
    table.insert(buttons, ui.button({ key = "hdr-play", glyph = radioOnly and "radio" or "player-play-filled", text = p.playLabel or "Play",
      variant = "primary", controlSize = "sm", onClick = function() browsePlay(p.play, "now") end }))
    if not radioOnly then
      for _, a in ipairs(playActions(p.play)) do
        if a.id ~= "now" then
          table.insert(buttons, ui.button({ key = "hdr-" .. a.id, glyph = actionGlyph(p.play, a.id), variant = "ghost", controlSize = "sm",
            tooltip = a.label, onClick = function() browsePlay(p.play, a.id) end }))
        end
      end
    end
  end
  local subtitle = ui.label({ text = p.subtitle or "", color = p.artistOpen and "primary" or "on_surface_variant", maxLines = 1,
    visible = (p.subtitle or "") ~= "" })
  if p.artistOpen ~= nil then
    subtitle = ui.row({ key = "hdr-artist", onClick = function() browseGo(p.artistOpen) end, tooltip = "Go to artist" }, { subtitle })
  end
  local rows = {
    ui.row({ key = "hdr", gap = 12, align = "center" }, {
      artBox(thumb(p.imageKey, p.artUrl, 192), 88, kind == "artist" and 44 or 10),
      ui.column({ flexGrow = 1, gap = 2 }, {
        ui.label({ text = p.title or "", fontSize = 16, fontWeight = "bold", maxLines = 2 }),
        subtitle,
        ui.label({ text = p.detail or "", color = "on_surface_variant", fontSize = 11, maxLines = 1, visible = (p.detail or "") ~= "" }),
        ui.row({ gap = 4, align = "center", visible = #buttons > 0 }, buttons),
      }),
    }),
  }
  return rows
end

-- Breadcrumb: one segment per page below Explore (the home button goes there), each but the last a link back to its page; deeper than
-- three, the last two after "…". At the top it is just the page's title.
local function goTo(depth)
  while #stack > depth do
    table.remove(stack)
  end
  browseLoad(false)
end

local function breadcrumb()
  local shown = {}
  local first = #stack == 1 and 1 or 2
  for i = first, #stack do
    if #stack - first < 3 or i >= #stack - 1 then
      table.insert(shown, i)
    elseif shown[#shown] ~= 0 then
      table.insert(shown, 0) -- the elided middle
    end
  end
  local parts = {}
  for n, i in ipairs(shown) do
    if n > 1 then
      table.insert(parts, ui.label({ key = "bc-sep" .. n, text = "›", color = "on_surface_variant" }))
    end
    if i == 0 then
      table.insert(parts, ui.label({ key = "bc-gap", text = "…", color = "on_surface_variant" }))
    else
      local isLast = i == #stack
      local title = (isLast and page ~= nil and (page.title or "") ~= "") and page.title or (stack[i].title or "")
      local label = ui.label({ text = title, maxLines = 1, maxWidth = isLast and 200 or 110, fontWeight = isLast and "bold" or nil,
        color = isLast and "on_surface" or "primary" })
      if isLast then
        table.insert(parts, ui.row({ key = "bc" .. i }, { label }))
      else
        table.insert(parts, ui.row({ key = "bc" .. i, radius = 6, paddingH = 3, tooltip = "Go to " .. title,
          onClick = function() goTo(i) end }, { label }))
      end
    end
  end
  return ui.row({ key = "breadcrumb", flexGrow = 1, gap = 4, align = "center", clip = true }, parts)
end

local function browseTab()
  local atRoot = #stack == 1
  local loading = page == nil or page.loading
  local rows = {}
  if page ~= nil then
    local kind = stack[#stack].kind
    if kind == "album" or kind == "artist" or kind == "playlist" or kind == "genre" then
      for _, r in ipairs(detailHeader(page)) do
        table.insert(rows, r)
      end
    end
    for si, section in ipairs(page.sections or {}) do
      if #(section.items or {}) > 0 then
        if (section.title or "") ~= "" then
          table.insert(rows, ui.label({ key = "sec-" .. si, text = section.title, fontWeight = "bold", color = "primary", fontSize = 12 }))
        end
        for i, item in ipairs(section.items) do
          browseRow(item, "r" .. si .. "-" .. i, rows)
        end
      end
    end
    if page.more then
      table.insert(rows, ui.row({ key = "more", justify = "center" }, {
        ui.button({ text = "Load more", variant = "outline", controlSize = "sm",
          onClick = function() client.send({ type = "browse_more", id = browsePageId }) end }),
      }))
    end
  end
  local hasItems = false
  for _, sec in ipairs(page and page.sections or {}) do
    hasItems = hasItems or #(sec.items or {}) > 0
  end
  if not hasItems then
    local text = loading and "Loading…" or (page.error or page.empty or "Nothing here")
    table.insert(rows, ui.label({ key = "empty", text = text, color = "on_surface_variant" }))
  end
  return ui.column({ flexGrow = 1, gap = 8 }, {
    ui.row({ align = "center", gap = 2 }, {
      ui.button({ glyph = "home", variant = "ghost", controlSize = "sm", enabled = not atRoot, tooltip = "Explore",
        onClick = function()
          stack = { ROOT }
          browseLoad(false)
        end }),
      ui.button({ glyph = "arrow-left", variant = "ghost", controlSize = "sm", enabled = not atRoot, tooltip = "Back",
        onClick = function()
          table.remove(stack)
          browseLoad(false)
        end }),
      breadcrumb(),
      ui.label({ text = "loading…", color = "on_surface_variant", fontSize = 11, visible = loading and hasItems }),
      ui.button({ glyph = "refresh", variant = "ghost", controlSize = "sm", tooltip = "Reload", onClick = function() browseLoad(true) end }),
    }),
    ui.input({ key = "search", placeholder = "Search Roon library", controlSize = "sm",
      onSubmit = function(q)
        q = noctalia.string.trim(q or "")
        if q ~= "" then
          browseGo({ kind = "search", query = q, title = "“" .. q .. "”" })
        end
      end }),
    ui.scroll({ key = "browse-" .. tostring(browsePageId), flexGrow = 1, gap = 2 }, rows),
  })
end

-- Zones: one card per zone, as in the DMS popout: the playing art (else the zone's Roon icon), the name with a state chip, what plays,
-- and the zone's own play / pause. Transfer moves the selected zone's queue there; the icon button opens Roon's zone icons to pick from.
local iconPicker = nil -- zone id whose icon picker is open

local STATE_CHIP = {
  playing = { "Playing", "primary_container", "on_primary_container" },
  paused = { "Paused", "surface_variant", "on_surface_variant" },
  loading = { "Loading", "surface_variant", "on_surface_variant" },
  stopped = { "Stopped", "surface_variant", "on_surface_variant" },
}

local function stateChip(state)
  local c = STATE_CHIP[state] or STATE_CHIP.stopped
  return ui.row({ paddingH = 7, paddingV = 1, radius = 8, fill = c[2] }, { ui.label({ text = c[1], fontSize = 11, color = c[3] }) })
end

local ICONS_PER_ROW = 10

local function iconPickerRows(z)
  local rows, line = {}, {}
  local current = z.iconKey ~= "" and z.iconKey or "default"
  for _, icon in ipairs(client.ZONE_ICONS) do
    table.insert(line, ui.button({
      key = "zi-" .. z.zoneId .. "-" .. icon[1], glyph = icon[3], tooltip = icon[2], controlSize = "sm",
      variant = icon[1] == current and "secondary" or "ghost",
      onClick = function()
        iconPicker = nil
        client.send({ type = "zone_icon", zoneId = z.zoneId, key = icon[1] })
        render()
      end,
    }))
    if #line == ICONS_PER_ROW then
      table.insert(rows, ui.row({ gap = 0, justify = "space_between" }, line))
      line = {}
    end
  end
  if #line > 0 then
    table.insert(rows, ui.row({ gap = 0 }, line))
  end
  return ui.column({ key = "zi-" .. z.zoneId, gap = 2, padding = 6, radius = 12, fill = "surface_variant/0.6" }, {
    ui.label({ text = "Zone icon for " .. z.name, fontSize = 11, color = "on_surface_variant" }),
    table.unpack(rows),
  })
end

local function zonesTab(selectedZone)
  local rows = {}
  for _, z in ipairs(client.zones()) do
    local isSel = selectedZone ~= nil and z.zoneId == selectedZone.zoneId
    local np = z.nowPlaying
    local glyph = client.zoneGlyph(z.iconKey)
    local leading
    if np ~= nil and (np.imageKey or "") ~= "" then
      leading = artBox(thumb(np.imageKey, np.artUrl, 128), 48, 8)
    else
      leading = ui.column({ width = 48, height = 48, radius = 8, fill = "surface_variant", align = "center", justify = "center" }, {
        ui.glyph({ name = glyph, size = 22, color = "on_surface_variant" }),
      })
    end
    local line = np and (np.title .. ((np.artist or "") ~= "" and (" • " .. np.artist) or "")) or ""
    local children = {
      leading,
      ui.column({ flexGrow = 1, gap = 2 }, {
        ui.row({ gap = 6, align = "center" }, {
          ui.glyph({ name = glyph, size = 14, color = isSel and "primary" or "on_surface_variant" }),
          ui.label({ text = z.name, fontWeight = isSel and "bold" or nil, maxLines = 1 }),
          stateChip(z.state),
        }),
        ui.label({ text = line, color = "on_surface_variant", fontSize = 11, maxLines = 1, visible = line ~= "" }),
      }),
    }
    if np ~= nil and (z.isPlayAllowed or z.isPauseAllowed) then
      table.insert(children, ui.button({
        key = "zpp-" .. z.zoneId, glyph = z.state == "playing" and "player-pause-filled" or "player-play-filled", variant = "ghost",
        controlSize = "sm", tooltip = z.state == "playing" and "Pause" or "Play",
        onClick = function() client.send({ type = "control", action = "playpause", zoneId = z.zoneId }) end,
      }))
    end
    if not isSel and selectedZone ~= nil and selectedZone.nowPlaying ~= nil then
      table.insert(children, ui.button({
        key = "zt-" .. z.zoneId, glyph = "transfer", variant = "ghost", controlSize = "sm", tooltip = "Transfer playback here",
        onClick = function() client.send({ type = "transfer", fromZoneId = selectedZone.zoneId, toZoneId = z.zoneId }) end,
      }))
    end
    table.insert(children, ui.button({
      key = "zi-btn-" .. z.zoneId, glyph = "photo-edit", variant = iconPicker == z.zoneId and "secondary" or "ghost", controlSize = "sm",
      tooltip = "Change zone icon",
      onClick = function()
        iconPicker = iconPicker ~= z.zoneId and z.zoneId or nil
        render()
      end,
    }))
    table.insert(rows, ui.row({
      key = "z-" .. z.zoneId, gap = 10, align = "center", padding = 8, radius = 12,
      fill = isSel and "primary/0.12" or "surface_variant/0.4",
      onClick = function() client.selectZone(z.zoneId) end,
    }, children))
    if iconPicker == z.zoneId then
      table.insert(rows, iconPickerRows(z))
    end
  end
  if #rows == 0 then
    table.insert(rows, ui.label({ text = "No zones yet", color = "on_surface_variant" }))
  end
  return ui.scroll({ flexGrow = 1, gap = 6 }, rows)
end

render = perf.timed("loom panel render", function()
  if not isOpen then
    return
  end
  local zone = client.selectedZone()
  local body
  if tab == "queue" then
    body = queueTab(zone)
  elseif tab == "lyrics" then
    body = lyricsTab(zone)
  elseif tab == "browse" then
    body = browseTab()
  elseif tab == "zones" then
    body = zonesTab(zone)
  else
    body = playingTab(zone)
  end
  panel.render(ui.column({ flexGrow = 1, gap = 12 }, { header(zone), body }))
end)

-- Zone changes come in bursts, so state updates are throttled: a render at most every 250 ms, and anything held back is drawn by the
-- once-a-second panel tick. (setUpdateInterval does not apply to panels; their update() runs only with setWantsSecondTicks, at 1 s.)
local dirty = false
local lastRender = 0

function requestRender()
  local now = noctalia.nowMs()
  if now - lastRender >= 250 then
    lastRender = now
    dirty = false
    render()
  else
    dirty = true
  end
end

function update()
  client.artPump()
  if dirty then
    dirty = false
    lastRender = noctalia.nowMs()
    render()
  end
end

for _, key in ipairs({ "zones", "selected", "status", "art", "queue", "position", "info", "waveform", "lyrics" }) do
  noctalia.state.watch(key, function()
    if key == "position" and tab ~= "playing" and tab ~= "lyrics" and tab ~= "queue" then
      return
    end
    requestRender()
  end)
end

function onOpen(context)
  isOpen = true
  panel.setWantsSecondTicks(true)
  noctalia.state.set("queueWanted", true)
  context = context or ""
  for _, t in ipairs(TABS) do
    if t.id == context then
      tab = context
    end
  end
  if tab == "browse" and browsePageId == nil then
    browseLoad(false)
    return
  end
  render()
end

function onClose()
  isOpen = false
  dragging = {}
  noctalia.state.set("queueWanted", false)
end

function onConfigChanged()
  render()
end
