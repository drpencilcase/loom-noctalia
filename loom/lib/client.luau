--!nonstrict
-- Shared by every entry of barbo/loom. Entries are separate VMs: they read the service's plugin state and write commands
-- straight to the bridge's stdin FIFO through the send helper. Replies come back as plugin state "reply:<entry>".
--
-- State published by service.luau:
--   status   { state, coreName, message, host, httpPort }     bridge connection
--   zones    array of normalized zones (loom-bridge.py, the Node bridge's shapes)
--   selected zone id string, or nil
--   position { zoneId, position }                             seek ticks, kept out of `zones`
--   art      { imageKey, path }                               local copy of the selected zone's art
--   queue    { zoneId, items }                                 from the current track on
--   info     { zoneId, queueRemaining, queueSecondsRemaining, liveRadio, radioRunning, radioSeed, radioPaused }
--   waveform { zoneId, bars }                                  bars: 0..1, empty when the Core has no analysis
--   lyrics   { zoneId, synced, lines = {{t, text}}, source, author, publisher }
--   page     a Browse page { id, title, subtitle, imageKey, artUrl, loading, more, play, sections = {{title, items}} } (Browser in loom-bridge.py)
-- Requests from UI entries to the service:
--   selectRequest { id, n }   queueWanted bool

local paths = require("./paths.luau")

-- A helper's argv: paths.luau gives each as a list (an interpreter and its script), the arguments follow.
local function argv(prefix, ...)
  local out = table.clone(prefix)
  for _, a in ipairs({ ... }) do
    table.insert(out, a)
  end
  return out
end

local M = {}

function M.send(msg)
  local json = noctalia.json.encode(msg)
  if json == nil then
    return false
  end
  return noctalia.runAsync(argv(paths.send, json))
end

local seq = 0
-- Sends a request whose reply the service republishes as state "reply:<entry>"; returns the id to match it against.
function M.request(entry, msg)
  seq = seq + 1
  msg.id = entry .. ":" .. tostring(seq) .. ":" .. tostring(noctalia.nowMs())
  M.send(msg)
  return msg.id
end

function M.zones()
  return noctalia.state.get("zones") or {}
end

function M.selectedZone()
  local id = noctalia.state.get("selected")
  for _, z in ipairs(M.zones()) do
    if z.zoneId == id then
      return z
    end
  end
  return nil
end

function M.selectZone(id)
  noctalia.state.set("selectRequest", { id = id, n = noctalia.nowMs() })
end

function M.primaryOutput(zone)
  if zone == nil or zone.outputs == nil then
    return nil
  end
  return zone.outputs[1]
end

function M.isPlaying(zone)
  return zone ~= nil and zone.state == "playing"
end

function M.control(action)
  M.send({ type = "control", action = action })
end

function M.volumeStep(zone, dir, step)
  local out = M.primaryOutput(zone)
  if out == nil or out.volume == nil then
    return
  end
  M.send({ type = "volume", outputId = out.outputId, how = "relative_step", value = dir * (step or 2) })
end

function M.fmtTime(seconds)
  seconds = math.max(0, math.floor(tonumber(seconds) or 0))
  local h = seconds // 3600
  local m = (seconds % 3600) // 60
  local s = seconds % 60
  if h > 0 then
    return string.format("%d:%02d:%02d", h, m, s)
  end
  return string.format("%d:%02d", m, s)
end

function M.truncate(text, max)
  if text == nil then
    return ""
  end
  if utf8.len(text) == nil or utf8.len(text) <= max then
    return text
  end
  local cut = utf8.offset(text, max) or #text
  return string.sub(text, 1, cut - 1) .. "…"
end

local function sanitize(key)
  return (string.gsub(key, "[^%w%-_]", "_"))
end

-- Local file for a Roon image key, downloading it first when missing; cb(path or nil). Art is cached in the plugin data dir.
-- Downloads go through a queue, at most MAX_INFLIGHT at a time: a list page asks for ~100 thumbnails at once, and the host completed only
-- the first few of such a burst, never answering the rest. One that has not answered after STALL_MS is given up (cb(nil); asked again
-- later), and every caller waiting on the same file gets the result.
local MAX_INFLIGHT = 4
local STALL_MS = 20000
local queue = {} -- {path, url}, in request order
local inflight = {} -- path -> start time (ms)
local waiting = {} -- path -> callbacks
local madeDir = false

local function finish(path, result)
  local cbs = waiting[path]
  waiting[path] = nil
  for _, cb in ipairs(cbs or {}) do
    cb(result)
  end
end

local pump
function pump()
  local now = noctalia.nowMs()
  local busy = 0
  for path, started in pairs(inflight) do
    if now - started > STALL_MS then
      inflight[path] = nil
      finish(path, nil)
    else
      busy += 1
    end
  end
  while busy < MAX_INFLIGHT and #queue > 0 do
    local job = table.remove(queue, 1)
    inflight[job.path] = now
    busy += 1
    noctalia.download(job.url, job.path, function(ok)
      if inflight[job.path] == nil then
        return -- given up on already
      end
      inflight[job.path] = nil
      finish(job.path, ok and job.path or nil)
      pump()
    end)
  end
end

-- Lets an entry with a timer (the panel's second tick) clear stalled downloads even when nothing new is asked for.
M.artPump = function()
  pump()
end

function M.art(imageKey, url, size, cb)
  if imageKey == nil or imageKey == "" or url == nil or url == "" then
    cb(nil)
    return
  end
  local dir = noctalia.pluginDataDir()
  if dir == nil then
    cb(nil)
    return
  end
  local path = dir .. "/art/" .. sanitize(imageKey) .. "-" .. tostring(size) .. ".jpg"
  if noctalia.fileExists(path) then
    cb(path)
    return
  end
  if waiting[path] ~= nil then
    table.insert(waiting[path], cb)
    return
  end
  waiting[path] = { cb }
  if not madeDir then
    noctalia.mkdirAll(dir .. "/art")
    madeDir = true
  end
  table.insert(queue, { path = path, url = url })
  pump()
end

-- The bridge sizes art URLs itself (512 for now playing, 256 lists, 128 items); swap the size for a different one.
function M.resize(url, size)
  if url == nil then
    return nil
  end
  local s = tostring(size)
  return (string.gsub(string.gsub(url, "width=%d+", "width=" .. s), "height=%d+", "height=" .. s))
end

M.categoryGlyph = function(category)
  local c = string.lower(category or "")
  if string.find(c, "track") then
    return "music"
  elseif string.find(c, "album") then
    return "disc"
  elseif string.find(c, "artist") or string.find(c, "composer") then
    return "user"
  elseif string.find(c, "playlist") then
    return "playlist"
  elseif string.find(c, "radio") then
    return "radio"
  elseif string.find(c, "genre") or string.find(c, "tag") then
    return "category"
  end
  return "music"
end

-- Roon's zone icons in its picker's order (key, label; Loom's zonesetup.cpp) and the Tabler glyph that stands for each here, as Loom's
-- DMS frontend maps them to Material symbols (ZoneIconMap.qml). "" (no icon set) is the default speaker.
M.ZONE_ICONS = {
  { "default", "Default icon", "device-speaker" }, { "sofa", "Sofa", "sofa" }, { "chair", "Chair", "armchair-2" },
  { "livingroom", "Living room", "lamp" }, { "bedroom", "Bedroom", "bed" }, { "bed", "Bed", "bed-flat" }, { "bunkbed", "Bunk bed", "bed-flat" },
  { "desk", "Desk", "desk" }, { "desk2", "Desk 2", "device-desktop" }, { "desk3", "Desk 3", "lamp-2" },
  { "diningroom", "Dining room", "tools-kitchen-3" }, { "bookshelf", "Bookshelf", "books" }, { "fireplace", "Fireplace", "campfire" },
  { "hometheater", "Home theater", "movie" }, { "theater", "Theater", "theater" }, { "theater2", "Theater 2", "masks-theater" },
  { "tv", "TV", "device-tv" }, { "listeningroom", "Listening room", "vinyl" }, { "gameroom", "Game room", "device-gamepad-2" },
  { "silverware", "Silverware", "tools-kitchen-2" }, { "coffee", "Coffee", "coffee" }, { "pan", "Pan", "chef-hat" },
  { "shower", "Shower", "droplet" }, { "sink", "Sink", "wash" }, { "toilet", "Toilet", "toilet-paper" }, { "bathtub", "Bathtub", "bath" },
  { "bar", "Bar", "glass-gin" }, { "beermug", "Beer mug", "beer" }, { "martini", "Martini", "glass-cocktail" },
  { "artistcanvas", "Artist canvas", "palette" }, { "garage", "Garage", "car-garage" }, { "garden", "Garden", "plant" },
  { "grill", "Grill", "grill" }, { "weights", "Weights", "barbell" }, { "basketball", "Basketball", "ball-basketball" },
  { "football", "Football", "ball-american-football" }, { "hoop", "Hoop", "ball-basketball" }, { "animalhead", "Animal head", "paw" },
  { "dog", "Dog", "dog" }, { "bed2", "Bed 2", "bed" }, { "trophy", "Trophy", "trophy" }, { "pool", "Pool", "pool" },
  { "jacuzzi", "Jacuzzi", "swimming" }, { "patio", "Patio", "umbrella" }, { "house", "House", "home" },
  { "rooftop", "Rooftop", "building-skyscraper" }, { "doghouse", "Doghouse", "dog-bowl" }, { "saw", "Saw", "tools" }, { "car", "Car", "car" },
  { "earbuds", "Earbuds", "device-airpods" }, { "headphones", "Headphones", "headphones" }, { "boombox", "Boombox", "radio" },
  { "tablet", "Tablet", "device-tablet" }, { "phone", "Phone", "device-mobile" }, { "laptop", "Laptop", "device-laptop" },
  { "woman", "Woman", "woman" }, { "man", "Man", "man" }, { "boy", "Boy", "mood-boy" }, { "girl", "Girl", "mood-kid" },
}

function M.zoneGlyph(iconKey)
  for _, i in ipairs(M.ZONE_ICONS) do
    if i[1] == iconKey then
      return i[3]
    end
  end
  return "device-speaker"
end

M.PANEL = "barbo/loom:player"

-- Turns the whole plugin off and on (service, bridge, every entry), as the toggle in Noctalia's plugin settings does.
function M.restart()
  noctalia.state.set("status", { state = "restarting", coreName = "", message = "Reconnecting to loomd…", host = "", httpPort = 0 })
  return noctalia.runAsync(argv(paths.restart))
end

function M.openLoom()
  M.send({ type = "open" })
end

function M.openPanel(context)
  noctalia.runAsync({ "noctalia", "msg", "panel-open", M.PANEL, context or "playing" })
end

return M
