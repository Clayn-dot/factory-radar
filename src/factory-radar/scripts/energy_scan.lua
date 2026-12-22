-- Factory Radar: power grids: net building search, source passports and outage causes
local U = require("scripts.energy_log")
local CHECK_TYPES = U.CHECK_TYPES

-- is the net working? An outage counts only on a net that has power (or just had it):
-- * a source stands (generator, panel...; a lone accumulator is not a source) and the net gave power at least once; or
-- * the net gave power in the last 10 minutes (a source was just removed: that is a blackout).
-- An outpost with no power, with accumulators only or with sources removed long ago is not an outage:
-- nobody expects power there
local RECENT = 10 * 3600

local function any_source(pe, id)
  for _, e in ipairs((pe.gens or {})[id] or {}) do if e.valid then return true end end
  return false
end

-- did the net ever give power? "yes" is remembered, "not yet" is asked again after 10 s
local function ever_produced(pe, id)
  pe.ever = pe.ever or {}
  local v = pe.ever[id]
  if v == true then return true end
  if v and game.tick - v < 600 then return false end
  local pole = pe.nets[id]
  local ok = true
  if pole and pole.valid then
    local okc, has = pcall(function() return next(pole.electric_network_statistics.output_counts) ~= nil end)
    ok = (not okc) or has
  end
  pe.ever[id] = ok and true or game.tick
  return ok
end

local function alive(pe, id)
  local r = pe.recent and pe.recent[id]
  if r and game.tick - r < RECENT then return true end
  return any_source(pe, id) and ever_produced(pe, id)
end

-- "none" (no power), "low" (not enough) or nil, and the set of nets with an outage. Up to REFS machines are polled per net
-- (one idle machine will not show an outage). If most of the net's machines are gone, the planet
-- will be rescanned soon
local function shortage_kind(pe)
  local st = defines.entity_status
  local kind, ids = nil, nil
  local frac = 0
  for id, list in pairs(pe.refs) do
    if type(list) == "userdata" then list = {list} end      -- old version format, until the next scan
    if alive(pe, id) then
      local good, n_none, n_low = 0, 0, 0
      for _, m in ipairs(list) do
        if m.valid then
          good = good + 1
          local status = m.status      -- hundreds of these a second, so no pcall: any entity has this field
          if status == st.no_power then n_none = n_none + 1
          elseif status == st.low_power then n_low = n_low + 1 end
        end
      end
      -- "no power" when at least half of the checked machines lack it; "not enough" when at least a quarter work below full
      -- power (one switched off or cut off machine is not an outage)
      local bad = n_none + n_low
      if good > 0 and bad / good > frac then frac = bad / good end
      if good > 0 and n_none * 2 >= good and n_none > 0 then
        kind = "none"; ids = ids or {}; ids[id] = true
      elseif good > 0 and bad >= 1 and bad * 4 >= good then
        if kind ~= "none" then kind = "low" end
        ids = ids or {}; ids[id] = true
      end
      if good * 2 < #list then pe.refs_bad = true end
    end
  end
  return kind, ids, frac
end

-- ---------------------------------------------------------------------------------------------- building search
-- Everything heavy goes in small steps: M.step in energy.lua gives a budget of game calls every other tick.
-- Poles are searched chunk by chunk, then accumulators, sources, machines and burners in the chunks around the poles
-- (a building always stands within reach of a pole), so no search ever walks a whole planet at once
local REFS = 6          -- machines polled per net
local SOURCES = 4       -- remembered sources per net
local BURNERS = 400
local NETS_CAP = 150    -- nets tracked on a planet: the ones with the most poles, the rest are small pieces
local CHUNK_COST = 8    -- one search in a chunk, in game calls
local SCAN_V = 3

local SOURCE_TYPES = {"generator", "burner-generator", "solar-panel", "fusion-generator", "lightning-attractor",
  "electric-energy-interface"}
local BURNER_TYPES = {"reactor", "boiler", "fusion-reactor", "burner-generator"}
-- the engine has all these types whatever mods are on; a type it does not know would be an error
local function known(list)
  local all, out = defines.prototypes and defines.prototypes.entity, {}
  for _, t in ipairs(list) do if not all or all[t] then out[#out + 1] = t end end
  return out
end
local function set_of(list) local s = {} for _, t in ipairs(list) do s[t] = true end return s end
local IS_SOURCE, IS_BURNER, IS_MACHINE = set_of(SOURCE_TYPES), set_of(BURNER_TYPES), set_of(CHECK_TYPES)
local GEAR_TYPES = {"accumulator", "generator", "burner-generator", "solar-panel", "fusion-generator", "lightning-attractor",
  "electric-energy-interface", "reactor", "boiler", "fusion-reactor"}
for _, t in ipairs(CHECK_TYPES) do GEAR_TYPES[#GEAR_TYPES + 1] = t end
SOURCE_TYPES, BURNER_TYPES, GEAR_TYPES = known(SOURCE_TYPES), known(BURNER_TYPES), known(GEAR_TYPES)

local function chunk_key(x, y) return (x + 32768) * 65536 + (y + 32768) end
local function chunk_area(x, y) return {{x * 32, y * 32}, {x * 32 + 32, y * 32 + 32}} end

-- remember a chunk with a pole (also called when a pole is built, so a far outpost is not lost until the next full pass)
local function add_pchunk(pe, x, y)
  local k = chunk_key(x, y)
  pe.pch_set = pe.pch_set or {}
  pe.pch = pe.pch or {}
  if pe.pch_set[k] then return end
  pe.pch_set[k] = true
  pe.pch[#pe.pch + 1] = x; pe.pch[#pe.pch + 1] = y
  local job = pe.scan_job      -- built while poles are searched: the list is about to be replaced
  if job and job.newp then job.newp[#job.newp + 1] = x; job.newp[#job.newp + 1] = y end
end
U.add_pchunk = add_pchunk

-- chunks with poles and the ring around them
local function near_poles(pe)
  local p = pe.pch or {}
  if pe.cch and pe.cch_n == #p and pe.cch_t == pe.pch_t then return pe.cch end
  local set, list = {}, {}
  for i = 1, #p, 2 do
    local x, y = p[i], p[i + 1]
    for dx = -1, 1 do
      for dy = -1, 1 do
        local k = chunk_key(x + dx, y + dy)
        if not set[k] then set[k] = true; list[#list + 1] = x + dx; list[#list + 1] = y + dy end
      end
    end
  end
  pe.cch, pe.cch_n, pe.cch_t = list, #p, pe.pch_t
  pe.cch_v = (pe.cch_v or 0) + 1
  return list
end

-- All chunks of a planet are listed once. After that poles are looked for where they were and in the ring around, and a
-- built pole reports its chunk itself, so the list follows the base without going through the whole map again
local function scan_start(s, pe)
  local chunks = pe.pch_t and near_poles(pe)
  if not chunks then
    chunks = {}
    for ch in s.get_chunks() do chunks[#chunks + 1] = ch.x; chunks[#chunks + 1] = ch.y end
  end
  pe.scan_job = {v = SCAN_V, stage = 1, chunks = chunks, i = 1, nn = 0, nets = {}, poles = {}, newp = {},
    acc = {}, cap = 0, acc_net = {}, iso = 0, gens = {}, refs = {}, burners = {}}
end

local function scan_poles(s, job, force, x, y)
  local list = s.find_entities_filtered{area = chunk_area(x, y), type = "electric-pole", force = force}
  if #list > 0 then job.newp[#job.newp + 1] = x; job.newp[#job.newp + 1] = y end
  for _, pole in ipairs(list) do
    local id = pole.electric_network_id
    if id then
      if not job.nets[id] then job.nets[id] = pole; job.nn = job.nn + 1 end
      job.poles[id] = (job.poles[id] or 0) + 1
    end
  end
  return #list
end

local function keep_biggest(job)
  if job.nn > NETS_CAP then
    local ids, poles = {}, job.poles
    for id in pairs(job.nets) do ids[#ids + 1] = id end
    table.sort(ids, function(a, b) if poles[a] ~= poles[b] then return poles[a] > poles[b] end return a < b end)
    for i = NETS_CAP + 1, #ids do job.nets[ids[i]] = nil end
    job.nn = NETS_CAP
  end
  job.poles = nil
end

-- an even sample of a net's machines however many it has: every n-th one, n doubles when the list is full
local function sample_machine(job, id, e)
  local r = job.refs[id]
  if not r then r = {n = 0, every = 1, list = {}}; job.refs[id] = r end
  if r.n % r.every == 0 and #r.list >= REFS * 2 then
    local half = {}
    for i = 1, #r.list, 2 do half[#half + 1] = r.list[i] end
    r.list, r.every = half, r.every * 2
  end
  if r.n % r.every == 0 then r.list[#r.list + 1] = e end
  r.n = r.n + 1
end

local function scan_gear(s, job, force, x, y)
  local list = s.find_entities_filtered{area = chunk_area(x, y), type = GEAR_TYPES, force = force}
  for _, e in ipairs(list) do
    local t, id = e.type, e.electric_network_id
    if IS_MACHINE[t] then
      if id and job.nets[id] then sample_machine(job, id, e) end
    else
      -- a building on a chunk border is found from both chunks: it counts where its centre is
      local pos = e.position
      if math.floor(pos.x / 32) == x and math.floor(pos.y / 32) == y then
        if t == "accumulator" then
          job.acc[#job.acc + 1] = e
          job.cap = job.cap + e.electric_buffer_size
          if id then job.acc_net[id] = (job.acc_net[id] or 0) + 1 else job.iso = job.iso + 1 end
        end
        if IS_SOURCE[t] and id then
          local gens = job.gens[id] or {}
          job.gens[id] = gens
          if #gens < SOURCES then gens[#gens + 1] = e end
          if t == "solar-panel" then job.solar = true end
        end
        if IS_BURNER[t] and #job.burners < BURNERS then job.burners[#job.burners + 1] = e end
      end
    end
  end
  return #list * 3
end

-- accumulators in a net where nobody consumes (or outside a net): nothing to power. Info, not an outage
local function has_consumers(pole)
  if not (pole and pole.valid) then return false end
  for name in pairs(pole.electric_network_statistics.input_counts) do
    local pr = prototypes.entity[name]
    if not (pr and pr.type == "accumulator") then return true end
  end
  return false
end

local function scan_finish(pe, job)
  for id, n in pairs(job.acc_net) do if not has_consumers(job.nets[id]) then job.iso = job.iso + n end end
  local refs, nr = {}, 0
  for id, r in pairs(job.refs) do
    local n = math.min(job.nn > 50 and 3 or REFS, #r.list)
    local pick = {}
    for k = 1, n do pick[k] = r.list[math.floor((k - 1) * #r.list / n) + 1] end
    refs[id] = pick
    nr = nr + n
  end
  -- panels are not asked for a status: they have no fuel to run out of
  local poll = {}
  for _, list in pairs(job.gens) do for _, e in ipairs(list) do if e.valid and e.type ~= "solar-panel" then poll[#poll + 1] = e end end end
  pe.nrefs = nr
  pe.nets, pe.refs, pe.acc, pe.acc_cap, pe.gens, pe.gpoll, pe.solar = job.nets, refs, job.acc, job.cap, job.gens, poll, job.solar
  pe.burners, pe.acc_iso, pe.bcache = job.burners, job.iso, nil
  pe.ever, pe.recent, pe.net_sum = {}, {}, {}
  pe.refs_v, pe.scan_v = 2, SCAN_V
  if not pe.scanned then pe.urgent = true end       -- the first numbers should not wait
  pe.scanned = game.tick
  pe.dirty, pe.refs_bad, pe.big = job.again, nil, nil
  pe.cnt_t = {}                                     -- something was built: count sources again as well
  pe.scan_job = nil
end

-- one step of the search, returns what is left of the budget; the search is over when pe.scan_job is nil
local function scan_step(s, pe, units)
  local job = pe.scan_job
  if job.v ~= SCAN_V then scan_start(s, pe) return 0 end
  local force = game.forces.player
  while units > 0 do
    local ch = job.stage == 1 and job.chunks or near_poles(pe)
    if job.i > #ch then
      if job.stage == 2 then scan_finish(pe, job) return units end
      local found = job.newp
      keep_biggest(job)
      job.stage, job.i, job.chunks, job.newp = 2, 1, nil, nil
      pe.pch, pe.pch_set, pe.pch_t = {}, {}, game.tick
      for i = 1, #found, 2 do add_pchunk(pe, found[i], found[i + 1]) end
    else
      local x, y = ch[job.i], ch[job.i + 1]
      job.i = job.i + 2
      units = units - CHUNK_COST - (job.stage == 1 and scan_poles or scan_gear)(s, job, force, x, y)
    end
  end
  return units
end

-- "space" sun where the platform is now: a location has its own value (in percent), in flight between the route's start and end values
-- by the part of the way covered. nil if it could not be found
local function plat_solar(pl)
  local function sip(name)
    local ok, v = pcall(function() return prototypes.space_location[name].solar_power_in_space end)
    return ok and type(v) == "number" and v or nil
  end
  local f = nil
  pcall(function()
    local conn = pl.space_connection
    if pl.space_location then
      f = sip(pl.space_location.name)
    elseif conn then
      local a, b = sip(conn.from.name), sip(conn.to.name)
      if a and b then f = a + (b - a) * math.max(0, math.min(1, pl.distance or 0)) end
    end
  end)
  return f and f / 100 or nil
end

-- sun on a surface: every solar panel has its own surface property ("solar-power" by default: for a planet it is
-- "sun in the atmosphere", for a platform "sun in space" where it flies now), power is divided by the property's default value.
-- Plus the common surface multiplier
local SPROP = {}
local function prop_default(name)
  local d = SPROP[name]
  if d == nil then
    d = false
    pcall(function()
      local v = prototypes.surface_property[name].default_value
      if type(v) == "number" and v > 0 then d = v end
    end)
    SPROP[name] = d
  end
  return d
end
local function solar_factor(s, prop)
  prop = prop or "solar-power"
  local f = 1
  pcall(function() f = (s.solar_power_multiplier or 1) end)
  pcall(function()
    local v = s.get_property(prop)
    local d = prop_default(prop)
    if type(v) == "number" and d then f = f * v / d end
  end)
  return f
end

local function sum(t) local n = 0; for _, v in pairs(t) do n = n + v end; return n end

-- ---------------------------------------------------------------------------------------------- building counts
-- How many sources and consumers of each name stand on a planet, in the same chunks around the poles, all wanted names in one pass.
-- want: {name = true when the qualities are needed}
local function count_start(pe, want)
  local names, q = {}, {}
  for n, need_q in pairs(want) do names[#names + 1] = n; q[n] = need_q and true or false end
  if #names == 0 then return end
  table.sort(names)
  near_poles(pe)
  pe.cjob = {names = names, q = q, i = 1, acc = {}, v = pe.cch_v}
end

-- one step, returns what is left of the budget; the counts are written when the pass is over and pe.cjob is nil
local function count_step(s, pe, units)
  local job = pe.cjob
  local ch = near_poles(pe)
  if job.v ~= pe.cch_v then job.i, job.acc, job.v = 1, {}, pe.cch_v end    -- the chunk list changed meanwhile: start over
  local force = game.forces.player
  while units > 0 and job.i <= #ch do
    local x, y = ch[job.i], ch[job.i + 1]
    job.i = job.i + 2
    units = units - CHUNK_COST
    for _, e in ipairs(s.find_entities_filtered{area = chunk_area(x, y), name = job.names, force = force}) do
      units = units - 3
      local pos = e.position
      if math.floor(pos.x / 32) == x and math.floor(pos.y / 32) == y then
        local nm = e.name
        local a = job.acc[nm]
        if not a then a = {}; job.acc[nm] = a end
        local qn = job.q[nm] and e.quality.name or "normal"
        a[qn] = (a[qn] or 0) + 1
      end
    end
  end
  if job.i <= #ch then return 0 end
  pe.cnt, pe.cntq, pe.cnt_t = pe.cnt or {}, pe.cntq or {}, pe.cnt_t or {}
  for _, nm in ipairs(job.names) do
    local per = job.acc[nm] or {}
    local total = 0
    for _, n in pairs(per) do total = total + n end
    pe.cnt[nm] = total > 0 and total or false
    pe.cntq[nm] = per
    pe.cnt_t[nm] = game.tick
  end
  pe.cjob = nil
  return units
end

-- "passport" of a building type: how much it gives and spends at best, with quality. Read from prototypes once
-- and remembered (not world state, recomputed the same for everyone on every load)
local PASS = {}
local function pass(name, quality)
  local q = quality or "normal"
  local k = name .. "|" .. q
  local p = PASS[k]
  if p == nil then
    p = false
    local pr = prototypes.entity[name]
    if pr then
      local okp, mp = pcall(function() return pr.get_max_energy_production(q) end)
      local okc, mc = pcall(function() return pr.get_max_energy_usage(q) end)
      p = {type = pr.type, maxp = (okp and type(mp) == "number") and mp * 60 or 0, maxc = (okc and type(mc) == "number") and mc * 60 or 0}
      if p.type == "solar-panel" then pcall(function() p.prop = pr.solar_panel_solar_coefficient_property.name end) end
      pcall(function()
        local dr = pr.electric_energy_source_prototype.drain
        if type(dr) == "number" then p.drain = dr * 60 end
      end)
    end
    PASS[k] = p
  end
  return p or nil
end

-- the same by a stored "name|quality" key
local function pass_key(k)
  local p = PASS[k]
  if p == nil then return pass(string.match(k, "^(.*)|([^|]*)$")) end
  return p or nil
end

-- maximum of sources of this name by quality; solar panels are multiplied by the surface multiplier
local function capacity_of(per, name, s)
  local c = 0
  for qn, n in pairs(per) do
    local p = pass(name, qn)
    if p and p.maxp > 0 then
      local w = n * p.maxp
      if p.type == "solar-panel" then w = w * solar_factor(s, p.prop) end
      c = c + w
    end
  end
  return c
end

-- how much energy is in the fuel of all burners (reactors, boilers): stock in the inventory and what is burning. Works with any fuel, modded too
local function fuel_of(e)
  local total = 0
  local inv = e.get_fuel_inventory()
  if inv then
    for _, c in ipairs(inv.get_contents()) do
      local pr = prototypes.item[c.name]
      if pr and pr.fuel_value then total = total + pr.fuel_value * c.count end
    end
  end
  local b = e.burner
  return b and total + (b.remaining_burning_fuel or 0) or total
end
U.shortage_kind = shortage_kind
U.scan_start = scan_start
U.scan_step = scan_step
U.SCAN_V = SCAN_V
U.capacity_of = capacity_of
U.sum = sum
U.fuel_of = fuel_of
U.BURNER_TYPES = BURNER_TYPES
U.count_start = count_start
U.count_step = count_step
U.pass = pass
U.pass_key = pass_key
U.SOURCE_TYPES = SOURCE_TYPES
U.GEAR_SET = set_of(GEAR_TYPES)
U.IS_MACHINE = IS_MACHINE
U.solar_factor = solar_factor
U.plat_solar = plat_solar
