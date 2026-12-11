--!nonstrict
-- Launcher provider behind `/loom`: empty query lists transport shortcuts and zones; text searches the library.
-- Tracks play now; albums, artists and playlists open in the player panel's Browse (as the DMS launcher opens them in its browser).

local client = require("./lib/client.luau")

local currentQuery = ""
local pendingId = nil
local opens = {} -- result id -> Browse page

local function shortcuts(text)
  local results = {
    { id = "cmd:playpause", title = "Play / Pause", glyph = "player-play", score = 100 },
    { id = "cmd:next", title = "Next track", glyph = "player-skip-forward", score = 99 },
    { id = "cmd:previous", title = "Previous track", glyph = "player-skip-back", score = 98 },
    { id = "open:playing", title = "Open player", glyph = "disc", score = 97 },
    { id = "open:browse", title = "Library browser", glyph = "album", score = 96 },
    { id = "open:queue", title = "Play queue", glyph = "list-numbers", score = 95 },
  }
  local selected = noctalia.state.get("selected")
  for i, z in ipairs(client.zones()) do
    table.insert(results, {
      id = "zone:" .. z.zoneId,
      title = "Zone: " .. z.name,
      subtitle = (z.zoneId == selected and "selected · " or "") .. (z.state or ""),
      glyph = "device-speaker",
      score = 90 - i,
    })
  end
  launcher.setResults(text, results)
end

noctalia.state.watch("reply:launcher", function(msg)
  if type(msg) ~= "table" or msg.id ~= pendingId then
    return
  end
  local query = currentQuery
  if not msg.ok then
    launcher.setResults(query, { { id = "none", title = "Search failed", subtitle = tostring(msg.error or ""), glyph = "alert-triangle" } })
    return
  end
  local data = msg.data or {}
  local results = {}
  local score = 1000
  opens = {}
  for _, group in ipairs(data.groups or {}) do
    for _, item in ipairs(group.items or {}) do
      score = score - 1
      local id = "play:" .. item.kind .. ":" .. item.key
      if item.open ~= nil then
        id = "browse:" .. tostring(score)
        opens[id] = item.open
      end
      table.insert(results, {
        id = id,
        title = item.title or "",
        subtitle = (group.category or "") .. ((item.subtitle or "") ~= "" and (" · " .. item.subtitle) or ""),
        glyph = client.categoryGlyph(group.category),
        score = score,
      })
    end
  end
  if #results == 0 then
    results = { { id = "none", title = "No results for “" .. query .. "”", glyph = "search" } }
  end
  launcher.setResults(query, results)
end)

function onQuery(text)
  currentQuery = text
  if text == "" then
    pendingId = nil
    shortcuts(text)
    return
  end
  launcher.setResults(text, { { id = "none", title = "Searching Loom…", glyph = "loader" } })
  pendingId = client.request("launcher", { type = "search", session = "launcher", query = text, limit = 6 })
end

function onActivate(id)
  local kind, arg = string.match(id, "^([^:]+):(.*)$")
  if kind == "cmd" then
    client.control(arg)
  elseif kind == "open" then
    client.openPanel(arg)
  elseif kind == "zone" then
    client.selectZone(arg)
  elseif kind == "browse" and opens[id] ~= nil then
    noctalia.state.set("browseOpen", { page = opens[id], n = noctalia.nowMs() })
    client.openPanel("browse")
  elseif kind == "play" then
    local itemKind, key = string.match(arg, "^([^:]+):(.*)$")
    client.send({ type = "play_item", kind = itemKind, key = key, mode = "play_now" })
  end
end
