-- Every car the player wrecks comes back repaired and hunts them.
-- Swapping the car is the only thing that counts as a crash; resets and recoveries never do.

local M = {}
M.dependencies = {"gameplay_traffic", "core_groundMarkers", "core_vehicles"}

local im = ui_imgui
local logTag = "wreckHunt"

local cfg = {
  difficulty = im.IntPtr(2),     -- see difficultyLevels
  maxHunters = im.IntPtr(3),     -- once full, each new wreck takes the place of the oldest one
  showLabels = im.BoolPtr(true),
  scare = im.BoolPtr(true),      -- hunters drive with hazards and high beams on, and honk up close
  ambush = im.BoolPtr(true),     -- every third wreck comes head-on from the road ahead
  madness = im.IntPtr(0),        -- how recklessly the ordinary traffic drives, see madnessLevels
}
local cfgFile = "settings/wreckhunt_murqin.json"
local saveTimer                -- counts down after the last change, so dragging a slider does not write every frame

-- headStart: seconds before a fresh wreck wakes up
-- returnDelay: seconds the nearby hunters stay away after a car swap
local difficultyLevels = {
  {name = "Kolay", headStart = 7, returnDelay = 25},
  {name = "Normal", headStart = 4, returnDelay = 15},
  {name = "Zor", headStart = 2, returnDelay = 8},
}

-- Level 0 leaves the traffic to the game.
local madnessLevels = {
  [0] = {name = "Normal"},
  {name = "Aceleci", aggression = 0.5, lane = "on", avoid = "on"},
  {name = "Sinirli", aggression = 0.8, lane = "on", avoid = "on"},
  {name = "Manyak", aggression = 1.1, lane = "off", avoid = "on"},
  {name = "Psikopat", aggression = 1.5, lane = "off", avoid = "off"},
}
local madnessInterval = 2      -- the traffic system restores its own driving style whenever it respawns a car
local madnessTimer = 0
local jammed = {}              -- seconds each traffic car has been standing still with damage, by vehicle id

local goalRadius = 30
local recycleDist = 180       -- hunters further than this are brought back to the player
local stuckTime = 6
local stuckSpeed = 1.5
local clearRadius = 100       -- swapping cars sends the hunters inside this away, so the player can get going again
local resetClearRadius, resetClearTime = 40, 6 -- a reset only shakes off the ones right on top of the player
local respawnMin, respawnMax, respawnTarget = 45, 250, 60
local ambushMin, ambushMax, ambushTarget = 110, 170, 140 -- far enough not to pop up in plain sight
local ambushSpeed = 15
local honkDist = 25

local phase = "idle" -- idle, driving, finished
local menuOpen = im.BoolPtr(false)
local playerId
local crashCount, elapsed, distance = 0, 0, 0
local tickTimer, flashTimer = 0, 0
local hunters = {}            -- ordered oldest first: {id, number, wakeIn, stuck, awake, launch, dist, hiddenIn, cooldown, scareIn, honking, honkTimer}
local finishes = {}           -- finish placed by hand, by level name: {x, y, z}
local goalPos                 -- finish of the current run: the one placed by hand, else the map target
local goalArmed = false        -- a goal the player is already standing on must not end the run
local lastPos = vec3()
local pending                 -- wreck waiting to be spawned: {car = snapshot} or {vehId = id}, plus clearNear after a car swap
local lastDecision            -- {counted, car, vehId, hunterId, evicted}, for the undo key
local replacedCar
local wasReset = false
local graveyard = {}          -- names of the wrecked cars, in crash order
local greeted = false          -- once per game session, or it would pop up on every map change
local up = vec3(0, 0, 1)

local function notify(msg, kind)
  ui_message(msg, 5, "wreckHunt", kind or "warning")
end

local function saveConfig()
  local data = {}
  for k, ptr in pairs(cfg) do data[k] = ptr[0] end
  data.finishes = finishes
  jsonWriteFile(cfgFile, data, true)
end

local function loadConfig()
  local data = jsonReadFile(cfgFile)
  if type(data) ~= "table" then return end
  for k, ptr in pairs(cfg) do
    if type(data[k]) == type(ptr[0]) then ptr[0] = data[k] end
  end
  if type(data.finishes) == "table" then finishes = data.finishes end
  if not madnessLevels[cfg.madness[0]] then cfg.madness[0] = 0 end
  if not difficultyLevels[cfg.difficulty[0]] then cfg.difficulty[0] = 2 end
end

local function flatDir(dir)
  local res = vec3(dir.x, dir.y, 0)
  if res:squaredLength() < 1e-4 then return vec3(0, 1, 0) end
  res:normalize()
  return res
end

local function findHunter(vehId)
  for i, h in ipairs(hunters) do
    if h.id == vehId then return i, h end
  end
end

-- Returns a road position and the direction along that road closest to the wanted one.
local function snapToRoad(spot, wantedDirFn)
  local pos, dir = gameplay_traffic_trafficUtils.finalizeSpawnPoint(spot.pos, spot.dir, spot.n1, spot.n2)
  dir = flatDir(dir)
  if dir:dot(wantedDirFn(pos)) < 0 then dir = -dir end
  return pos, dir
end

local function findRoadSpot(origin, searchDir, wantedDirFn, allowFar)
  local spot, valid = gameplay_traffic_trafficUtils.findSafeSpawnPoint(vec3(origin), vec3(searchDir), respawnMin, respawnMax, respawnTarget)
  -- With no free road nearby the game falls back to spots up to 2 km away.
  if not valid or not allowFar and spot.pos:distance(origin) > recycleDist then return end
  return snapToRoad(spot, wantedDirFn)
end

-- The route search branches off at random in cities, so it takes a few tries to stay on the road ahead.
local function findAmbushSpot(origin, ahead, wantedDirFn)
  for _ = 1, 6 do
    local spot, valid = gameplay_traffic_trafficUtils.findSpawnPointOnRoute(vec3(origin), vec3(ahead), ambushMin, ambushMax, ambushTarget, {pathRandomization = 0.2})
    if valid then
      local offset = spot.pos - origin
      local dist = offset:length()
      if dist < recycleDist and offset:dot(ahead) > 0.6 * dist then return snapToRoad(spot, wantedDirFn) end
    end
  end
end

local function commandHunter(h)
  local veh = getObjectByID(h.id)
  if not veh or not playerId then return end
  veh:queueLuaCommand(string.format(
    'ai.setMode("chase") ai.setTargetObjectID(%d) ai.setAggressionMode("off") ai.setAggression(1) ai.setSpeedMode("off") ai.driveInLane("off")',
    playerId))
end

local function setHorn(h, on)
  h.honking = on
  local veh = getObjectByID(h.id)
  if veh then veh:queueLuaCommand(string.format('electrics.horn(%s)', on)) end
end

local function setScare(h, on)
  local veh = getObjectByID(h.id)
  if not veh then return end
  veh:queueLuaCommand(string.format('electrics.set_warn_signal(%d) electrics.setLightsState(%d)', on and 1 or 0, on and 2 or 0))
  if not on then setHorn(h, false) end
end

local function updateScare(h, dt)
  if h.scareIn then
    h.scareIn = h.scareIn - dt
    if h.scareIn > 0 then return end
    h.scareIn = nil
    setScare(h, cfg.scare[0])
  end
  h.honkTimer = (h.honkTimer or 0) - dt
  if h.honkTimer > 0 then return end
  if h.honking then
    setHorn(h, false)
    h.honkTimer = 1 + math.random() * 2
  elseif cfg.scare[0] and h.dist < honkDist then
    setHorn(h, true)
    h.honkTimer = 0.3 + math.random() * 0.7
  end
end

local function isAmbusher(h)
  return cfg.ambush[0] and h.number % 3 == 0
end

local function placeHunter(h, pos, dir, speed)
  local veh = getObjectByID(h.id)
  if not veh then return end
  spawn.safeTeleport(veh, pos, quatFromDir(dir, up))
  h.stuck = 0
  -- The teleport resets physics over the next frames, which would swallow a push given right away.
  h.launch = speed and speed > 5 and {delay = 0.15, vel = dir * speed} or nil
  h.scareIn = 0.4 -- the same reset switches the lights off
  commandHunter(h)
end

local function recycleHunter(h)
  h.stuck = 0
  h.cooldown = 3 -- without it a failed or distant placement would repeat the road search every frame
  local data = map.objects[playerId]
  if not data then return false end
  local target = vec3(data.pos)
  local ahead = flatDir(data.dirVec)
  local towardsPlayer = function(p) return flatDir(target - p) end
  local pos, dir
  local speed = math.min(data.vel:length(), 40)
  local ambushing = false
  if isAmbusher(h) then
    pos, dir = findAmbushSpot(target, ahead, towardsPlayer)
    if pos then speed, ambushing = ambushSpeed, true end
  end
  if not pos then pos, dir = findRoadSpot(target, -ahead, towardsPlayer) end
  if not pos then return false end
  if h.hiddenIn then
    h.hiddenIn = nil
    getObjectByID(h.id):setActive(1)
  end
  placeHunter(h, pos, dir, speed)
  return true, ambushing
end

local function wakeHunter(h)
  h.awake = true
  local veh = getObjectByID(h.id)
  if not veh then return end
  local pos = veh:getPosition()
  local _, _, roadDist = map.findClosestRoad(pos)
  local player = map.objects[playerId]
  local tooClose = player and pos:distance(player.pos) < respawnMin -- it would ram a player who just swapped cars
  local ambushing = false
  if roadDist and roadDist < 10 and not tooClose and not isAmbusher(h) then
    placeHunter(h, pos, flatDir(veh:getDirectionVector()))
  else -- also when it ended up down a cliff or in the water, where it could never drive out
    local placed
    placed, ambushing = recycleHunter(h)
    if not placed then
      commandHunter(h)
      h.scareIn = 0
    end
  end
  notify(string.format(ambushing and "%d. hurda pusuya yattı, önüne dikkat!" or "%d. hurda uyandı, peşine düştü!", h.number))
end

local function adoptPlayerVehicle(vehId)
  playerId = vehId
  local i, h = findHunter(vehId)
  if i then
    getObjectByID(vehId):queueLuaCommand('ai.setMode("disabled")')
    setScare(h, false)
    table.remove(hunters, i)
  end
  for _, other in ipairs(hunters) do
    if other.awake then commandHunter(other) end
  end
end

local function snapshotCar(veh)
  local metallic = veh:getMetallicPaintData()
  return {
    model = veh.jbeam,
    config = veh.partConfig,
    paint = createVehiclePaint(veh.color, metallic[1]),
    paint2 = createVehiclePaint(veh.colorPalette0, metallic[2]),
    paint3 = createVehiclePaint(veh.colorPalette1, metallic[3]),
  }
end

local function hideHunter(h, seconds)
  h.hiddenIn = seconds
  h.dist, h.launch = nil, nil
  if h.honking then setHorn(h, false) end
  local veh = getObjectByID(h.id)
  if veh then veh:setActive(0) end
end

-- Takes the oldest hunters out until the pack fits. They are only parked, so undoing the last crash can bring them back.
local function evictOldest()
  local evicted = {}
  while #hunters > cfg.maxHunters[0] do
    local oldest = table.remove(hunters, 1)
    hideHunter(oldest, 0)
    table.insert(evicted, oldest)
  end
  return evicted
end

local function deleteCars(list)
  for _, h in ipairs(list) do
    local veh = getObjectByID(h.id)
    if veh then veh:delete() end
  end
end

local function deleteEvicted()
  if not lastDecision or not lastDecision.evicted then return end
  local evicted = lastDecision.evicted
  lastDecision.evicted = nil -- detached first, see clearHunters
  deleteCars(evicted)
end

local function addHunter(veh)
  veh.playerUsable = false -- keeps Tab from cycling through the pack
  table.insert(hunters, {id = veh:getID(), number = crashCount, wakeIn = difficultyLevels[cfg.difficulty[0]].headStart, stuck = 0, awake = false})
  return evictOldest()
end

-- The player keeps the car they are in, so the wreck is a copy parked on the road behind them.
local function spawnWreckCopy(car)
  local data = map.objects[playerId]
  if not data then return end
  local target = vec3(data.pos)
  local pos, dir = findRoadSpot(target, -flatDir(data.dirVec), function(p) return flatDir(target - p) end, true)
  if not pos then return end
  return core_vehicles.spawnNewVehicle(car.model, {
    config = car.config, paint = car.paint, paint2 = car.paint2, paint3 = car.paint3,
    pos = pos, rot = quatFromDir(dir, up), autoEnterVehicle = false,
  })
end

local function carName(model)
  local info = core_vehicles.getModel(model).model or {}
  if not info.Name then return model end
  return info.Brand and info.Brand .. " " .. info.Name or info.Name
end

local function countCrash(wreck)
  local original = wreck.vehId and getObjectByID(wreck.vehId)
  if not original and not wreck.car then return end -- the old car was deleted before it could turn into a wreck
  deleteEvicted()
  crashCount = crashCount + 1
  graveyard[crashCount] = carName(original and original.jbeam or wreck.car.model)
  flashTimer = 2.5
  local veh = original or spawnWreckCopy(wreck.car)
  local evicted
  if veh then
    evicted = addHunter(veh)
  else
    log("W", logTag, "could not spawn the wreck")
    notify("Hurda gelemedi ama kazayı saydık.")
  end
  lastDecision = {counted = true, car = wreck.car, vehId = wreck.vehId, hunterId = veh and veh:getID(), evicted = evicted}
end

local function removeHunter(vehId, keepCar)
  local i, h = findHunter(vehId)
  if i then table.remove(hunters, i) end
  local veh = getObjectByID(vehId)
  if not veh then return end
  if keepCar then
    veh.playerUsable = true
    veh:queueLuaCommand('ai.setMode("stop")')
    if h then setScare(h, false) end
  else
    veh:delete()
  end
end

-- Hidden hunters are deactivated instead of deleted: spawning them again mid-drive would stall the game.
local function hideNearbyHunters(radius, seconds)
  local data = map.objects[playerId]
  if not data then return end
  local hidden = 0
  for _, h in ipairs(hunters) do
    local veh = getObjectByID(h.id)
    if veh and not h.hiddenIn and veh:getPosition():distance(data.pos) < radius then
      hideHunter(h, seconds + hidden * 2) -- one at a time, so they do not land on each other
      hidden = hidden + 1
    end
  end
end

-- Nobody comes back while the player is still busy swapping cars.
local function delayHiddenHunters()
  local count = 0
  for _, h in ipairs(hunters) do
    if h.hiddenIn then
      h.hiddenIn = math.max(h.hiddenIn, 6 + count * 2)
      count = count + 1
    end
  end
end

local function returnHunter(h)
  h.awake = true
  if not recycleHunter(h) then h.hiddenIn = 3 end -- the player is away from any road; try again shortly
end

local function flipLastDecision()
  if phase ~= "driving" then return end
  if not lastDecision then return notify("İptal edilecek kaza yok.", "info") end
  if lastDecision.counted then
    -- without a copy the hunter is the player's own old car
    if lastDecision.hunterId then removeHunter(lastDecision.hunterId, not lastDecision.car) end
    for i, h in ipairs(lastDecision.evicted or {}) do
      h.hiddenIn = 1
      table.insert(hunters, i, h)
    end
    lastDecision.evicted = nil
    graveyard[crashCount] = nil
    crashCount = crashCount - 1
    flashTimer = 0
    lastDecision.counted = false
    notify("Tamam, bunu kazadan saymadık.", "info")
  elseif lastDecision.car or lastDecision.vehId ~= playerId and getObjectByID(lastDecision.vehId) then
    pending = {car = lastDecision.car, vehId = lastDecision.vehId}
  end
end

local function isCareer()
  return career_career and career_career.isActive()
end

local function applyMadness()
  local level = madnessLevels[cfg.madness[0]]
  if not level.aggression then return end
  local drivenId = be:getPlayerVehicleID(0) -- the list keeps a traffic car even after the player gets into it
  local traffic = gameplay_traffic.getTrafficData()
  for _, id in ipairs(gameplay_traffic.getTrafficAiVehIds()) do
    local veh, data = getObjectByID(id), traffic[id]
    -- Police and suspects in a pursuit are driven by their own role.
    if veh and data and data.roleName == "standard" and id ~= drivenId and not findHunter(id) then
      veh:queueLuaCommand(string.format('ai.setSpeedMode("off") ai.setAggressionMode("off") ai.setAggression(%.2f) ai.driveInLane("%s") ai.setAvoidCars("%s")',
        level.aggression, level.lane, level.avoid))
    end
  end
end

-- Mad traffic wrecks itself, and the wrecks would block the road for good.
local function clearJams()
  if cfg.madness[0] == 0 then return end
  local player = map.objects[be:getPlayerVehicleID(0)]
  for _, id in ipairs(gameplay_traffic.getTrafficAiVehIds()) do
    local data = map.objects[id]
    local stuck = data and data.vel:length() < 1 and (data.damage or 0) > 1000
    jammed[id] = stuck and (jammed[id] or 0) + madnessInterval or nil
    if stuck and jammed[id] >= 8 and player and data.pos:distance(player.pos) > 40 then
      jammed[id] = nil
      gameplay_traffic.forceTeleport(id)
    end
  end
end

local function onMadnessChanged()
  if isCareer() then return end
  if cfg.madness[0] == 0 then
    gameplay_traffic.setTrafficVars({aiMode = "traffic", aiAware = "auto"})
  else
    applyMadness()
  end
end

local function clearHunters()
  deleteEvicted()
  local old = hunters
  hunters = {} -- detached first: each delete fires onVehicleDestroyed, which edits the live list
  deleteCars(old)
end

local function stop()
  phase = "idle"
  clearHunters()
  playerId, pending, lastDecision, replacedCar = nil, nil, nil, nil
end

local function start()
  if isCareer() then return notify("Bu mod kariyerde çalışmıyor, serbest sürüşe geç.", "danger") end
  local veh = getPlayerVehicle(0)
  if not veh or veh:getJBeamFilename() == "unicycle" then return notify("Önce bir araca bin.", "danger") end
  if not next(map.getMap().nodes) then return notify("Bu haritada arabaların süreceği yol yok, başka harita aç.", "danger") end
  stop()
  crashCount, elapsed, distance, tickTimer, flashTimer = 0, 0, 0, 0, 0
  goalPos, goalArmed = nil, false
  graveyard = {}
  lastPos:set(veh:getPosition())
  adoptPlayerVehicle(veh:getID())
  phase = "driving"
  menuOpen[0] = false
  if commands.isFreeCamera() then commands.setGameCamera() end -- the player may still be up in the air after placing the finish
  notify("Başladık! Araba değiştirince eskisi peşine düşecek.", "info")
end

local function finish()
  phase = "finished"
  for _, h in ipairs(hunters) do
    local veh = getObjectByID(h.id)
    if veh then veh:queueLuaCommand('ai.setMode("stop")') end
    if h.honking then setHorn(h, false) end
  end
end

local function getPlacedFinish()
  local f = finishes[getCurrentLevelIdentifier() or ""]
  return f and vec3(f[1], f[2], f[3])
end

local function setPlacedFinish(pos)
  local level = getCurrentLevelIdentifier()
  if not level then return end
  finishes[level] = pos and {pos.x, pos.y, pos.z}
  saveTimer = 0
end

-- With the free camera the player points at the spot, otherwise it is where the car stands.
local function placeFinish()
  if commands.isFreeCamera() then
    local from, dir, range = core_camera.getPosition(), core_camera.getForward(), 3000
    local dist = castRayStatic(from, dir, range)
    if dist >= range then return notify("Orada zemin yok, yere doğru bak.", "danger") end
    setPlacedFinish(from + dir * dist)
    notify("Bitiş kondu! Shift+C ile arabana dön.", "info")
  else
    local veh = getPlayerVehicle(0)
    if not veh then return end
    setPlacedFinish(veh:getPosition())
    notify("Bitiş kondu! Oraya varınca kurtulursun.", "info")
  end
end

local function updateGoal(pos)
  local target = getPlacedFinish() or core_groundMarkers.getTargetPos()
  if type(target) == "string" then
    local node = map.getMap().nodes[target]
    target = node and node.pos
  end
  if target then
    if not goalPos or goalPos:distance(target) > 1 then goalArmed = false end
    goalPos = vec3(target)
  elseif goalPos and goalPos:distance(pos) > goalRadius * 2 then
    goalPos = nil -- the route was cancelled; near the goal the game clears it by itself on arrival
  end
  if not goalPos then return false end
  local inside = goalPos:distance(pos) < goalRadius
  if not inside then goalArmed = true end
  return inside and goalArmed
end

local function updateHunters(dt, playerPos)
  for _, h in ipairs(hunters) do
    if h.hiddenIn then
      h.hiddenIn = h.hiddenIn - dt
      if h.hiddenIn <= 0 then returnHunter(h) end
    elseif h.awake then
      local data = map.objects[h.id]
      if data then
        h.dist = data.pos:distance(playerPos)
        if h.launch then
          h.launch.delay = h.launch.delay - dt
          if h.launch.delay <= 0 then
            local veh = getObjectByID(h.id)
            veh:applyClusterVelocityScaleAdd(veh:getRefNodeId(), 1, h.launch.vel.x, h.launch.vel.y, h.launch.vel.z)
            h.launch = nil
          end
        end
        local slow = data.vel:length() < stuckSpeed and h.dist > 15
        h.stuck = slow and h.stuck + dt or 0
        updateScare(h, dt)
        h.cooldown = math.max(0, (h.cooldown or 0) - dt)
        if h.cooldown <= 0 and (h.stuck > stuckTime or h.dist > recycleDist) then recycleHunter(h) end
      end
    else
      h.wakeIn = h.wakeIn - dt
      if h.wakeIn <= 0 then wakeHunter(h) end
    end
  end
end

local function updateGame(dt)
  local data = playerId and map.objects[playerId]
  if not data then return end
  elapsed = elapsed + dt
  updateHunters(dt, data.pos)

  replacedCar = nil -- a replacement finishes within one frame, so a leftover means it failed
  flashTimer = math.max(0, flashTimer - dt)
  if wasReset then
    wasReset = false
    if not pending then hideNearbyHunters(resetClearRadius, resetClearTime) end -- a car swap resets too, and clears more
  end
  if pending then
    local wreck = pending
    pending = nil
    if wreck.clearNear then
      delayHiddenHunters()
      hideNearbyHunters(clearRadius, difficultyLevels[cfg.difficulty[0]].returnDelay)
    end
    countCrash(wreck)
  end

  tickTimer = tickTimer + dt
  if tickTimer < 0.25 then return end
  tickTimer = 0
  local step = data.pos:distance(lastPos)
  if step < 50 then distance = distance + step end -- larger steps are teleports
  lastPos:set(data.pos)
  if updateGoal(data.pos) then finish() end
end

local white, red, yellow = im.ImVec4(1, 1, 1, 1), im.ImVec4(1, 0.42, 0.36, 1), im.ImVec4(1, 0.8, 0.2, 1)
local hint = im.ImVec4(0.75, 0.79, 0.85, 1) -- the theme draws disabled text in red, which reads as an error

local function centeredText(text, color, scale)
  im.SetWindowFontScale(scale)
  im.SetCursorPosX((im.GetWindowWidth() - im.CalcTextSize(text).x) * 0.5)
  im.TextColored(color, text)
end

local function drawGraveyard(scale)
  if not graveyard[1] then return end
  im.Separator()
  centeredText("HURDALIK", red, scale)
  local shown = math.min(#graveyard, 6) -- a longer list would reach down over the car
  for i = 1, shown do centeredText(string.format("#%d  %s", i, graveyard[i]), white, 0.75 * scale) end
  if #graveyard > shown then centeredText(string.format("ve %d hurda daha", #graveyard - shown), white, 0.75 * scale) end
end

-- Shown all the time, so it holds only the size of the pack; the distance comes up once a hunter is close.
local function drawChase(scale)
  local nearest
  for _, h in ipairs(hunters) do
    if h.awake and h.dist and (not nearest or h.dist < nearest) then nearest = h.dist end
  end
  centeredText(string.format("PEŞİNDE: %d", #hunters), white, scale)
  if nearest and nearest < 40 then centeredText(string.format("DİBİNDE! %d m", math.floor(nearest)), red, 1.4 * scale) end
end

local function drawHud()
  local finished, crashed = phase == "finished", flashTimer > 0
  local tip = crashCount == 0 and elapsed < 20
  if not (finished or crashed or tip or hunters[1]) then return end
  local view = im.GetMainViewport()
  local scale = view.Size.y / 1080 * 2.2
  local width = ((finished or crashed or tip) and 330 or 150) * scale
  im.SetNextWindowPos(im.ImVec2(view.Pos.x + (view.Size.x - width) * 0.5, view.Pos.y + 10 * scale))
  im.SetNextWindowSize(im.ImVec2(width, 0))
  im.SetNextWindowBgAlpha(0.82)
  local flags = bit.bor(im.WindowFlags_NoDecoration, im.WindowFlags_NoMove, im.WindowFlags_NoSavedSettings,
    im.WindowFlags_NoNavFocus, im.WindowFlags_NoInputs, im.WindowFlags_AlwaysAutoResize)
  if im.Begin("##wreckHuntHud", nil, flags) then
    im.PushFont3("cairo_bold")
    if finished then
      centeredText("KURTULDUN!", yellow, 1.6 * scale)
      centeredText(string.format("%d kaza  |  %d:%02d  |  %s km", crashCount, math.floor(elapsed / 60), math.floor(elapsed % 60), (string.format("%.1f", distance / 1000):gsub("%.", ","))), white, scale)
      drawGraveyard(scale)
      im.Separator()
      centeredText("Yeniden başla / kapat: F3", hint, 0.7 * scale)
    elseif crashed then
      centeredText(graveyard[crashCount], red, 1.3 * scale)
      centeredText("hurdaya çıktı", white, scale)
    elseif tip then
      centeredText("Kaza yap, sonra yeni araba seç!", yellow, scale)
    else
      drawChase(scale)
    end
    im.PopFont()
  end
  im.End()
end

local labelColor, labelBg = ColorF(1, 1, 1, 1), ColorI(170, 20, 20, 200)
-- The debug text font has no "Ş" or "İ", so the labels in the world avoid them.
local beamColor = ColorF(1, 0.8, 0.1, 0.35)
local finishText, finishBg = ColorF(0, 0, 0, 1), ColorI(255, 205, 40, 230)
-- Only while the menu is open, to show where the finish was put: during the chase nothing points the way to it.
local function drawFinish()
  local pos = menuOpen[0] and getPlacedFinish()
  if not pos then return end
  debugDrawer:drawCylinder(pos, pos + vec3(0, 0, 80), 1.5, beamColor)
  debugDrawer:drawTextAdvanced(pos + vec3(0, 0, 6), String("BURAYA KAÇ"), finishText, true, false, finishBg)
end

local function drawLabels()
  for _, h in ipairs(hunters) do
    local data = not h.hiddenIn and map.objects[h.id]
    if data then
      local text = not h.awake and string.format("HURDA #%d: %d sn", h.number, math.ceil(math.max(0, h.wakeIn)))
        or string.format((h.dist or 0) > 50 and "#%d" or "HURDA #%d", h.number) -- far away the long labels pile up on each other
      debugDrawer:drawTextAdvanced(data.pos + vec3(0, 0, 2.2), String(text), labelColor, true, false, labelBg)
    end
  end
end

-- The question goes above the slider: labels beside it get cut off and read like settings of a machine.
local function questionSlider(question, ptr, min, max, valueText)
  im.Text(question)
  im.PushItemWidth(-1)
  local changed = im.SliderInt("##" .. question, ptr, min, max, valueText)
  im.PopItemWidth()
  return changed
end

local buttonGreen, buttonRed, buttonBlue = im.ImVec4(0.15, 0.55, 0.25, 1), im.ImVec4(0.6, 0.18, 0.15, 1), im.ImVec4(0.15, 0.35, 0.65, 1)
local menuScale = 1
local function bigButton(label, color, width)
  im.PushStyleColor2(im.Col_Button, color)
  local clicked = im.Button(label, im.ImVec2(width, 36 * menuScale))
  im.PopStyleColor()
  return clicked
end

local function drawMenu()
  local view = im.GetMainViewport()
  menuScale = view.Size.y / 1080 * 1.2
  -- On the right, because the game puts its messages in the top left corner.
  im.SetNextWindowPos(im.ImVec2(view.Pos.x + view.Size.x - 460 * menuScale, view.Pos.y + 70 * menuScale), im.Cond_FirstUseEver)
  im.SetNextWindowSize(im.ImVec2(440 * menuScale, 0), im.Cond_Appearing)
  if im.Begin("Hurdalarım Peşimde", menuOpen) then
    im.SetWindowFontScale(menuScale)
    im.TextWrapped("1. Kaza yap.")
    im.TextWrapped("2. Araç menüsünden (Ctrl+E) yeni araba seç. Reset sayılmaz.")
    im.TextWrapped("3. Eski araban peşine düşer, KAÇ!")
    im.Separator()
    local placed = getPlacedFinish()
    im.Text(placed and "Bitiş: kondu. Oraya varınca kurtulursun."
      or core_groundMarkers.currentlyHasTarget() and "Bitiş: haritada seçtiğin hedef."
      or "Bitiş: yok. Sonsuza kadar kaçarsın.")
    local full = im.GetContentRegionAvailWidth()
    if bigButton(commands.isFreeCamera() and "BAKTIĞIM YERİ BİTİŞ YAP" or "BULUNDUĞUM YERİ BİTİŞ YAP", buttonBlue, placed and full * 0.7 - 4 or full) then placeFinish() end
    if placed then
      im.SameLine()
      if bigButton("SİL", buttonRed, full * 0.3 - 4) then setPlacedFinish(nil) end
    end
    im.TextColored(hint, commands.isFreeCamera() and "Shift+C ile arabana dönersin." or "Uzağa koymak için Shift+C ile kamerayı uçur, yere bak.")
    im.Separator()
    local changed = false
    if questionSlider("Peşimde en fazla kaç hurda olsun?", cfg.maxHunters, 1, 20, "%d hurda") then
      changed = true
      deleteCars(evictOldest())
    end
    changed = questionSlider("Zorluk", cfg.difficulty, 1, #difficultyLevels, difficultyLevels[cfg.difficulty[0]].name) or changed
    if questionSlider("Yoldaki diğer arabalar nasıl sürsün?", cfg.madness, 0, #madnessLevels, madnessLevels[cfg.madness[0]].name) then
      changed = true
      onMadnessChanged()
    end
    im.Separator()
    im.Text("Hurdalar:")
    changed = im.Checkbox("Bazısı karşıdan gelsin", cfg.ambush) or changed
    if im.Checkbox("Far yakıp korna çalsın", cfg.scare) then
      changed = true
      for _, h in ipairs(hunters) do
        if h.awake and not h.hiddenIn then setScare(h, cfg.scare[0]) end
      end
    end
    changed = im.Checkbox("Üstünde numara yazsın", cfg.showLabels) or changed
    if changed then saveTimer = 1 end
    im.Separator()
    local width = im.GetContentRegionAvailWidth()
    if phase == "idle" then
      if bigButton("BAŞLAT", buttonGreen, width) then start() end
    else
      if bigButton("BAŞTAN BAŞLA", buttonGreen, width * 0.5 - 4) then start() end
      im.SameLine()
      if bigButton("KAPAT", buttonRed, width * 0.5 - 4) then
        stop()
        notify("Kovalamaca bitti, hurdalar gitti.", "info")
      end
    end
    im.TextColored(hint, "F3: bu menü     F4: son kazayı iptal et")
  end
  im.End()
end

local function onUpdate(dtReal, dtSim)
  if menuOpen[0] then drawMenu() end
  drawFinish()
  if saveTimer then
    saveTimer = saveTimer - dtReal
    if saveTimer <= 0 then
      saveTimer = nil
      saveConfig()
    end
  end
  madnessTimer = madnessTimer - dtSim
  if madnessTimer <= 0 then
    madnessTimer = madnessInterval
    if not isCareer() then
      applyMadness()
      clearJams()
    end
  end
  if phase == "idle" then return end
  if dtSim > 0 and phase ~= "finished" then updateGame(dtSim) end
  if cfg.showLabels[0] and phase == "driving" then drawLabels() end
  drawHud()
end

local function onVehicleResetted(vehId)
  if phase == "driving" and vehId == playerId then wasReset = true end
end

local function onBeforeVehicleReplaced(vehId)
  if phase ~= "driving" or vehId ~= playerId then return end
  replacedCar = snapshotCar(getObjectByID(vehId))
end

local function onVehicleReplaced(vehId)
  if not replacedCar then return end
  if phase == "driving" and vehId == playerId then
    pending = {car = replacedCar, clearNear = true}
  end
  replacedCar = nil
end

local function onVehicleSwitched(_, newId, player)
  if player ~= 0 or newId == playerId or phase ~= "driving" then return end
  local veh = getObjectByID(newId)
  if not veh or veh:getJBeamFilename() == "unicycle" then return end
  local oldId = playerId
  adoptPlayerVehicle(newId)
  if oldId and getObjectByID(oldId) then pending = {vehId = oldId, clearNear = true} end
end

local function onVehicleDestroyed(vehId)
  local i = findHunter(vehId)
  if i then table.remove(hunters, i) end
  local evicted = lastDecision and lastDecision.evicted or {}
  for k = #evicted, 1, -1 do
    if evicted[k].id == vehId then table.remove(evicted, k) end
  end
end

local function onWorldReadyState(state)
  if state ~= 2 or greeted or isCareer() then return end
  greeted = true
  ui_message("Hurdalarım Peşimde hazır, F3'e bas!", 10, "wreckHunt", "info")
end

local function onClientEndMission()
  hunters = {} -- the level takes its vehicles down itself
  phase = "idle"
  playerId, pending, lastDecision, replacedCar, goalPos = nil, nil, nil, nil, nil
  wasReset = false
  jammed = {}
end

M.toggleMenu = function() menuOpen[0] = not menuOpen[0] end
M.start = start
M.stop = stop
M.flipLastDecision = flipLastDecision
M.placeFinish = placeFinish
M.getState = function()
  return {phase = phase, crashCount = crashCount, graveyard = graveyard, playerId = playerId, hunters = hunters, goalPos = goalPos, elapsed = elapsed, distance = distance}
end

M.onUpdate = onUpdate
M.onVehicleResetted = onVehicleResetted
M.onBeforeVehicleReplaced = onBeforeVehicleReplaced
M.onVehicleReplaced = onVehicleReplaced
M.onVehicleSwitched = onVehicleSwitched
M.onVehicleDestroyed = onVehicleDestroyed
M.onWorldReadyState = onWorldReadyState
M.onClientEndMission = onClientEndMission
M.onExtensionLoaded = loadConfig
M.onExtensionUnloaded = function()
  if saveTimer then saveConfig() end
  stop()
end

return M
