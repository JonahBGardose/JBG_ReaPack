-- JBG_Collab — items.lua: item dentro i chunk delle tracce (funzioni pure)
-- Serve a P16: un item trascinato su una traccia non mia torna sulla traccia di partenza.
-- Qui dentro non si chiama mai reaper.*. Compito: docs/compiti/C09_items.md.

local M = {}

local byte, find, match, sub = string.byte, string.find, string.match, string.sub

-- Scorre le righe tenendo il conto dei blocchi. visit(kind, s, p, e, depth, name):
-- kind 0 = riga normale, 1 = apre un blocco, 2 = ">" che chiude; depth = profondità della riga
-- (la riga <TRACK ha 0, le sue figlie 1); name = nome del blocco aperto (kind 1).
-- Se visit ritorna true si ferma.
local function scan(chunk, visit)
  local len = #chunk
  local depth = 0
  local s = 1
  while s <= len do
    local e = find(chunk, "\n", s, true) or (len + 1)
    local p = s
    local b = byte(chunk, p)
    while b == 32 or b == 9 do
      p = p + 1
      b = byte(chunk, p)
    end
    local stop
    if b == 60 then
      stop = visit(1, s, p, e, depth, match(chunk, "^<(%S*)", p) or "")
      depth = depth + 1
    else
      local closes = false
      if b == 62 then
        local q = p + 1
        local c = byte(chunk, q)
        while c == 32 or c == 9 or c == 13 do
          q = q + 1
          c = byte(chunk, q)
        end
        closes = (q == e)
      end
      if closes then
        if depth > 0 then depth = depth - 1 end
        stop = visit(2, s, p, e, depth)
      else
        stop = visit(0, s, p, e, depth)
      end
    end
    if stop then return end
    s = e + 1
  end
end

-- { [iguid] = blocco } degli item figli diretti di <TRACK.
function M.list(chunk)
  local out = {}
  local start, iguid = nil, nil
  scan(chunk, function(kind, s, p, e, depth, name)
    if kind == 1 and depth == 1 and name == "ITEM" then
      start, iguid = s, nil
    elseif start and kind == 0 and depth == 2 and not iguid then
      iguid = match(chunk, "^IGUID%s+(%S+)", p)
    elseif start and kind == 2 and depth == 1 then
      if iguid then out[iguid] = sub(chunk, start, e) end
      start = nil
    end
  end)
  return out
end

-- Il chunk con `block` messo subito prima del ">" che chiude <TRACK (nil se non c'è).
function M.insert(chunk, block)
  local at = nil
  scan(chunk, function(kind, s, p, e, depth)
    if kind == 2 and depth == 0 then at = s end
  end)
  if not at then return nil end
  if sub(block, -1) ~= "\n" then block = block .. "\n" end
  return sub(chunk, 1, at - 1) .. block .. sub(chunk, at)
end

-- Posizione dell'item (riga POSITION figlia diretta), o nil.
function M.position(block)
  local pos = nil
  scan(block, function(kind, s, p, e, depth)
    if kind == 0 and depth == 1 then
      local v = match(block, "^POSITION%s+(%S+)", p)
      if v then pos = tonumber(v) return true end
    end
  end)
  return pos
end

-- Il blocco con la posizione cambiata (invariato se manca la riga POSITION).
function M.set_position(block, pos)
  local out = block
  scan(block, function(kind, s, p, e, depth)
    if kind == 0 and depth == 1 and match(block, "^POSITION[%s\r\n]", p) then
      local ce = e - 1
      if byte(block, ce) == 13 then ce = ce - 1 end
      out = sub(block, 1, p - 1) .. "POSITION " .. string.format("%.14g", pos) .. sub(block, ce + 1)
      return true
    end
  end)
  return out
end

return M
