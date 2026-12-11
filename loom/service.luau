--!nonstrict
-- Owns loom-bridge.py (loomd's socket, in the Node bridge's message shapes) for the whole plugin: runs it through the FIFO wrapper, turns its JSON lines into
-- plugin state (see lib/client.luau for the keys), keeps the selected zone, and fetches the selected zone's art.

local paths = require("./lib/paths.luau")
local client = require("./lib/client.luau")

local dataDir = noctalia.pluginDataDir() or "/tmp"
local selectionFile = dataDir .. "/selected-zone"

local zones = {}
local selected = nil
local queueWanted = false
local announced = { unauthorized = false, connected = false }
local artKey = nil

do
  local saved = noctalia.readFile(selectionFile)
  if saved ~= nil then
    saved = noctalia.string.trim(saved)
    if saved ~= "" then
      selected = saved
    end
  end
end

local function zoneById(id)
  for _, z in ipairs(zones) do
    if z.zoneId == id then
      return z
    end
  end
  return nil
end

local function refreshArt()
  local zone = zoneById(selected)
  local np = zone and zone.nowPlaying
  local key = np and np.imageKey or ""
  if key == artKey then
    return
  end
  if key == "" then
    artKey = key
    noctalia.state.set("art", { imageKey = "", path = "" })
    return
  end
  -- No URL yet (loomd not paired with the Core): leave artKey unset, so the next zones update tries again.
  if (np.artUrl or "") == "" then
    noctalia.state.set("art", { imageKey = key, path = "" })
    return
  end
  artKey = key
  client.art(key, np.artUrl, 512, function(path)
    if artKey == key then
      noctalia.state.set("art", { imageKey = key, path = path or "" })
      if path == nil then
        artKey = nil -- a failed download is retried on the next zones update
      end
    end
  end)
end

local function subscribeQueue()
  if queueWanted and selected ~= nil then
    client.send({ type = "queue_subscribe", zoneId = selected, max = 100 })
  end
end

local function select(id, persist)
  if id == nil then
    return
  end
  local changed = id ~= selected
  selected = id
  noctalia.state.set("selected", id)
  client.send({ type = "select_zone", zoneId = id })
  if changed then
    subscribeQueue()
  end
  if persist then
    noctalia.writeFile(selectionFile, id)
  end
  refreshArt()
end

-- The saved zone if it still exists, then the preferred zone by name, then whatever is playing, then the first zone.
local function chooseZone()
  if selected ~= nil and zoneById(selected) ~= nil then
    return selected
  end
  local preferred = string.lower(noctalia.getConfig("preferred_zone") or "")
  if preferred ~= "" then
    for _, z in ipairs(zones) do
      if string.lower(z.name) == preferred then
        return z.zoneId
      end
    end
  end
  for _, z in ipairs(zones) do
    if z.state == "playing" then
      return z.zoneId
    end
  end
  return zones[1] and zones[1].zoneId or nil
end

-- Plugin settings the bridge applies to loomd: "mpris" leaves loomd's MPRIS player alone unless set to on or off (it is a loomd-wide
-- setting the Loom apps share).
-- One line for `status`: "<state> · <zone> · <title> — <artist>", or the bridge's message while there is no zone.
local function statusLine()
  local zone = zoneById(selected)
  if zone == nil then
    local st = noctalia.state.get("status") or {}
    return st.message ~= "" and st.message or (st.state or "")
  end
  local np = zone.nowPlaying
  local track = np and (" · " .. np.title .. ((np.artist or "") ~= "" and (" — " .. np.artist) or "")) or ""
  return (zone.state or "") .. " · " .. zone.name .. track
end

-- The same line in $XDG_RUNTIME_DIR/noctalia-loom/status (next to the bridge's FIFO), rewritten when it changes, for scripts.
local runDir = noctalia.getenv("XDG_RUNTIME_DIR")
local statusFile = runDir ~= nil and (runDir .. "/noctalia-loom/status") or nil
local lastStatus = nil
local function writeStatus()
  if statusFile == nil then
    return
  end
  local line = statusLine()
  if line ~= lastStatus then
    lastStatus = line
    noctalia.writeFile(statusFile, line .. "\n")
  end
end

local function configure()
  local mpris = noctalia.getConfig("mpris")
  if mpris == "on" or mpris == "off" then
    client.send({ type = "mpris", enabled = mpris == "on" })
  end
end

local handlers = {}

function handlers.hello(_msg)
  configure()
  if selected ~= nil then
    client.send({ type = "select_zone", zoneId = selected })
  end
end

function handlers.status(msg)
  noctalia.state.set("status", {
    state = msg.state or "",
    coreName = msg.coreName or "",
    message = msg.message or "",
    host = msg.host or "",
    httpPort = msg.httpPort or 0,
  })
  if msg.state == "unauthorized" and not announced.unauthorized then
    announced.unauthorized = true
    noctalia.notify("Loom", "loomd is not connected to a Roon Core")
  elseif msg.state == "paired" then
    if not announced.connected then
      announced.connected = true
      noctalia.notify("Loom", "Connected to " .. (msg.coreName or "Roon Server"))
    end
    subscribeQueue()
  end
end

function handlers.zones(msg)
  zones = msg.zones or {}
  noctalia.state.set("zones", zones)
  writeStatus()
  local want = chooseZone()
  if want ~= selected or noctalia.state.get("selected") ~= selected then
    select(want, false)
  else
    refreshArt()
  end
end

function handlers.zone_changed(msg)
  local zone = msg.zone
  if zone == nil then
    return
  end
  local found = false
  for i, z in ipairs(zones) do
    if z.zoneId == zone.zoneId then
      zones[i] = zone
      found = true
      break
    end
  end
  if not found then
    table.insert(zones, zone)
  end
  noctalia.state.set("zones", zones)
  if zone.zoneId == selected then
    refreshArt()
  end
end

function handlers.seek(msg)
  local zone = zoneById(msg.zoneId)
  if zone ~= nil and zone.nowPlaying ~= nil then
    zone.nowPlaying.position = msg.position or 0
  end
  if msg.zoneId == selected then
    noctalia.state.set("position", { zoneId = msg.zoneId, position = msg.position or 0 })
  end
end

function handlers.queue(msg)
  noctalia.state.set("queue", { zoneId = msg.zoneId, items = msg.items or {} })
end

-- Selected zone's queue and Roon Radio summary, waveform bars (0..1) and lyrics ({t, text} lines, t = -1 when unsynced).
function handlers.info(msg)
  noctalia.state.set("info", msg)
end

function handlers.waveform(msg)
  noctalia.state.set("waveform", { zoneId = msg.zoneId, bars = msg.bars or {} })
end

function handlers.lyrics(msg)
  noctalia.state.set("lyrics", msg)
end

-- Roon's play feedback ("1 track will play next"), as Roon shows it in a toast.
function handlers.toast(msg)
  if noctalia.getConfig("play_toasts") ~= false and (msg.text or "") ~= "" then
    noctalia.notify("Loom", msg.text)
  end
end

-- A Browse page (Browser in loom-bridge.py), sent again as loomd fills it in; the panel matches its id.
function handlers.page(msg)
  noctalia.state.set("page", msg)
end

function handlers.reply(msg)
  local entry = string.match(tostring(msg.id or ""), "^([^:]+):")
  if entry ~= nil then
    noctalia.state.set("reply:" .. entry, msg)
  end
end

function handlers.mpris(msg)
  noctalia.state.set("mpris", { active = msg.active == true, enabled = msg.enabled == true, autoDisabled = msg.autoDisabled == true })
end

function handlers.error(msg)
  noctalia.log("bridge error " .. tostring(msg.code) .. ": " .. tostring(msg.message))
end

function handlers.log(msg)
  if msg.level == "error" or msg.level == "warn" then
    noctalia.log("bridge " .. tostring(msg.level) .. ": " .. tostring(msg.message))
  end
end

noctalia.state.set("status", { state = "starting", coreName = "", message = "Starting the loomd bridge", host = "", httpPort = 0 })
if selected ~= nil then
  noctalia.state.set("selected", selected)
end

noctalia.state.watch("selectRequest", function(req)
  if type(req) == "table" and req.id ~= nil then
    select(req.id, true)
  end
end)

noctalia.state.watch("queueWanted", function(want)
  queueWanted = want == true
  if queueWanted then
    subscribeQueue()
  else
    client.send({ type = "queue_unsubscribe" })
  end
end)

function onConfigChanged()
  configure()
end

local function shellQuote(s)
  return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

-- runStream takes a shell string; the wrapper execs python3, so the stream's process is the bridge itself.
local bridgeCmd = {}
for _, part in ipairs(paths.bridge) do
  table.insert(bridgeCmd, shellQuote(part))
end
table.insert(bridgeCmd, shellQuote(dataDir .. "/bridge"))
local started = noctalia.runStream(table.concat(bridgeCmd, " "), function(line)
  local msg = noctalia.json.decode(line)
  if type(msg) ~= "table" or type(msg.type) ~= "string" then
    return
  end
  local handler = handlers[msg.type]
  if handler ~= nil then
    handler(msg)
  end
end)

if not started then
  noctalia.state.set("status", { state = "error", coreName = "", message = "Could not start the loomd bridge", host = "", httpPort = 0 })
end

function onExit(_signal, _reason)
  client.send({ type = "shutdown" })
end

-- `noctalia msg plugin barbo/loom <event> [payload]`, for compositor keybinds:
--   playpause | play | pause | next | previous | stop
--   volume up|down          the selected zone's first output, by the "Volume step" setting
--   seek +10 | -10 | 90     relative or absolute seconds
--   zone <name>             select a zone by name
--   open [tab]              the player panel on a tab (playing, lyrics, queue, browse, zones); browse = open browse
--   status                  "<state> · <zone> · <title> — <artist>" as a notification (the IPC has no reply; scripts can read
--                           $XDG_RUNTIME_DIR/noctalia-loom/status, kept current)
--   restart                 restart the plugin and its bridge
function onIpc(event, payload)
  if event == "playpause" then
    client.control("playpause")
  elseif event == "next" or event == "previous" or event == "stop" or event == "play" or event == "pause" then
    client.control(event)
  elseif event == "volume" then
    local zone = zoneById(selected)
    if payload == "up" then
      client.volumeStep(zone, 1, noctalia.getConfig("volume_step"))
    elseif payload == "down" then
      client.volumeStep(zone, -1, noctalia.getConfig("volume_step"))
    end
  elseif event == "seek" and payload ~= nil then
    local sign, num = string.match(noctalia.string.trim(payload), "^([+-]?)(%d+%.?%d*)$")
    if num ~= nil then
      if sign == "" then
        client.send({ type = "seek", how = "absolute", seconds = tonumber(num) })
      else
        client.send({ type = "seek", how = "relative", seconds = (sign == "-" and -1 or 1) * tonumber(num) })
      end
    end
  elseif event == "open" or event == "browse" then
    client.openPanel(event == "browse" and "browse" or (payload ~= nil and payload ~= "" and payload or "playing"))
  elseif event == "status" then
    noctalia.notify("Loom", statusLine())
  elseif event == "restart" then
    client.restart()
  elseif event == "zone" and payload ~= nil then
    for _, z in ipairs(zones) do
      if string.lower(z.name) == string.lower(payload) then
        select(z.zoneId, true)
      end
    end
  end
end
