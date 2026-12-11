--!nonstrict
-- Noctalia gives a plugin callback 25 ms of CPU and silently disables a widget after repeated overruns, so anything slower than WARN_MS is
-- logged (at most once a minute per name) while there is still headroom: `grep slow ~/.cache/noctalia/noctalia.log`.

local M = {}

local WARN_MS = 10
local lastLog = {}

function M.timed(name, fn)
  return function(...)
    local start = os.clock()
    fn(...)
    local ms = (os.clock() - start) * 1000
    if ms > WARN_MS then
      local now = os.time()
      if (lastLog[name] or 0) <= now - 60 then
        lastLog[name] = now
        noctalia.log(string.format("slow %s: %.1f ms (Noctalia's budget is 25 ms)", name, ms))
      end
    end
  end
end

return M
