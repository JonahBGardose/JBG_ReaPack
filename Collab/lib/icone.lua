-- Icone di stato delle tracce (P19): piccoli PNG di un quadrato colorato con il bordo.
-- Solo Lua puro (niente reaper.*): il PNG si scrive "a mano", senza compressione.

local M = {}

local pack, concat, floor = string.pack, table.concat, math.floor

-- CRC-32 standard (serve al PNG). La tabella si calcola alla prima chiamata.
local crc_table
local function crc32(s)
  if not crc_table then
    crc_table = {}
    for i = 0, 255 do
      local c = i
      for _ = 1, 8 do
        if c & 1 == 1 then c = 0xEDB88320 ~ (c >> 1) else c = c >> 1 end
      end
      crc_table[i] = c
    end
  end
  local c = 0xFFFFFFFF
  for i = 1, #s do
    c = crc_table[(c ~ s:byte(i)) & 0xFF] ~ (c >> 8)
  end
  return c ~ 0xFFFFFFFF
end

-- Adler-32 (serve al flusso zlib).
local function adler32(s)
  local a, b = 1, 0
  for i = 1, #s do
    a = (a + s:byte(i)) % 65521
    b = (b + a) % 65521
  end
  return (b << 16) | a
end

-- Un pezzo del PNG: lunghezza, tipo, dati, CRC.
local function chunk(tipo, dati)
  return pack(">I4", #dati) .. tipo .. dati .. pack(">I4", crc32(tipo .. dati))
end

-- Flusso zlib senza compressione (blocchi "stored" da al massimo 65535 byte).
local function zlib_stored(raw)
  local out = { "\x78\x01" }
  local pos, len = 1, #raw
  repeat
    local n = math.min(65535, len - pos + 1)
    local last = (pos + n > len) and 1 or 0
    out[#out + 1] = string.char(last) .. pack("<I2", n) .. pack("<I2", n ~ 0xFFFF)
    out[#out + 1] = raw:sub(pos, pos + n - 1)
    pos = pos + n
  until pos > len
  out[#out + 1] = pack(">I4", adler32(raw))
  return concat(out)
end

local function byte_val(v)
  v = floor((tonumber(v) or 0) + 0.5)
  if v < 0 then return 0 elseif v > 255 then return 255 end
  return v
end

-- PNG di un quadrato lato×lato: interno (r,g,b), bordo di un pixel (br,bg,bb), tutto opaco.
function M.quadrato(lato, r, g, b, br, bg, bb)
  lato = floor(tonumber(lato) or 0)
  if lato < 2 or lato > 256 then error("lato non valido") end
  local dentro = string.char(byte_val(r), byte_val(g), byte_val(b), 255)
  local bordo = string.char(byte_val(br), byte_val(bg), byte_val(bb), 255)
  local piena = "\0" .. bordo:rep(lato)
  local mezzo = "\0" .. bordo .. dentro:rep(lato - 2) .. bordo
  local righe = { piena }
  for y = 2, lato - 1 do righe[y] = mezzo end
  righe[lato] = piena
  return "\137PNG\r\n\26\n"
    .. chunk("IHDR", pack(">I4I4BBBBB", lato, lato, 8, 6, 0, 0, 0))
    .. chunk("IDAT", zlib_stored(concat(righe)))
    .. chunk("IEND", "")
end

-- P19 (versione 2): icona 64×64 trasparente con un pallino piccolo in alto a destra
-- e, se accesi, i riquadri S e M (ascolto locale). Scritta da Tiel-Coder (compito C22).
function M.pixel_stato(pallino, solo, mute, acceso)
  -- tabella dei pixel: px[y][x] = {r, g, b, a}
  local px = {}
  for y = 0, 63 do
    local row = {}
    for x = 0, 63 do
      row[x] = {0, 0, 0, 0}   -- sfondo trasparente
    end
    px[y] = row
  end

  -- pallino: cerchio con centro (58, 6), antialiasing 4x4
  local cx, cy = 58, 6
  local pr, pg, pb = pallino[1], pallino[2], pallino[3]
  for y = 0, 12 do
    for x = 51, 63 do
      local n = 0
      local sr, sg, sb = 0, 0, 0
      for i = 0, 3 do
        for j = 0, 3 do
          local sx = x + (i + 0.5) / 4
          local sy = y + (j + 0.5) / 4
          local d = math.sqrt((sx - cx)^2 + (sy - cy)^2)
          if d <= 4.5 then
            n = n + 1
            sr = sr + pr
            sg = sg + pg
            sb = sb + pb
          elseif d <= 5.5 then
            n = n + 1
            sr = sr + pr * 0.5
            sg = sg + pg * 0.5
            sb = sb + pb * 0.5
          end
        end
      end
      if n > 0 then
        local p = px[y][x]
        p[1] = byte_val(sr / n)
        p[2] = byte_val(sg / n)
        p[3] = byte_val(sb / n)
        p[4] = byte_val(255 * n / 16)
      end
    end
  end

  -- disegni delle lettere (7 righe, 5 colonne)
  local S_pattern = {
    ".####",
    "#....",
    "#....",
    ".###.",
    "....#",
    "....#",
    "####.",
  }
  local M_pattern = {
    "#...#",
    "##.##",
    "#.#.#",
    "#.#.#",
    "#...#",
    "#...#",
    "#...#",
  }

  -- disegna la lettera 5x7 con angolo in alto a sinistra in (x0, y0)
  local function disegna_lettera(x0, y0, pattern)
    for j = 0, 6 do
      for i = 0, 4 do
        if pattern[j + 1]:sub(i + 1, i + 1) == "#" then
          px[y0 + j][x0 + i] = {20, 20, 20, 255}
        end
      end
    end
  end

  -- disegna un riquadro 12x12 con angolo in alto a sinistra in (x0, y0)
  local function disegna_riquadro(x0, y0)
    for y = y0, y0 + 11 do
      for x = x0, x0 + 11 do
        local bordo = (x == x0 or x == x0 + 11 or y == y0 or y == y0 + 11)
        if bordo then
          px[y][x] = {
            byte_val(acceso[1] * 0.5),
            byte_val(acceso[2] * 0.5),
            byte_val(acceso[3] * 0.5),
            255,
          }
        else
          px[y][x] = {
            byte_val(acceso[1]),
            byte_val(acceso[2]),
            byte_val(acceso[3]),
            255,
          }
        end
      end
    end
  end

  -- riquadro S (solo) con lettera S
  if solo then
    disegna_riquadro(26, 0)
    disegna_lettera(26 + 4, 0 + 2, S_pattern)
  end

  -- riquadro M (mute) con lettera M
  if mute then
    disegna_riquadro(39, 0)
    disegna_lettera(39 + 4, 0 + 2, M_pattern)
  end

  -- costruisci le 64 righe: byte filtro "\0" + 64 pixel (r,g,b,a)
  local out = {}
  for y = 0, 63 do
    local parts = {"\0"}
    for x = 0, 63 do
      local p = px[y][x]
      parts[#parts + 1] = string.char(p[1], p[2], p[3], p[4])
    end
    out[#out + 1] = table.concat(parts)
  end
  return table.concat(out)
end

-- PNG dai pixel di M.pixel_stato.
function M.stato(pallino, solo, mute, acceso)
  return "\137PNG\r\n\26\n"
    .. chunk("IHDR", pack(">I4I4BBBBB", 64, 64, 8, 6, 0, 0, 0))
    .. chunk("IDAT", zlib_stored(M.pixel_stato(pallino, solo, mute, acceso)))
    .. chunk("IEND", "")
end

-- Scrive `dati` in `percorso` senza lasciare file a metà (prima un .tmp, poi il nome giusto).
function M.scrivi(percorso, dati)
  local tmp = percorso .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then return nil, err end
  local ok, werr = f:write(dati)
  f:close()
  if not ok then os.remove(tmp); return nil, werr end
  os.remove(percorso)
  local rok, rerr = os.rename(tmp, percorso)
  if not rok then os.remove(tmp); return nil, rerr end
  return true
end

M.crc32 = crc32
M.adler32 = adler32

return M
