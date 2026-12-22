-- Factory Radar: which items are science packs
-- "What a lab accepts" is not enough: mods have labs that take gears, steel or fish, technologies that cost them,
-- and other labs that copy the whole list. Everything here comes from prototypes, so the caches are multiplayer safe
local C = require("scripts.core")
local M = {}

local PACKS, PACK_SET = nil, nil      -- real packs: a lab takes it, a technology costs it, not a plain item
local OWN, OWN_SET = nil, nil         -- packs plus research data: made on a planet, turned into a pack elsewhere
local PLAIN_USES = 2                  -- from this many ordinary recipes an unnamed lab input is a plain item

local function calls_itself_science(it)
  if it.type == "tool" then return true end      -- packs were tools in 2.0, many mods still use it
  local text = it.name .. " " .. (it.subgroup and it.subgroup.name or "")
  for _, word in ipairs({"science", "research", "tech-card"}) do
    if string.find(text, word, 1, true) then return true end
  end
  return false
end

local function is_recycling(recipe)
  local ok, cats = pcall(function() return recipe.categories end)       -- a list in 2.1, one category in 2.0
  if not ok then ok, cats = pcall(function() return {recipe.category} end) end
  for _, c in pairs(ok and cats or {}) do if string.find(c, "recycling", 1, true) then return true end end
  return false
end

-- one ingredient recipes do not count: burning, unpacking and the like exist for any item
local function ordinary_uses(name, inputs)
  local n = 0
  local list = prototypes.get_recipe_filtered{{filter = "has-ingredient-item", elem_filters = {{filter = "name", name = name}}}}
  for _, r in pairs(list) do
    if not r.hidden and #r.ingredients > 1 and not is_recycling(r) then
      local for_science = false
      for _, pr in pairs(r.products) do if inputs[pr.name] then for_science = true end end
      if not for_science and #r.products > 0 then n = n + 1 end
    end
  end
  return n
end

local function is_plain(it, inputs)
  if calls_itself_science(it) then return false end
  if it.type ~= "item" or it.place_result or it.place_as_tile_result then return true end
  if (it.subgroup and it.subgroup.name == "barrel") or string.find(it.name, "%-barrel$") then return true end
  return ordinary_uses(it.name, inputs) >= PLAIN_USES
end

local function lab_inputs()
  local set, list = {}, {}
  for _, lab in pairs(prototypes.get_entity_filtered{{filter = "type", type = "lab"}}) do
    for _, name in pairs(lab.lab_inputs or {}) do
      if not set[name] and prototypes.item[name] then set[name] = true; list[#list + 1] = name end
    end
  end
  table.sort(list)
  return set, list
end

local function build()
  local inputs, list = lab_inputs()
  local costs = {}
  for _, t in pairs(prototypes.technology) do
    if not t.hidden then
      for _, ing in pairs(t.research_unit_ingredients) do costs[ing.name] = true end
    end
  end
  PACKS, PACK_SET, OWN, OWN_SET = {}, {}, {}, {}
  for _, name in ipairs(list) do
    if not is_plain(prototypes.item[name], inputs) then
      OWN[#OWN + 1] = name; OWN_SET[name] = true
      if costs[name] then PACKS[#PACKS + 1] = name; PACK_SET[name] = true end
    end
  end
end

-- a plain name in the statistics means normal quality only, packs of higher quality are asked one by one
local QUALS = nil
local function qualities()
  if not QUALS then
    QUALS = {}
    for name, q in pairs(prototypes.quality) do if not q.hidden then QUALS[#QUALS + 1] = name end end
    table.sort(QUALS)
  end
  return QUALS
end

-- made of each pack by quality: {pack = {quality = number}}. 2.1 gives the whole table in one read, 2.0 is asked one by one
local BY_QUALITY = nil
local function by_quality(stats)
  local out = {}
  local ok, all = true, nil
  if BY_QUALITY ~= false then ok, all = pcall(function() return stats.input_quality_counts end) end
  BY_QUALITY = ok and all ~= nil
  if BY_QUALITY then
    for q, list in pairs(all) do
      for _, name in ipairs(M.own()) do
        if list[name] and list[name] > 0 then out[name] = out[name] or {}; out[name][q] = list[name] end
      end
    end
    return out
  end
  local seen = stats.input_counts
  for _, name in ipairs(M.own()) do
    if seen[name] then
      for _, q in ipairs(qualities()) do
        local n = stats.get_input_count({name = name, quality = q})
        if n > 0 then out[name] = out[name] or {}; out[name][q] = n end
      end
    end
  end
  return out
end

-- What a surface made is asked from the game here only and kept in storage: n = packs over the whole game, rate = packs
-- per minute over 10 minutes, all qualities. Everything else in the mod reads the kept numbers
function M.renew(surface)
  local e = {n = {}, rate = {}}
  local ok, stats = pcall(game.forces.player.get_item_production_statistics, surface)
  if ok and stats then
    for name, per in pairs(by_quality(stats)) do
      local n, rate = 0, 0
      for q, v in pairs(per) do
        n = n + v
        if PACK_SET[name] then
          rate = rate + stats.get_flow_count{name = {name = name, quality = q}, category = "input",
            precision_index = defines.flow_precision_index.ten_minutes}
        end
      end
      e.n[name], e.rate[name] = n, rate
    end
  end
  local d = C.D()
  d.made = d.made or {}
  d.made[surface.index] = e
  return e
end

local function kept(surface)
  local made = C.D().made
  return made and made[surface.index] or M.renew(surface)
end
function M.counts(surface) return kept(surface).n end
function M.rates(surface) return kept(surface).rate end

function M.renew_all()
  C.D().made, C.D().madeq = nil, nil
  for _, s in pairs(game.surfaces) do if s.valid then M.renew(s) end end
end

-- once a minute all surfaces are queued, then one is renewed per call: a tick never pays for more than one
function M.renew_start()
  local d = C.D()
  if d.madeq then return end
  local queue, there = {}, {}
  for _, s in pairs(game.surfaces) do queue[#queue + 1] = s.index; there[s.index] = true end
  for index in pairs(d.made or {}) do if not there[index] then d.made[index] = nil end end
  d.madeq = queue
end
-- true when the last surface is done
function M.renew_step()
  local d = C.D()
  if not d.madeq then return false end
  local index = table.remove(d.madeq)
  local s = index and game.get_surface(index)
  if s and s.valid then M.renew(s) end
  if d.madeq[1] then return false end
  d.madeq = nil
  return true
end

-- the same packs as a list, biggest first
function M.made_here(surface)
  local out = {}
  for name, n in pairs((M.counts(surface))) do out[#out + 1] = {name, n} end
  table.sort(out, function(a, b) if a[2] ~= b[2] then return a[2] > b[2] end return a[1] < b[1] end)
  return out
end

function M.packs() if not PACKS then build() end return PACKS end
function M.is_pack(name) if not PACKS then build() end return PACK_SET[name] == true end
function M.own() if not OWN then build() end return OWN end
function M.is_own(name) if not OWN then build() end return OWN_SET[name] == true end

return M
