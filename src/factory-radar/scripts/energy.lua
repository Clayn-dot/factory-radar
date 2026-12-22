-- Factory Radar: power grids. Planet sampling, fast check and the window summary; the rest is in energy_*.lua
local C = require("scripts.core")
local U = require("scripts.energy_log")
local M = U.M
require("scripts.energy_scan")
require("scripts.energy_calc")
require("scripts.energy_platform")
local COUNT_EVERY, E, HIST, LOG, REDISCOVER, SAMPLE_GAP, open_entry = U.COUNT_EVERY, U.E, U.HIST, U.LOG, U.REDISCOVER, U.SAMPLE_GAP, U.open_entry
local track, capacity_of, push_long, shortage_kind, sum = U.track, U.capacity_of, U.push_long, U.shortage_kind, U.sum

local function is_stale(pe)
  if not pe.scanned or pe.scan_v ~= U.SCAN_V then return true end
  local age = game.tick - pe.scanned
  if age > REDISCOVER or (pe.dirty and age > 5 * 3600) or (pe.refs_bad and age > 3 * 3600) then return true end
  for _, pole in pairs(pe.nets) do if not pole.valid then return true end end
  return false
end

-- the counts come from a pass in small steps over the chunks with poles (U.count_step), never from a count over the whole planet at once
local function top_counts(pe, by_prod, by_cons)
  pe.cnt, pe.cntq, pe.cnt_t = pe.cnt or {}, pe.cntq or {}, pe.cnt_t or {}
  local cnt = pe.cnt
  if pe.cjob or not pe.pch then return cnt end      -- a pass is running, or the poles are not known yet
  local want, stale = {}, false
  local function pick(by, limit, need_q)
    local arr = {}
    for name, w in pairs(by) do arr[#arr + 1] = {name, w} end
    table.sort(arr, function(a, b) if a[2] ~= b[2] then return a[2] > b[2] end return a[1] < b[1] end)
    for i = 1, math.min(limit, #arr) do
      local name = arr[i][1]
      want[name] = want[name] or need_q
      local t = pe.cnt_t[name]
      if not t or game.tick - t > COUNT_EVERY then stale = true end
    end
  end
  pick(by_prod, 30, true)      -- all sources: the maximum depends on them (with quality)
  pick(by_cons, 5, false)
  if stale then
    U.count_start(pe, want)
    if pe.cjob then C.D().ework = true end
  end
  return cnt
end

local function source_capacity(pe, by_prod, s)
  local capw = 0
  for name, w in pairs(by_prod) do
    local per = pe.cntq[name]
    local c = per and capacity_of(per, name, s) or 0
    if c > 0 then capw = capw + c else capw = capw + w end
  end
  local made = sum(by_prod)
  if capw < made then capw = made end
  return capw
end

local function nosun_output(by_prod)
  local prod_ns = 0
  for name, w in pairs(by_prod) do
    local pr = prototypes.entity[name]
    if not (pr and pr.type == "solar-panel") then prod_ns = prod_ns + w end
  end
  return prod_ns
end

---------------------------------------------------------------- planet sample
-- A sample is a job: statistics of the nets are read (output and consumption of a net in one tick, so they match), then accumulators, burners and
-- generators in small steps, then the result is written. With thousands of accumulators this takes under a second, but no tick
-- carries all of it
local function sample_begin(s, key, pe)
  if is_stale(pe) and not pe.scan_job then U.scan_start(s, pe); C.D().ework = true end
  pe.urgent = nil
  local ids = {}
  for id in pairs(pe.nets) do ids[#ids + 1] = id end
  return {key = key, tick = game.tick, ids = ids, nets = {}, stage = "nets", i = 1, n = 0, miss = 0, fuel = 0,
    stored = 0, cap = 0, acc_n = 0, acc_short = 0, nofuel = 0, nofluid = 0}
end

local STAGES = {}
-- energy totals of every net with the tick they were read at. Nets that became one since the search are read once, not twice
function STAGES.nets(pe, job, units)
  pe.net_sum, pe.recent = pe.net_sum or {}, pe.recent or {}
  while units > 0 and job.i <= #job.ids do
    local id = job.ids[job.i]
    local pole = pe.nets[id]
    job.i = job.i + 1
    if pole and pole.valid then
      local cur = pole.electric_network_id or id
      local n = job.nets[cur]
      units = units - 2
      if not n then
        local fs = pole.electric_network_statistics
        n = {t = game.tick, prod = fs.output_counts, cons = fs.input_counts, made = 0}
        for _, j in pairs(n.prod) do n.made = n.made + j; units = units - 0.3 end
        for _ in pairs(n.cons) do units = units - 0.3 end
        units = units - 5
        job.nets[cur] = n
      end
      if pe.net_sum[id] and n.made > pe.net_sum[id] then pe.recent[id] = game.tick end     -- the net gives power right now
      pe.net_sum[id] = n.made
    end
  end
  if job.i > #job.ids then
    local fresh = pe.bcache and game.tick - pe.bcache.tick < 6000      -- burners are asked about every 100 seconds
    job.stage, job.i, job.ids = fresh and "acc" or "burners", 1, nil
  end
  return units
end

function STAGES.burners(pe, job, units)
  local st, list = defines.entity_status, pe.burners or {}
  while units > 0 and job.i <= #list do
    local e = list[job.i]
    job.i = job.i + 1
    units = units - 6
    if e.valid then
      job.n = job.n + 1
      if e.status == st.no_fuel then job.miss = job.miss + 1 end
      job.fuel = job.fuel + U.fuel_of(e)
    end
  end
  if job.i > #list then
    pe.bcache = {tick = game.tick, n = job.n, miss = job.miss, fuel = job.fuel}
    job.stage, job.i = "acc", 1
  end
  return units
end

function STAGES.acc(pe, job, units)
  local list, ids = pe.acc, pe.cur and pe.cur_ids or nil
  while units > 0 and job.i <= #list do
    local a = list[job.i]
    job.i = job.i + 1
    units = units - 2
    if a.valid then
      job.stored = job.stored + a.energy
      job.acc_n = job.acc_n + 1
      if not pe.acc_cap then job.cap = job.cap + a.electric_buffer_size; units = units - 1 end
      if ids then
        units = units - 1
        local id = a.electric_network_id
        if id and ids[id] then job.acc_short = job.acc_short + 1 end
      end
    elseif pe.acc_cap then
      -- one is gone: the remembered total is wrong now, so sizes are read one by one until the next search
      pe.acc_cap = nil
      job.i, job.stored, job.cap, job.acc_n, job.acc_short = 1, 0, 0, 0, 0
    end
  end
  if job.i > #list then job.stage, job.i = "gens", 1 end
  return units
end

function STAGES.gens(pe, job, units)
  local st, list = defines.entity_status, pe.gpoll or {}
  while units > 0 and job.i <= #list do
    local e = list[job.i]
    job.i = job.i + 1
    units = units - 2
    if e.valid then
      local status = e.status
      if status == st.no_fuel then job.nofuel = job.nofuel + 1
      elseif status == st.no_input_fluid then job.nofluid = job.nofluid + 1 end
    end
  end
  if job.i > #list then job.stage = "done" end
  return units
end

-- energy per second by name since the last sample; accumulators apart. Net by net: a net that was not there last time has
-- totals of its whole life, they are not what was made in these 20 seconds
local function rates(what, now, before)
  local by, acc = {}, 0
  for id, n in pairs(now) do
    local was = before[id] and before[id][what]
    local sec = was and (n.t - before[id].t) / 60 or 0
    for name, j in pairs(was and n[what] or {}) do
      local dj = j - (was[name] or 0)
      if dj > 0 and sec > 0 then by[name] = (by[name] or 0) + dj / sec end
    end
  end
  for name, w in pairs(by) do
    local pr = prototypes.entity[name]
    if pr and pr.type == "accumulator" then acc = acc + w; by[name] = nil end
  end
  return by, acc
end

-- only the newest samples need their breakdown by building, the rest of the hour keeps totals: a smaller save and a faster autosave
local DETAILED = 12
local function trim(hist)
  while #hist > HIST do table.remove(hist, 1) end
  local old = hist[#hist - DETAILED]
  if old and old.by_prod then
    old.storm = M.storm({old}) or nil
    old.by_prod, old.by_cons, old.cnt = nil, nil, nil
  end
end

local function sample_finish(s, pe, job)
  local last = pe.last
  if last and job.tick <= last.tick then return end      -- a newer sample was made meanwhile
  pe.last = {tick = job.tick, nets = job.nets}
  if not (last and last.nets) then return end
  local by_prod, acc_out = rates("prod", job.nets, last.nets)
  local by_cons, acc_in = rates("cons", job.nets, last.nets)
  local cnt = top_counts(pe, by_prod, by_cons)
  local bc, short = pe.bcache or {}, pe.cur
  local h = {tick = job.tick, cnt = cnt, prod = sum(by_prod), cons = sum(by_cons), acc_in = acc_in, acc_out = acc_out,
    -- the most the sources can give: how many stand times what one gives at best, with quality and this planet's sun
    capw = source_capacity(pe, by_prod, s), prod_ns = nosun_output(by_prod),
    stored = job.stored, cap = pe.acc_cap or job.cap, acc_n = job.acc_n, acc_short = job.acc_short, acc_iso = pe.acc_iso or 0,
    short = short, by_prod = by_prod, by_cons = by_cons, fuel = bc.fuel, fuel_n = bc.n, fuel_miss = bc.miss,
    g_nofuel = job.nofuel, g_nofluid = job.nofluid, solar = pe.solar or false}
  table.insert(pe.hist, h)
  trim(pe.hist)
  push_long(pe, job.tick, h.prod, h.cons, h.stored)
  local an = M.analyze({h = h, hist = pe.hist, long = pe.long, cur = short, cur_known = true, s = s})
  -- an open outage gets fresh causes (the fast check creates the record itself)
  local open = short and open_entry(job.key, "red")
  if open then
    if #an.reasons > 0 then open.why = an.reasons end
    open.cons, open.prod = h.cons, h.prod
  end
  M.warn_track(pe, job.key, an, short)
end

-- goes on with a sample; the second value is true when it is over
local function sample_step(s, pe, job, units)
  while job.stage ~= "done" do
    if units <= 0 then return units, false end
    units = STAGES[job.stage](pe, job, units)
  end
  sample_finish(s, pe, job)
  return units, true
end

-- a whole sample at once: only when an outage needs its numbers now
function M.sample(s)
  local key = C.loc(s)
  if not key then return end
  local pe = M.planet(key)
  sample_step(s, pe, sample_begin(s, key, pe), math.huge)
end

---------------------------------------------------------------- the worker
-- One small step every other tick, so the load is even: first the running sample, then building searches, then counts.
-- STEP is in game calls (well under a microsecond each); the queue lives in storage, so all players do the same
local STEP = 120
local LATE = 300         -- a job that takes longer than 5 seconds gets twice the budget, than 10 seconds three times and so on
local STEP_MAX = 480     -- so a megabase is still measured every 20 seconds and a tick never carries more than this

local function sample_work(d, units)
  local q = d.equeue
  local job = q[1]
  local done = true
  if job.plat then
    local pl = game.forces.player.platforms[job.plat]
    if pl and pl.valid and pl.surface and pl.surface.valid then units, done = M.plat_step(pl, job, units) end
  else
    local s = C.surface(job.key)
    if s and s.valid then
      local pe = M.planet(job.key)
      if not job.stage then job = sample_begin(s, job.key, pe); q[1] = job end
      units, done = sample_step(s, pe, job, units)
    end
  end
  if done then table.remove(q, 1) end
  return units
end

local function building_work(d, units)
  for _, what in ipairs({"scan", "count"}) do
    for key, pe in pairs(E()) do
      if (what == "scan" and pe.scan_job) or (what == "count" and pe.cjob) then
        local s = C.surface(key)
        if s and s.valid then U[what .. "_step"](s, pe, units) else pe.scan_job, pe.cjob = nil, nil end
        return
      end
    end
  end
  d.ework = nil      -- nothing left anywhere
end

function M.step()
  local d = C.D()
  local first = d.equeue and d.equeue[1]
  local units = STEP
  if first then
    first.since = first.since or game.tick
    units = math.min(STEP_MAX, STEP * (1 + math.floor((game.tick - first.since) / LATE)))
  end
  while units > 0 and d.equeue and d.equeue[1] do
    local ok, left = pcall(sample_work, d, units)
    if not ok then      -- a broken job must not stand in the way of the others
      table.remove(d.equeue, 1)
      log("Factory Radar error: " .. tostring(left))
      return
    end
    units = left
  end
  if units <= 0 or not d.ework then return end
  local ok, err = pcall(building_work, d, units)
  if not ok then
    for _, pe in pairs(E()) do pe.scan_job, pe.cjob = nil, nil end
    log("Factory Radar error: " .. tostring(err))
  end
end

-- who is sampled next: the planet and the platform measured longest ago, while the worker keeps up
function M.sample_due()
  local d = C.D()
  d.equeue = d.equeue or {}
  if d.equeue[1] then return end
  local best, best_t = nil, nil
  for _, s in pairs(game.surfaces) do
    local key = C.loc(s)
    if key then
      local pe = M.planet(key)
      local t = pe.urgent and -2 or pe.last and pe.last.tick or -1
      -- with a net about every 20 s, without one now and then (a new pole marks it "dirty")
      local gap = pe.urgent and 0 or next(pe.nets) and SAMPLE_GAP or 3600
      if game.tick - t >= gap and (not best_t or t < best_t) then best, best_t = key, t end
    end
  end
  if best then d.equeue[1] = {key = best} end
  local pbest, pt = nil, nil
  local pd = M.plat_data()
  for idx, pl in pairs(game.forces.player.platforms) do
    if pl.valid then
      local t = pd[idx] and pd[idx].tick or -1
      if game.tick - t >= SAMPLE_GAP and (not pt or t < pt) then pbest, pt = idx, t end
    end
  end
  if pbest then d.equeue[#d.equeue + 1] = {plat = pbest} end
end

-- at load time, where a pause is not seen: drop unfinished jobs (names of buildings could change) and list the chunks of new planets
function M.prepare()
  local d = C.D()
  d.equeue = {}
  for _, pe in pairs(E()) do pe.scan_job, pe.cjob = nil, nil end
  for _, pe in pairs(M.plat_data()) do pe.eq = nil end
  for _, s in pairs(game.surfaces) do
    local key = C.loc(s)
    if key then
      local pe = M.planet(key)
      if is_stale(pe) then U.scan_start(s, pe); d.ework = true end
    end
  end
end

-- fast outage check, several times a second. The load is shared: a call polls about FAST_BUDGET machines, planets that waited
-- longest go first; a big planet is checked less often (every 1-5 s), a small one every second. So an outage on any
-- planet is noticed within seconds however many planets and machines there are, and the red entry still waits 10 s
local FAST_BUDGET = 150
function M.fast()
  local due = {}
  for key, pe in pairs(E()) do
    local n = pe.nrefs or 0
    local t = pe.fast_t or -1
    if pe.refs and game.tick - t >= math.min(300, 60 * math.max(1, math.ceil(n / 100))) - 1
      and (next(pe.refs) or pe.cur or pe.pending or open_entry(key, "red") or open_entry(key, "warn")) then
      due[#due + 1] = {key = key, pe = pe, t = t, n = n}
    end
  end
  table.sort(due, function(a, b) if a.t ~= b.t then return a.t < b.t end return a.key < b.key end)
  local budget = FAST_BUDGET
  for i, d in ipairs(due) do
    if i > 1 and budget <= 0 then break end
    budget = budget - d.n
    local pe, key = d.pe, d.key
    pe.fast_t = game.tick
    local s = C.surface(key)
    if s and not s.valid then s = nil end
    local kind, frac = nil, 0
    if next(pe.refs) then
      local ok, k, ids, fr = pcall(shortage_kind, pe)
      kind = ok and k or nil
      frac = ok and fr or 0
      pe.cur_ids = ok and ids or nil
    end
    track(pe, key, s, kind, frac)
  end
end

-- changes when what the tab shows could have changed (the window is redrawn only then)
function M.sig()
  local parts = {}
  for key, pe in pairs(E()) do if pe.cur then parts[#parts + 1] = key .. ":" .. pe.cur end end
  local npl = 0
  for idx, pe in pairs(M.plat_data()) do
    if pe.cur then parts[#parts + 1] = "pf" .. idx .. ":" .. pe.cur end
    if not pe.empty and pe.h then npl = npl + 1 end
  end
  parts[#parts + 1] = "n" .. npl
  table.sort(parts)
  local log = LOG()
  local top = log[1]
  return table.concat(parts, ",") .. "|" .. #log .. "|" .. (top and (top.start .. ":" .. tostring(top.done) .. ":" .. (top.n or 1)) or "")
end

-- a platform built something: its list of buildings is made anew by the next sample
function M.on_platform_built(e)
  local pe = e.platform and e.platform.valid and M.plat_data()[e.platform.index]
  if pe then pe.eq_old = true end
end

-- a pole, accumulator or source was built: rescan the planet on the next sample
function M.on_built(ent)
  if not (ent and ent.valid) then return end
  local t = ent.type
  if t ~= "electric-pole" and not (U.GEAR_SET[t] and not U.IS_MACHINE[t]) then return end
  local key = C.loc(ent.surface)
  if not key then return end
  local pe = M.planet(key)
  pe.dirty = true      -- searched again by the next sample, at most once in 5 minutes
  if pe.scan_job then pe.scan_job.again = true end      -- the search may have passed this place already
  if t == "electric-pole" then
    local pos = ent.position
    U.add_pchunk(pe, math.floor(pos.x / 32), math.floor(pos.y / 32))
  end
end

-- summary for the window
function M.rows()
  local rows = {}
  for _, s in pairs(game.surfaces) do
    local key = C.loc(s)
    if key then
      local pe = M.planet(key)
      local h = pe.hist[#pe.hist]
      local nets = 0
      for _, pole in pairs(pe.nets) do if pole.valid then nets = nets + 1 end end
      rows[#rows + 1] = {key = key, s = s, h = h, hist = pe.hist, long = pe.long, nets = nets, cur = pe.cur, cur_known = true}
    end
  end
  table.sort(rows, function(a, b) return (a.h and a.h.prod or 0) > (b.h and b.h.prod or 0) end)
  return rows
end

return M
