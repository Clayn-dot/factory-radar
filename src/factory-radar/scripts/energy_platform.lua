-- Factory Radar: power grids: space platform sampling
local C = require("scripts.core")
local U = require("scripts.energy_log")
local M = U.M
local HIST, LOG, LOG_MAX, MERGE_GAP, close_entry, open_entry = U.HIST, U.LOG, U.LOG_MAX, U.MERGE_GAP, U.close_entry, U.open_entry
local plat_solar, push_long, slope, solar_factor = U.plat_solar, U.push_long, U.slope, U.solar_factor

---------------------------------------------------------------- space platforms
-- A platform has its own small net: solar panels, accumulators, machines. Measured about every 20 s (two bad checks in a row make
-- a journal entry). Red: machines lack power or have none, accumulators are empty and sources do not keep up, no sources,
-- working machines may draw more than the sources give. Yellow: charge running out, consumption near the limit
local PCONS = {"assembling-machine", "furnace", "lab", "inserter", "roboport", "radar", "lamp", "beacon", "mining-drill",
  "electric-turret", "asteroid-collector"}
local PCHECK = {["assembling-machine"] = true, furnace = true, lab = true, ["mining-drill"] = true}

function M.plat_data()
  local d = C.D()
  d.energy_plat = d.energy_plat or {}
  return d.energy_plat
end

local function plat_track(pe, key, kind, why, h)
  local now = game.tick
  local open = open_entry(key, "red")
  if kind then
    pe.ok = 0
    pe.bad = (pe.bad or 0) + 1
    pe.bad_since = pe.bad_since or now
    if open then
      local dt = math.min(now - (open.prev_t or now), 3000)
      if (open.prev_k or kind) == "none" then open.t_none = (open.t_none or 0) + dt else open.t_low = (open.t_low or 0) + dt end
      open.prev_t, open.prev_k = now, kind
      open.last, open.kind, open.why, open.plat = now, kind, why, pe.name
      open.cons, open.prod = h.cons, h.prod
      open.share = math.max(open.share or 0, h.share or 0)
    elseif pe.bad >= ((kind == "low") and 3 or 2) then
      local log = LOG()
      local again = nil
      for i, e in ipairs(log) do
        if e.key == key and e.done and (e.level or "red") == "red" and now - (e.last or 0) < MERGE_GAP then again = i; break end
      end
      if again then
        local e = table.remove(log, again)
        e.done, e.n, e.run, e.last = false, (e.n or 1) + 1, pe.bad_since, now
        e.prev_t, e.prev_k, e.kind, e.why, e.plat = nil, nil, kind, why, pe.name
        table.insert(log, 1, e)
      else
        table.insert(log, 1, {key = key, plat = pe.name, level = "red", start = pe.bad_since, run = pe.bad_since, last = now,
          kind = kind, why = why, n = 1, total = 0, done = false, t_none = 0, t_low = 0, share = h.share, cons = h.cons, prod = h.prod})
        while #log > LOG_MAX do table.remove(log) end
      end
      if now - (pe.warned or -1e9) > 30 * 3600 then
        pe.warned = now
        C.journal({"tr-msg.power-plat-" .. kind, pe.name})
      end
    end
  else
    pe.bad, pe.bad_since = 0, nil
    if open then
      pe.ok = (pe.ok or 0) + 1
      if pe.ok >= 2 then close_entry(open); pe.ok = 0 end
    end
  end
end

-- Buildings of a platform with everything that does not change between samples. Made anew after the platform built something,
-- when a building is gone, and every 10 minutes. Names and qualities of a big platform are read over several steps
local EQ_EVERY = 10 * 3600
local function buildings(s, pe, fresh_job)
  local eq = pe.eq
  if eq and not (fresh_job and (pe.eq_old or game.tick - eq.tick >= EQ_EVERY)) then return eq end
  local force = game.forces.player
  local function find(types) return s.find_entities_filtered{type = types, force = force} end
  -- poles are not needed on a platform: all electric buildings are in one net, and a net with no pole has no statistics
  eq = {tick = game.tick, acc = find("accumulator"), cap = 0, src = find(U.SOURCE_TYPES), power = {}, cons = find(PCONS), kind = {},
    burners = find(U.BURNER_TYPES), todo = 1}
  pe.eq, pe.eq_old = eq, nil
  return eq
end
local function read_kinds(eq, units)
  local na, ns, nc = #eq.acc, #eq.src, #eq.cons
  while units > 0 and eq.todo <= na + ns + nc do
    local i = eq.todo
    eq.todo = i + 1
    units = units - 2
    if i <= na then eq.cap = eq.cap + eq.acc[i].electric_buffer_size
    elseif i <= na + ns then
      local e = eq.src[i - na]
      local k = e.name .. "|" .. e.quality.name
      eq.power[k] = (eq.power[k] or 0) + 1
    else
      local e = eq.cons[i - na - ns]
      eq.kind[i - na - ns] = e.name .. "|" .. e.quality.name
    end
  end
  if eq.todo > na + ns + nc then eq.todo = nil end
  return units
end

-- what the sources can give: each has its own quality, solar panels get the "space" sun where the platform is now
local function source_power(s, pl, pe, power)
  local space_sun = plat_solar(pl)
  pe.sun = space_sun
  local maxp, non_solar = 0, 0
  for k, n in pairs(power) do
    local p = U.pass_key(k)
    if p and p.maxp > 0 then
      local sun = 1
      if p.type ~= "solar-panel" then non_solar = non_solar + n
      elseif p.prop and p.prop ~= "solar-power" then sun = solar_factor(s, p.prop)
      else sun = space_sun or solar_factor(s, p.prop) end
      maxp = maxp + p.maxp * sun * n
    end
  end
  return maxp, non_solar
end

-- consumption is estimated from machine states: a working one draws the maximum, an idle one only its idle draw
local function read_status(job, eq, units)
  local st = defines.entity_status
  while units > 0 and job.i <= #eq.cons do
    local i = job.i
    local status, p = eq.cons[i].status, U.pass_key(eq.kind[i])
    job.i = i + 1
    units = units - 1
    if p then
      local active = status == nil or status == st.working or status == st.low_power or status == st.no_power or status == st.normal
      if active then job.maxc = job.maxc + p.maxc; job.use = job.use + p.maxc else job.use = job.use + (p.drain or p.maxc / 30) end
      if PCHECK[p.type] then
        job.good = job.good + 1
        if status == st.no_power then job.n_none = job.n_none + 1 elseif status == st.low_power then job.n_low = job.n_low + 1 end
      end
    end
  end
  return units
end

-- accumulators, then sources (only that they still stand), then burners
local function read_rest(job, eq, units)
  local st = defines.entity_status
  local na, ns = #eq.acc, #eq.src
  while units > 0 and job.r <= na + ns + #eq.burners do
    local i = job.r
    job.r = i + 1
    units = units - 1
    if i <= na then job.stored = job.stored + eq.acc[i].energy
    elseif i <= na + ns then
      if not eq.src[i - na].valid then error("gone", 0) end
    else
      local e = eq.burners[i - na - ns]
      job.fuel_n = job.fuel_n + 1
      if e.status == st.no_fuel then job.fuel_miss = job.fuel_miss + 1 end
      job.fuel = job.fuel + U.fuel_of(e)
      units = units - 5
    end
  end
  return units
end

local function plat_state(c)
  local pe, srcs, cons, stored, cap, maxp, use = c.pe, c.srcs, c.cons, c.stored, c.cap, c.maxp, c.use
  local fill, ssl, fuel_n, fuel_miss, good, n_none, n_low = c.fill, c.ssl, c.fuel_n, c.fuel_miss, c.good, c.n_none, c.n_low
  local kind = nil
  local share = good > 0 and (n_none + n_low) / good or 0
  if good > 0 and n_none * 2 >= good and n_none > 0 then kind = "none"
  elseif good > 0 and (n_none + n_low) >= 1 and (n_none + n_low) * 4 >= good then kind = "low" end
  local reasons, score, notes = {}, 0, {}
  local function add(line, sc) reasons[#reasons + 1] = line; if sc > score then score = sc end end
  local pct = cap > 0 and math.floor(stored / cap * 100) or nil
  if kind == "none" then add({"tr-en.plat-why-none"}, 3) elseif kind == "low" then add({"tr-en.plat-why-low"}, 2) end
  local log_kind = kind
  local is_empty = false
  if cap > 0 and stored / cap < 0.02 and (maxp <= 0 or use >= maxp * 0.98) then
    add({"tr-en.plat-why-empty", pct}, 2)
    log_kind = log_kind or "empty"
    is_empty = true
  end
  if #srcs == 0 and #cons > 0 and use > 0 then add({"tr-en.plat-why-nosrc"}, 2) end
  if fuel_miss > 0 and (kind or use > maxp * 0.98) and fuel_miss * 2 >= fuel_n then
    add({"tr-en.why-nofuel", fuel_miss, fuel_n}, kind and 2 or 1)
  end
  if cap > 0 and stored / cap < 0.15 and use > maxp and not is_empty then add({"tr-en.plat-why-acc-low", pct}, 1) end
  if maxp > 0 and use >= maxp * 0.9 and score < 2 and not (fill and fill >= 0.995) then add({"tr-en.plat-why-limit", M.power(use), M.power(maxp)}, 1) end
  if ssl and ssl < 0 and stored > 0 and #pe.hist >= 8 and score < 2 then
    local eta = stored / -ssl
    if eta < 600 then add({"tr-en.why-acc-drain", math.max(1, math.floor(eta / 60 + 0.5)), M.power(-ssl)}, 1) end
  end
  pcall(M.series, pe.hist, pe.long, maxp, add, notes)
  return reasons, score, notes, log_kind, share
end

local function plat_finish(s, pl, pe, eq, job)
  local key = "pf" .. pl.index
  local now = game.tick
  local maxp, non_solar = source_power(s, pl, pe, eq.power)
  local stored, cap, use, good, n_none, n_low = job.stored, eq.cap, job.use, job.good, job.n_none, job.n_low
  local kind_hint = good > 0 and (n_none + n_low) >= 1 and (n_none + n_low) * 4 >= good
  -- history: an hour in 20 second steps, a day in 5 minute steps. Output is estimated from the charge: what is spent plus what goes into accumulators
  local entry = {tick = now, cons = use, stored = stored, cap = cap, fuel = job.fuel, prod = use}
  table.insert(pe.hist, entry)
  while #pe.hist > HIST do table.remove(pe.hist, 1) end
  local ssl = slope(pe.hist, "stored", 12)
  -- an estimate by machine maxima is an upper bound (the game counts "possible maximum" while they usually run lower). Refine:
  -- * only solar panels and accumulators charge or discharge: then consumption = panel output minus charge per second;
  -- * machines do not complain of a shortage: consumption cannot exceed what the sources give
  local fill = cap > 0 and stored / cap or nil
  if ssl and fill and fill > 0.005 and fill < 0.995 and maxp > 0 and non_solar == 0 then
    use = math.max(0, maxp - ssl)
  elseif maxp > 0 and use > maxp and not kind_hint then
    use = maxp
  end
  local prod_w = use
  if ssl and cap > 0 then prod_w = math.max(0, math.min(maxp > 0 and maxp or math.huge, use + ssl)) end
  entry.cons, entry.prod = use, prod_w
  push_long(pe, now, prod_w, use, stored)
  -- state: red only on facts, yellow on stock and trend
  local reasons, score, notes, log_kind, share = plat_state({pe = pe, srcs = eq.src, cons = eq.cons, stored = stored, cap = cap,
    maxp = maxp, use = use, fill = fill, ssl = ssl, fuel_n = job.fuel_n, fuel_miss = job.fuel_miss, good = good, n_none = n_none, n_low = n_low})
  pe.h = {prod = prod_w, cons = use, capw = maxp, maxc = job.maxc, stored = stored, cap = cap, acc_n = #eq.acc,
    acc_in = (ssl and ssl > 0) and ssl or 0, acc_out = (ssl and ssl < 0) and -ssl or 0, src_n = #eq.src, short = log_kind, share = share, est = true}
  pe.reasons, pe.score, pe.cur, pe.notes = reasons, score, log_kind, notes
  plat_track(pe, key, log_kind, reasons, pe.h)
end

-- one step of a platform sample: units left, true when it is over. A building that is gone gives an error on reading:
-- then the list is made anew and the sample starts over (once)
function M.plat_step(pl, job, units)
  local s = pl.surface
  local pd = M.plat_data()
  local pe = pd[pl.index]
  if not pe then pe = {}; pd[pl.index] = pe end
  pe.hist = pe.hist or {}
  pe.name, pe.tick = pl.name, game.tick
  local eq = buildings(s, pe, job.good == nil)
  if not job.good or job.made ~= eq.tick then
    job.i, job.made, job.use, job.maxc, job.good, job.n_none, job.n_low = 1, eq.tick, 0, 0, 0, 0, 0
    job.r, job.stored, job.fuel, job.fuel_n, job.fuel_miss = 1, 0, 0, 0, 0
  end
  if #eq.acc == 0 and #eq.src == 0 and #eq.cons == 0 then
    pe.empty, pe.h, pe.reasons, pe.score, pe.cur, pe.notes = true, nil, nil, 0, nil, nil
    plat_track(pe, "pf" .. pl.index, nil, nil, {})
    return units, true
  end
  pe.empty = nil
  local ok, left = true, units
  if eq.todo then
    ok, left = pcall(read_kinds, eq, units)
    if ok and eq.todo then return left, false end
  end
  if ok then ok, left = pcall(read_status, job, eq, left) end
  if ok and job.i <= #eq.cons then return left, false end
  if ok then ok, left = pcall(read_rest, job, eq, left) end
  if ok and job.r <= #eq.acc + #eq.src + #eq.burners then return left, false end
  if ok then
    plat_finish(s, pl, pe, eq, job)
    return left, true
  end
  pe.eq = nil
  if job.again then error(left, 0) end      -- not a missing building then: let the worker log it
  job.again, job.good = true, nil
  return 0, false
end

function M.sample_platform(pl)
  if not (pl.surface and pl.surface.valid) then return end
  local job, done = {}, false
  while not done do _, done = M.plat_step(pl, job, math.huge) end
end

-- platforms for the window: worst first
function M.plat_rows()
  local rows = {}
  local pd = M.plat_data()
  for _, pl in pairs(game.forces.player.platforms) do
    if pl.valid then
      local pe = pd[pl.index]
      if pe and not pe.empty and pe.h then
        rows[#rows + 1] = {name = pl.name, h = pe.h, reasons = pe.reasons or {}, notes = pe.notes or {}, score = pe.score or 0, kind = pe.cur, cur = pe.cur, cur_known = true}
      end
    end
  end
  table.sort(rows, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.name < b.name
  end)
  return rows
end
