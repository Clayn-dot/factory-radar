-- Factory Radar: quiz rocket. The real one is copied after all mods to pick up their changes
-- damage only to the launcher's force (players): enemies and nature are untouched
-- cliffs are left alone
-- tiles are NOT changed: on some planets the real rocket makes lava, which destroys everything
local proj = data.raw["projectile"]
if not (proj and proj["atomic-rocket"] and proj["atomic-bomb-wave"] and proj["atomic-bomb-ground-zero-projectile"]) then return end

local names = {["atomic-rocket"] = "tr-atomic-rocket", ["atomic-bomb-wave"] = "tr-atomic-wave",
  ["atomic-bomb-ground-zero-projectile"] = "tr-atomic-ground-zero"}

-- does this prototype change tiles in its effects?
local function changes_tiles(v, depth)
  if type(v) ~= "table" or (depth or 0) > 12 then return false end
  if v.type == "set-tile" then return true end
  for _, x in pairs(v) do
    if changes_tiles(x, (depth or 0) + 1) then return true end
  end
  return false
end
local function tile_effect_entity(name)
  if type(name) ~= "string" then return false end
  if name:find("^nuke%-effects%-") then return true end        -- base and Space Age effects
  for _, kind in ipairs({"explosion", "smoke-with-trigger", "fire", "sticker"}) do
    local e = data.raw[kind] and data.raw[kind][name]
    if e and changes_tiles(e) then return true end              -- same, but under another name from a foreign mod
  end
  return false
end

local function unwanted(x)
  return type(x) == "table" and (x.type == "destroy-cliffs" or x.type == "set-tile"
    or (x.type == "create-entity" and tile_effect_entity(x.entity_name)))
end

local function fix(t)
  if type(t) ~= "table" then return end
  for i = #t, 1, -1 do if unwanted(t[i]) then table.remove(t, i) end end
  -- effects can be one table instead of a list, and the game does not load an empty list
  for _, k in ipairs({"target_effects", "source_effects"}) do
    local e = t[k]
    if type(e) == "table" and not unwanted(e) then
      for i = #e, 1, -1 do if unwanted(e[i]) then table.remove(e, i) end end
    end
    if unwanted(e) or (type(e) == "table" and next(e) == nil) then t[k] = nil end
  end
  if t.type == "area" or t.type == "direct" then t.force = "same" end
  if type(t.projectile) == "string" and names[t.projectile] then t.projectile = names[t.projectile] end
  for _, v in pairs(t) do fix(v) end
end

local copies = {}
for from, to in pairs(names) do
  local c = table.deepcopy(proj[from])
  c.name = to
  fix(c.action)
  fix(c.final_action)
  copies[#copies + 1] = c
end
data:extend(copies)
