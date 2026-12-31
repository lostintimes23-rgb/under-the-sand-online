-- UTSNet: our own multiplayer for Under the Sand. The launcher sets the UTSNET_* values below
local E = function(k, d) local v = os.getenv("UTSNET_" .. k); return v and v ~= "" and v or d end
local ROLE = E("ROLE", "off")
if ROLE == "off" then return end
local SERVER, HOST, TEST = ROLE == "server", ROLE == "host" or ROLE == "server", E("TEST") == "1"
local TEST_TUNNEL_DELAY = tonumber(E("TEST_TUNNEL_DELAY", "31")) or 31
local MAX_PLAYERS = math.max(1, math.min(32, tonumber(E("MAX_PLAYERS", "16")) or 16))
local MAP, CASTS, WALK = "/Game/_MAPS/MAP_Game", "/Game/_WORK/FUNC_Casts.FUNC_Casts_C:", 1
-- Validation can restart the Unreal child during a travel; preserve the evidence
-- across those boots instead of truncating the only server log on each launch.
local log = E("LOG") and io.open(E("LOG"), E("LOG_APPEND") == "1" and "a" or "w")
local function P(s) if log then log:write(os.date("%H:%M:%S "), s, "\n"); log:flush() else print("[UTSNet] " .. s .. "\n") end end
local function ok(o) return o ~= nil and o ~= false and o:IsValid() end
local seen = {}
local function Try(what, f, ...) -- the message handler runs where the error happened, so the log names the Lua line even when UE4SS raised it
  local g, r = xpcall(f, function(e) local m = type(e) == "string" and e or ("UE4SS error (" .. type(e) .. ")"); return debug and debug.traceback and debug.traceback(m, 2) or m end, ...)
  if not g then if not seen[what] then seen[what] = true; P("ERROR " .. what .. ": " .. tostring(r):gsub("\n", " / ")) end return nil end return r end
local function Name(o) return o:GetFName():ToString() end
local function V(l) return string.format("(%.0f %.0f %.0f)", l.X, l.Y, l.Z) end
local function Dist(a, b) return math.sqrt((a.X-b.X)^2 + (a.Y-b.Y)^2 + (a.Z-b.Z)^2) end
local function All(class) local t = {}; for _, o in ipairs(FindAllOf(class) or {}) do if o:IsValid() and not Name(o):find("^Default__") then local dead = false; pcall(function() dead = o.bActorIsBeingDestroyed == true end); if not dead then t[#t+1] = o end end end return t end
local function Lib() return StaticFindObject("/Script/Engine.Default__GameplayStatics") end
local function World() local gs = FindFirstOf("GameStateBase"); if ok(gs) then return gs:GetWorld(), gs end end
local function Context() local gi = FindFirstOf("UTS_GameInstance_C"); if ok(gi) then return gi end; return World() end
local function MyPC() for _, pc in ipairs(All("PlayerController")) do if pc:IsLocalPlayerController() then return pc end end end
local ZERO = { Pitch = 0, Yaw = 0, Roll = 0 }
-- Forward declarations. Hooks near the top run later and must reach these locals, not empty globals.
local trip, ToAll, Leaving, ForgetWorld
-- "leaving" is true from the moment this computer starts to leave a world (OpenLevel, disconnect, LoadMap)
-- until the next world is seen. While it is set nothing of ours touches actors: the old world is being torn
-- down, and touching a freed actor through a kept Lua reference is an access violation.
local U = { leaving = false, gen = 0, forceNewWorld = false, serverOwnTravel = false } -- UTSNet travel state (one table: the main chunk is at its 200 locals limit)
-- Every function UE4SS calls back (hooks, game-thread jobs, timers, keys) runs protected. UE4SS 3.0.1 turns a Lua
-- error inside a callback into a C++ exception that ends the game (code 3, 0xE06D7363): that was join2's exit in the
-- build 6 run. Now the error is written to the log with its line and the game carries on.
do
  local tb = debug and debug.traceback
  function U.Guard(where, f)
    if type(f) ~= "function" then return f end
    return function(...)
      local r = table.pack(xpcall(f, function(e) return tb and tb(tostring(e), 2) or tostring(e) end, ...))
      if r[1] then return table.unpack(r, 2, r.n) end
      U.errSeen = U.errSeen or {}
      local key = where .. "|" .. tostring(r[2]):sub(1, 160)
      if not U.errSeen[key] then U.errSeen[key] = true; pcall(P, "ERROR in " .. where .. ": " .. tostring(r[2]):gsub("\n", " / ")) end
      return nil
    end
  end
  local function at(f) local i = debug and debug.getinfo and debug.getinfo(f, "S"); return i and ("line " .. tostring(i.linedefined)) or "?" end
  local rawHook, rawGame, rawLoop, rawKey = RegisterHook, ExecuteInGameThread, LoopAsync, RegisterKeyBind
  RegisterHook = function(path, pre, post)
    local gp = U.Guard("hook " .. tostring(path), pre)
    if post ~= nil then return rawHook(path, gp, U.Guard("hook after " .. tostring(path), post)) end
    return rawHook(path, gp)
  end
  -- Timers run on the game thread itself (UE4SS 4: LoopInGameThreadWithDelay). LoopAsync runs Lua on a second
  -- thread, and in UE4SS 3.0.1 each ExecuteInGameThread call from there edits the shared Lua registry without the
  -- lock: callbacks got mixed up ("ERROR parkcars: function: 0x...") and the server died with code 3 every few hours.
  -- "direct" is true only while a timer's own body runs, so its ExecuteInGameThread part runs at once instead of
  -- being queued; a hook that fires inside that part still queues its jobs as before.
  local rawTimer, direct = LoopInGameThreadWithDelay, false
  U.gameTimers = rawTimer ~= nil
  ExecuteInGameThread = function(f)
    local g = U.Guard("game-thread job at " .. at(f), f)
    if direct then direct = false; g(); direct = true; return end
    return rawGame(g)
  end
  LoopAsync = function(ms, f)
    local g = U.Guard("timer at " .. at(f), f)
    if not rawTimer then return rawLoop(ms, g) end
    return rawTimer(ms, function() direct = true; g(); direct = false end)
  end
  if rawKey then RegisterKeyBind = function(...) local a = table.pack(...); for n = 1, a.n do if type(a[n]) == "function" then a[n] = U.Guard("key at " .. at(a[n]), a[n]) end end; return rawKey(table.unpack(a, 1, a.n)) end end
end

-- ---------- who am I: the game takes the first hero it finds, with several players that is often somebody else
local fitted, dressed, LOOK = {}, {}, E("LOOK")
local myStart; local mine, saidCar, tdone, tgo, tsay, tout, savedAt
local function MyHero()
  local pc = MyPC(); local p = pc and pc.Pawn
  if ok(p) and Name(p:GetClass()) == "BP_Hero_C" then mine = p; U.mineGen = U.gen end
  if U.mineGen ~= U.gen then mine = nil end -- never hand out a hero from an earlier world
  return ok(mine) and mine or nil
end
local hooked = {} -- the game may throw a class away with its map and load it again, then it needs its hook again
local function Fresh(path) local f = StaticFindObject(path); if not ok(f) then return false end local a = f:GetAddress(); if hooked[path] == a then return false end hooked[path] = a; return true end
local function HookGetHero()
  if not Fresh(CASTS .. "GetHero") then return end
  RegisterHook(CASTS .. "GetHero", function(_, _, out) if not U.leaving and U.mineGen == U.gen and ok(mine) then out:set(U.other and ok(U.other) and U.other or mine) end end)
  P("own hero hook on")
end

-- ---------- start, loading
local lastOpen, sec, readyAt, worldId, stay, worldAt = -99, 0, nil, nil, false, 0
local function Open(world)
  local gi = FindFirstOf("UTS_GameInstance_C")
  if ok(gi) then gi.CurrentSaveSlot = E("SLOT", "UTSR_SaveSlot_1") end
  local ctx = Context() or world
  if HOST then Lib():OpenLevel(ctx, FName(MAP), true, "listen?bIsLanMatch?MaxPlayers=" .. tostring(MAX_PLAYERS + 1)) else Lib():OpenLevel(ctx, FName(E("ADDR", "127.0.0.1")), true, "") end
  lastOpen = sec; P("open sent")
end
local function Exists(f) local h = io.open(f, "rb"); if h then h:close(); return true end return false end
local function Note(f, s) local h = io.open(f, "w"); if h then h:write(s or ""); h:close() end end
RegisterHook("/Script/Engine.GameplayStatics:OpenLevel", function(_, _, level, _, options)
  local o, lv = options:get():ToString(), level:get():ToString()
  local biome = o:lower():find("changebiom", 1, true) ~= nil
  if HOST then
    if biome then P("travel trace: OpenLevel " .. lv .. "?" .. o .. (U.serverOwnTravel and " (UTSNet server travel)" or " (started by the game itself, not by UTSNet)")) end
  elseif biome or _G.UTSNetPendingTunnel then
    level:set(FName(E("ADDR", "127.0.0.1"))); options:set(""); _G.UTSNetPendingTunnel = nil
    P("native biome travel redirected to host")
  end
  if Leaving then Leaving("OpenLevel " .. (HOST and lv or "to the server")) end
end)
-- No RegisterLoadMapPreHook/PostHook here: in the first fix build the server crashed under a second after launch
-- (C++ exception 0xE06D7363) right where UE4SS starts this script, and those two calls were the only new startup
-- calls. A dropped connection is covered instead by "crossing": nothing of ours touches actors while crossing.
if HOST then
  local reopeningNativeTravel = false
  RegisterHook("/Script/Engine.GameplayStatics:OpenLevel", function() end, function(_, _, level, _, options)
    if reopeningNativeTravel then return end
    local mapName, o = level:get():ToString(), options:get():ToString()
    if not mapName:find("MAP_Game", 1, true) or not o:lower():find("changebiom", 1, true) then return end
    P("native biome post-OpenLevel: " .. mapName .. "?" .. o)
    if o:lower():find("listen", 1, true) then return end
    reopeningNativeTravel = true
    Try("native listen reopen", function()
      local opts = o .. "?listen?bIsLanMatch?MaxPlayers=" .. tostring(MAX_PLAYERS + 1)
      Lib():OpenLevel(World(), FName(MAP), true, opts)
      P("native destination reopened under headless authority: " .. opts)
    end)
    reopeningNativeTravel = false
  end)
end
-- ---------- joiner: the way to the next region stays black, as in the game itself. While the server opens it, the old world waits on a line where nobody answers
local BLACK = { R = 0, G = 0, B = 0, A = 1 }
local tunnelled = false
local crossing, cover, seat, seatAt, pendingCross, waitAt = false, nil, nil, 0, nil, nil
-- U.crossAt, U.disconnectAt, U.aloneAt, U.needAt: when this travel started, when we left through "disconnect", when we were found alone, when we asked for a world file
U.DISCONNECT_AFTER, U.FRESH_WAIT = tonumber(E("DISCONNECT_AFTER", "25")) or 25, tonumber(E("FRESH_WAIT", "150")) or 150
local function Cam() local pc = MyPC(); local c = pc and pc.PlayerCameraManager; return ok(c) and c or nil end
local function Dark() local c = Cam(); if c then c:SetManualCameraFade(1.0, BLACK, true) end end
local function Cross(why)
  if crossing then return end
  crossing = true; U.crossAt = sec; U.disconnectAt = nil; U.needAt = nil; P("crossing: " .. why); Dark()
  waitAt = sec + 2
  -- A client that owns the vehicle can crash while unloading the map if it keeps
  -- possession during OpenLevel. The host has already recorded the driver's seat.
  local h = MyHero(); if h and ok(h.ImInCar) then Try("release driver for travel", function() local pc = MyPC(); if pc then pc:ServerCamera(FName("~X")); P("requested server driver release before reconnect") end end) end
  local dir = E("HANDS"); if dir then os.remove(dir .. "/fresh.txt"); Note(dir .. "/need.txt", why) end
  -- From here the old world can vanish at any moment (the server dropping us loads the main menu without warning),
  -- so let go of every reference into it now (ForgetWorld is Reset, assigned further down).
  if ForgetWorld then ForgetWorld() end
  P("travel trace: client waiting for the server to close this session; it never reopens the server from inside the old world")
end
local function ChunksReady() local a = All("BP_ChunkSpawner_C"); for _, c in ipairs(a) do if not c.LoadComplete then return false end end return #a > 0 end
local function Cover() -- the loading picture of the game, until everything stands in its place
  local w = World(); if not ok(w) or not Name(w):find("MAP_Game") or cover == "done" then return end
  if not cover then
    if not Cam() then return end
    local class = StaticFindObject("/Game/_HUD/LoadingScreen/WBP_LoadingScreen.WBP_LoadingScreen_C"); if not ok(class) then LoadAsset("/Game/_HUD/LoadingScreen/WBP_LoadingScreen"); class = StaticFindObject("/Game/_HUD/LoadingScreen/WBP_LoadingScreen.WBP_LoadingScreen_C") end
    cover = { at = sec }; Dark()
    if ok(class) then local x = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):Create(w, class, MyPC()); if ok(x) then x:AddToViewport(999); cover.w = x end end
    P("covered " .. tostring(cover.w ~= nil))
  end
end
-- The game's own loading picture while a client crosses to the next region (from the tunnel until the new world
-- has loaded), in place of a black screen. It is made again in each world (the old one, then the main menu we pass
-- through) and never touched once its world is gone: the generation check comes before any call on it.
function U.TravelCover(w)
  if HOST or E("TRAVEL_LOADING", "1") == "0" or not ok(w) then return end
  if U.tcGen == U.gen and U.tcW and ok(U.tcW) and U.tcW:IsInViewport() then return end
  if U.tcGen == U.gen and U.tcTried and sec - U.tcTried < 5 then return end
  U.tcW, U.tcGen, U.tcTried = nil, U.gen, sec
  local pc = MyPC(); if not pc then return end
  local path = "/Game/_HUD/LoadingScreen/WBP_LoadingScreen.WBP_LoadingScreen_C"
  local class = StaticFindObject(path); if not ok(class) then LoadAsset("/Game/_HUD/LoadingScreen/WBP_LoadingScreen"); class = StaticFindObject(path) end
  if not ok(class) then if not U.tcSaid then U.tcSaid = true; P("travel loading picture: the loading screen class is not available here") end return end
  local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"); if not ok(lib) then return end
  local x = lib:Create(w, class, pc)
  if ok(x) then x:AddToViewport(999); U.tcW = x; P("travel loading picture shown in " .. Name(w)) end
end
local function Uncover() if type(cover) == "table" then if cover.w and ok(cover.w) then cover.w:RemoveFromParent() end cover = "done"; local c = Cam(); if c then c:StartCameraFade(1.0, 0.0, 1.5, BLACK, true, false) end; P("uncovered") end end
function U.Disconnect(w, why)
  P("travel trace: leaving this game world through the engine's disconnect (" .. why .. ")")
  local done = Try("disconnect", function() StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):ExecuteConsoleCommand(w, "disconnect", MyPC()); return true end)
  if done and Leaving then Leaving("disconnect") end
  return done
end
local function Again(why) -- joiner: lost the world. Ask the launcher for the newest world file, then join again
  if stay or HOST then return end
  local w = World()
  if ok(w) and Name(w):find("MAP_Game") then
    -- Opening the server from inside the old game world tore that world down under our own code: the crash in
    -- the travel runs. Leave the way a dropped connection leaves (to the main menu) and join from there.
    local since = crossing and U.crossAt or U.aloneAt
    if not since then U.aloneAt = sec; since = sec end
    local wait = crossing and U.DISCONNECT_AFTER or 5
    if sec - since >= wait and not U.disconnectAt then
      U.disconnectAt = sec
      if not U.Disconnect(w, crossing and ("the server did not drop this client " .. (sec - since) .. " s after it began to travel") or "this world has no server") then U.disconnectAt = nil end
    elseif U.disconnectAt and sec - U.disconnectAt > 20 and sec - lastOpen > 10 then
      P("travel trace: disconnect did not leave the world; opening the server directly as a last resort")
      crossing = false; U.crossAt = nil; U.disconnectAt = nil; U.aloneAt = nil; Open(w)
    end
    return
  end
  U.aloneAt = nil
  local dir = E("HANDS")
  if dir then
    if Exists(dir .. "/fresh.txt") then os.remove(dir .. "/fresh.txt"); U.needAt = nil; lastOpen = -50; P("travel trace: fresh world file received")
    else
      if not Exists(dir .. "/need.txt") then Note(dir .. "/need.txt", why); P("asking the launcher for the newest world: " .. why) end
      U.needAt = U.needAt or sec
      if sec - U.needAt < U.FRESH_WAIT then return end
      P("travel trace: no fresh world file after " .. U.FRESH_WAIT .. " s; joining with the world file I have"); U.needAt = nil
    end
  end
  if sec - lastOpen > 10 then crossing = false; U.crossAt = nil; U.disconnectAt = nil; Open(World()) end
end
local function Loading() for _, w in ipairs(All("WBP_LoadingScreen_C")) do if w:IsInViewport() then return true end end return false end
local function Legs(h) -- the game wakes the legs of one hero only
  local m = h.CharacterMovement
  if ok(m) and not HOST and h.Role == 1 and m.NetworkSmoothingMode ~= 2 then m.NetworkSmoothingMode = 2 end -- the game has the engine's smoothing off: other players would move in small jumps
  if ok(m) and not m:IsActive() then m:Activate(false); if h.Role > 1 and not (HOST and mine and mine:IsValid() and h:GetAddress() == mine:GetAddress()) then m:SetMovementMode(WALK, 0) end; P("legs on " .. Name(h)) end
end

-- ---------- host: a new player starts beside the first one
local placed, anchor = {}, nil
local function PlaceNew()
  local me = MyHero(); if not me then return end
  local at, i = anchor or me:K2_GetActorLocation(), 0
  for _, h in ipairs(All("BP_Hero_C")) do
    if h:GetAddress() ~= me:GetAddress() then
      i = i + 1; local c = h.Controller
      if not placed[Name(h)] and ok(c) then
        placed[Name(h)] = true
        local to = { X = at.X + 250 + 150 * i, Y = at.Y + 250, Z = at.Z + 120 }
        U.Hold(h); h:K2_SetActorLocation(to, false, {}, true); c:ClientSetLocation(to, ZERO); P("placed " .. Name(h) .. " " .. V(to))
      end
    end
  end
end

-- ---------- name and look: "Name|gender|head|hair|brows|beard|costume" travels as the player's name, the engine gives it to everybody
local told = false
local function TellLook()
  local pc = MyPC(); if not pc then return end
  local me = MyHero(); local car = me and ok(me.ImInCar) and Name(me.ImInCar:GetClass()) or ""
  local text = E("NAME", "Player") .. "|" .. (LOOK or "0|0|0|0|0|Custom") .. "|" .. car -- the last word says which car I drive
  if told ~= text then told = text; if car ~= "" then U.ToHost("J", U.keyOf[Name(me.ImInCar)] or "") end; pc:ServerChangeName(text); P("told " .. text) end
end
local PARTS = { "skBase", "skHead", "skHair", "skBeard", "skEyebrows", "skTorso", "skHips", "skLegLeft", "skLegRight", "skArmUpperLeft", "skArmUpperRight", "skArmLowerLeft", "skArmLowerRight", "skHandLeft", "skHandRight", "skCostume" }

-- ---------- walking bodies: the game's own movement graph (FootstepsCharacter_AnimBP: speed, jumping, footsteps) runs on the created character.
-- Its idle, walk, run and jump were made for a mannequin whose bones point another way, so UnderTheSand_UTSNet_Anims holds the same
-- animations fitted to the character's skeleton in the Unreal editor. The engine plays them; nothing here moves a joint.
local remaster = {}
U.onLegs = {}
U.ANIMS = { ThirdPersonIdle = 1, ThirdPersonWalk = 1, ThirdPersonRun = 1, ThirdPersonJump_Start = 1, ThirdPersonJump_Loop = 1, ThirdPerson_Jump = 1, ThirdPerson_IdleRun_2D = "UTS_IdleRun", Passenger = 1 }
function U.Asset(path) local a = StaticFindObject(path); if ok(a) then return a end; -- LoadAsset only knows what shipped with the game; this helper loads any path, also from a mod pak
  pcall(function() StaticFindObject("/Script/AssetRegistry.Default__AssetRegistryHelpers"):GetAsset({ ObjectPath = FName(path), PackageName = FName(path:match("^[^.]+")), AssetName = FName(path:match("([^.]+)$")) }) end)
  a = StaticFindObject(path); return ok(a) and a or nil end
function U.Fitted(name) local to = U.ANIMS[name]; if not to then return nil end; to = to == 1 and "UTS_" .. name or to; return U.Asset("/Game/UTSNet/" .. to .. "." .. to) end
function U.FitMesh() -- a character mesh that takes the fitted animations
  local m = U.Asset("/Game/PolygonExplorers/Meshes/Character/SK_Chr_Explorer_Female_01.SK_Chr_Explorer_Female_01")
  local man = m and U.Asset("/Game/FootstepSound/FootstepsCharacter/Mannequin/Character/Mesh/UE4_Mannequin_Skeleton.UE4_Mannequin_Skeleton"); if not man then return nil end
  if m.Skeleton:GetAddress() ~= man:GetAddress() then m.Skeleton = man end
  return m
end
function U.Walker(legs) -- a character mesh in place of the mannequin's, played by the same graph
  local path = "/Game/PolygonExplorers/Meshes/Character/SK_Chr_Explorer_Female_01.SK_Chr_Explorer_Female_01"
  local m = U.Asset(path); if not m or not U.Fitted("ThirdPersonWalk") then if not U.noAnims then U.noAnims = true; P("walking animations are missing: is UnderTheSand_UTSNet_Anims installed?") end return false end
  if legs.SkeletalMesh:GetAddress() ~= m:GetAddress() then
    local man = U.Asset("/Game/FootstepSound/FootstepsCharacter/Mannequin/Character/Mesh/UE4_Mannequin_Skeleton.UE4_Mannequin_Skeleton"); if not man then return false end
    if m.Skeleton:GetAddress() ~= man:GetAddress() then m.Skeleton = man end
    legs:SetSkeletalMesh(m, true); P("the game's movement graph now walks " .. Name(legs:GetOwner()))
  end
  local g = legs.AnimScriptInstance; if not ok(g) then return false end
  for _, k in ipairs({ "AnimGraphNode_SequencePlayer", "AnimGraphNode_SequencePlayer_1", "AnimGraphNode_SequencePlayer_2" }) do local s = g[k].Sequence; local to = ok(s) and U.Fitted(Name(s)); if to then g[k].Sequence = to end end
  local s = g.AnimGraphNode_BlendSpacePlayer.BlendSpace; local to = ok(s) and U.Fitted(Name(s)); if to then g.AnimGraphNode_BlendSpacePlayer.BlendSpace = to end
  return true
end
-- Passengers: the game's own sitting pose with its knees bent for the seat of each car, so that the boots stand on the floor (UTS_Passenger,
-- one moment per seat). Hips forward of and above the car's origin, and the moment. Measured in the cars, made by tools/animations.
U.POSE = { ["CAR_Wagon_C1"] = { -45.9, 80.8, 0.0675 }, ["CAR_Wagon_C2"] = { -135.9, 84.8, 0.2363 }, ["CAR_Wagon_C3"] = { -135.9, 84.8, 0.4051 }, ["CAR_Huntress_C1"] = { -45.9, 76.0, 0.5739 }, ["CAR_Huntress_C2"] = { -135.9, 76.0, 0.7427 }, ["CAR_Huntress_C3"] = { -135.9, 76.0, 0.9115 }, ["CAR_Hamster_C1"] = { -31.9, 97.1, 1.0803 }, ["CAR_Sierra99_C1"] = { 36.3, 88.7, 1.2491 }, ["CAR_Silv_C1"] = { 36.3, 88.7, 1.4179 }, ["CAR_Bear_C1"] = { 155.8, 183.0, 1.5868 }, ["CAR_Cobra_C1"] = { -45.5, 89.1, 1.7556 }, ["CAR_Farmer_C1"] = { 41.0, 82.5, 1.9244 }, ["CAR_Pickup_C1"] = { 9.9, 101.8, 2.0932 }, ["CAR_Wrangel_C1"] = { -41.3, 95.0, 2.2620 } }
U.sitMesh = {}
function U.StandUp(body) local k = Name(body); local m = U.sitMesh[k]; U.sitMesh[k] = nil; if m and ok(m) and ok(body.skBase) then body.skBase:SetSkeletalMesh(m, true) end end
function U.SitDown(body, car, seat) -- a driver keeps the game's pose
  local b = body.skBase; b:SetMasterPoseComponent(nil, true); b.VisibilityBasedAnimTickOption = 0
  if b:IsBoneHiddenByName(FName("head")) then b:UnHideBoneByName(FName("head")) end -- hidden so that a driver does not look into his own head
  if not seat then return end
  local s, k, e = U.SeatsOf(car)[seat], Name(car:GetClass()), U.Rel(car, car.camInside:K2_GetComponentLocation())
  local o, f, r, u, a, c, d = car:K2_GetActorLocation(), car:GetActorForwardVector(), car:GetActorRightVector(), car:GetActorUpVector(), b:GetForwardVector(), b:GetRightVector(), b:GetUpVector()
  local q = U.POSE[k .. seat] or { e.X + s.dx - 13, e.Z - 74, U.POSE.CAR_Wagon_C1[3] } -- a car nobody measured: as in the Outback
  local mesh, pose, px, py, pz = U.FitMesh(), U.Fitted("Passenger"), -0.1, -40.2, 51.6 -- where the pose has its hips
  if mesh and pose then if not U.sitMesh[Name(body)] then U.sitMesh[Name(body)] = b.SkeletalMesh end; b:SetSkeletalMesh(mesh, true)
  else pose = U.Asset("/Game/1111AS_Sit_To_Stand_Anim_retarget.1111AS_Sit_To_Stand_Anim_retarget"); if not pose then return end; q = { q[1], q[2], 0.0 } end
  b:PlayAnimation(pose, false); b:SetPosition(q[3], false); b:SetPlayRate(0.0)
  local l, h = body:K2_GetActorLocation(), b:K2_GetComponentLocation(); local y = e.Y + s.dy
  local function at(n) return l[n] + (o[n] + f[n] * q[1] + r[n] * y + u[n] * q[2]) - (h[n] + a[n] * px + c[n] * py + d[n] * pz) end
  body:K2_SetActorLocation({ X = at("X"), Y = at("Y"), Z = at("Z") }, false, {}, true)
end
function U.OnChair(body, v) -- v: where the seat is and which way it looks
  local x, y, z, yaw, lies = v:match("^(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+),([01])$"); if not x then return end; yaw = math.rad(tonumber(yaw)); local b = body.skBase
  b:SetMasterPoseComponent(nil, true); b.VisibilityBasedAnimTickOption = 0; if b:IsBoneHiddenByName(FName("head")) then b:UnHideBoneByName(FName("head")) end
  if lies == "1" then local sleep = U.Asset("/Game/ANIM_Char_Sleep1.ANIM_Char_Sleep1"); if not sleep then return end -- where the game shows its own sleeper
    b:PlayAnimation(sleep, true); body:K2_DetachFromActor(1, 1, 1); U.onLegs[Name(body)] = nil
    body:K2_SetActorLocationAndRotation({ X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, { Pitch = 0, Yaw = math.deg(yaw), Roll = -90 }, false, {}, true)
    for _, p in ipairs(PARTS) do local k = body[p]; if ok(k) and p ~= "skBase" then k:SetMasterPoseComponent(b, true) end end return end
  local pose = U.Asset("/Game/1111AS_Sit_To_Stand_Anim_retarget.1111AS_Sit_To_Stand_Anim_retarget"); if not pose then return end -- its first moment: somebody who sits
  b:PlayAnimation(pose, false); b:SetPosition(0.0, false); b:SetPlayRate(0.0)
  body:K2_DetachFromActor(1, 1, 1); U.onLegs[Name(body)] = nil; body:K2_SetActorRotation({ Pitch = 0, Yaw = math.deg(yaw) - 90 + (U.chairTurn or 0), Roll = 0 }, true)
  local l, h, a, c, d = body:K2_GetActorLocation(), b:K2_GetComponentLocation(), b:GetForwardVector(), b:GetRightVector(), b:GetUpVector()
  local t = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) + 10 }
  local function at(n) return l[n] + t[n] - (h[n] + a[n] * -0.1 + c[n] * -40.2 + d[n] * 51.6) end
  body:K2_SetActorLocation({ X = at("X"), Y = at("Y"), Z = at("Z") }, false, {}, true)
  for _, p in ipairs(PARTS) do local k = body[p]; if ok(k) and p ~= "skBase" then k:SetMasterPoseComponent(b, true) end end
end
function U.Restand(h, body) remaster[Name(body)] = true; U.onLegs[Name(body)] = nil end
function U.Wear(body, master) -- every piece of the character follows one skeleton; the engine does this itself, each frame
  local clothed = ok(body.skCostume.SkeletalMesh)
  for _, p in ipairs(PARTS) do local c = body[p]
    if ok(c) then
      local skin = p ~= "skHead" and p ~= "skHair" and p ~= "skBeard" and p ~= "skEyebrows" and p ~= "skCostume"
      local show = ok(c.SkeletalMesh) and p ~= "skBase" and not (skin and clothed)
      c:SetHiddenInGame(not show, false); c:SetVisibility(show, false); c:SetOwnerNoSee(false); c:SetOnlyOwnerSee(false)
      if remaster[Name(body)] and c:GetAddress() ~= master:GetAddress() then c:SetMasterPoseComponent(master, true) end
    end
  end
  remaster[Name(body)] = nil
end
local function Bones(h, body) -- every second, the game switches some of this back
  local legs, id = h.Mesh, Name(body)
  if not ok(legs) or not ok(body.skBase) or not ok(body.skCostume) then return end
  legs.VisibilityBasedAnimTickOption = 0; legs:SetHiddenInGame(true, false)
  body:SetActorHiddenInGame(false); body:SetActorEnableCollision(false)
  if U.onLegs[id] ~= body:GetAddress() then U.onLegs[id] = body:GetAddress(); remaster[id] = true; body:K2_AttachToComponent(legs, FName("None"), 2, 2, 2, false) end
  if U.Walker(legs) then U.Wear(body, legs); return end
  local b = body.skBase -- without the animation pack: the game's own standing pose, better than arms held out
  if remaster[id] then b:SetMasterPoseComponent(nil, true); b.VisibilityBasedAnimTickOption = 0; if b:IsBoneHiddenByName(FName("head")) then b:UnHideBoneByName(FName("head")) end
    local idle = U.Asset("/Game/ANIM_Char_Idle.ANIM_Char_Idle"); if idle then b:PlayAnimation(idle, true) end end
  U.Wear(body, b)
end
local seated = {}
local function Seats() -- the car carries the name of its driver: sit the right body in it
  local now = {}
  for _, c in ipairs(All("Pawn")) do
    local ps = c.PlayerState
    if Name(c:GetClass()):find("^CAR_") and c.Role == 1 and ok(ps) then now[ps.PlayerNamePrivate:ToString():gsub("|[%w_]*$", "")] = c end
  end
  for _, h in ipairs(All("BP_Hero_C")) do
    local id, look = Name(h), dressed[Name(h)]; local body = look and ok(h.childCharacter) and h.childCharacter.ChildActor
    if ok(body) then
      local car, bid, seat = now[look], Name(body), nil
      if not car then local a = h:GetAttachParentActor() -- a passenger hangs on the car at one of its seats
        if ok(a) and Name(a:GetClass()):find("^CAR_") and ok(a.VehicleMesh) then local at = h.RootComponent.RelativeLocation; for n, s in ipairs(U.SeatsOf(a)) do if Dist(at, s) < 40 then car, seat = a, n end end end end
      local key = car and Name(car) .. ":" .. (seat or 0)
      if car and seated[id] ~= key then seated[id] = key; U.onLegs[bid] = nil; remaster[bid] = true
        if not ok(car.VehicleMesh) or not ok(body.skBase) then seated[id] = nil; return end
        U.StandUp(body); body:SetInCar(true); body:K2_AttachToComponent(car.VehicleMesh, FName("socDriver"), 2, 2, 2, false); U.SitDown(body, car, seat)
        for _, p in ipairs(PARTS) do local c = body[p]; if ok(c) and p ~= "skBase" and p ~= "skHead" then c:SetMasterPoseComponent(body.skBase, true) end end
        body.skHead:SetMasterPoseComponent(body.skBase, true); body.skBase.VisibilityBasedAnimTickOption = 0
        P("seated in " .. Name(car) .. (seat and " seat " .. seat or ""))
      elseif not car and seated[id] and ok(h.PlayerState) then seated[id] = nil; U.StandUp(body); body:SetInCar(false); body:K2_DetachFromActor(1, 1, 1); P("stood up " .. id) end
    end
  end
end
local function Dress()
  local me = MyHero()
  for _, h in ipairs(All("BP_Hero_C")) do
    local ps = h.PlayerState; if not ok(ps) then local a = h:GetAttachParentActor(); if ok(a) and Name(a:GetClass()):find("^CAR_") then ps = a.PlayerState end end
    if ok(ps) and not (me and h:GetAddress() == me:GetAddress()) then
      local text = ps.PlayerNamePrivate:ToString()
      local who, g, head, hair, brows, beard, costume = text:match("^(.-)|(%d+)|(%d+)|(%d+)|(%d+)|(%d+)|(%w+)|([%w_]*)$")
      local body = ok(h.childCharacter) and h.childCharacter.ChildActor
      if who and dressed[Name(h)] ~= text:gsub("|[%w_]*$", "") and ok(body) then
        dressed[Name(h)] = text:gsub("|[%w_]*$", ""); remaster[Name(body)] = true
        body.IsFemale = g == "1"
        body:ApplyGender(tonumber(g)); body:ApplyHead(tonumber(head)); body:ApplyHairs(tonumber(hair)); body:ApplyEyebrows(tonumber(brows)); body:ApplyBeard(tonumber(beard)); body:SetCostume(FName(costume))
        P("dressed " .. who .. " costume=" .. body.MyCostume:ToString() .. " costumeMesh=" .. (ok(body.skCostume.SkeletalMesh) and Name(body.skCostume.SkeletalMesh) or "none"))
      end
      if dressed[Name(h)] and ok(body) and not seated[Name(h)] and not U.sitDone[Name(h)] then Try("bones", Bones, h, body) end
    end
  end
end

-- ---------- cars: one computer works out the physics (the host, later the driver), the others only show the result
local calm, quiet = {}, {}
local function Cars() -- the car system of the game can share cars by itself, nobody had switched it on
  for _, c in ipairs(All("Pawn")) do
    if Name(c:GetClass()):find("^CAR_") and not calm[Name(c)] then
      calm[Name(c)] = true
      if HOST and c.bReplicateMovement then c:SetReplicateMovement(false) end
      P(string.format("car %s role %d plugin sync was %s rate %s behind %s", Name(c), c.Role, tostring(c.ReplicateMovement), tostring(c.NetSendRate), tostring(c.NetTimeBehind)))
      c.ReplicateMovement = true; Try("sync", function() c:SetShouldSyncWithServer(true) end)
      if HOST then c.NetUpdateFrequency = 30 end
    end
  end
end

-- ---------- car parts: the host tells which part sits where, how worn it is, and the fuel. Without it a car is an empty shell for the others
local VALUES = { "Durability", "Charge", "Oil", "Filling" }
local function Socket(i) local s = i.NowAttachedToSocket; s = s and s:ToString() or "None"; return s ~= "None" and s or nil end
local function CarTank(c) if not Name(c:GetClass()):find("^CAR_") then return nil end local g = c.childGasTank; local a = ok(g) and g.ChildActor; return ok(a) and a or nil end
function U.ClassOf(path) -- find a class by its path, loading its package if the new world has not loaded it yet
  if type(path) ~= "string" then return nil end
  local c = StaticFindObject(path); if ok(c) then return c end
  local package = path:match("^[^.]+"); if package then pcall(function() LoadAsset(package) end) end
  c = StaticFindObject(path); return ok(c) and c or nil
end
function U.PathOf(o) local full = ok(o) and o:GetFullName(); return full and full:match("%s(.+)$") or nil end
local function Items() local t = {}; for _, a in ipairs(All("__ITEM_Parent_C")) do if Name(a:GetClass()):find("^_?ITEM_") then t[#t+1] = a end end return t end -- every thing in the game is made from this class; looking through all actors took 33 ms
-- Work that comes back every second waits in line here and one piece is done per frame: all of it in one frame was a visible jerk (100 ms and more)
U.jobs, U.queued, U.fitAt, U.stilled = {}, {}, {}, {}
function U.Later(what, f) if not U.queued[what] then U.queued[what] = true; U.jobs[#U.jobs+1] = { what, f } end end
function U.Over() return os.clock() - (U.jobsFrom or 0) >= (SERVER and 0.005 or readyAt and 0.002 or 0.03) end -- this frame's time for such work is used up
function U.NextJobs() U.jobsFrom, U.jobTurn = os.clock(), (U.jobTurn or 0) + 1
  for _ = 1, #U.jobs do local j = table.remove(U.jobs, 1); if not j then return end; U.queued[j[1]] = nil; Try(j[1], j[2]); if U.Over() then return end end end
-- Look at every actor of a class, a few per frame: f(actor, name, address), and f may answer true to get the same one again next time. The list is made anew
-- for each piece, because an actor kept from an earlier frame may be gone from memory by now
function U.Each(what, class, f, done)
  local been, gen = {}, U.gen
  local function Piece() if gen ~= U.gen then return end
    local from -- making the list costs time as well, and more in a full world: whatever it took, a piece always gets something done
    for _, a in ipairs(FindAllOf(class) or {}) do local id = a:GetAddress()
      if not been[id] then from = from or os.clock(); local n = a:IsValid() and Name(a); local again = n and not n:find("^Default__") and not a.bActorIsBeingDestroyed and Try(what, f, a, n, id); if not again then been[id] = true end
        if U.Over() and (again or os.clock() - from >= (SERVER and 0.004 or 0.001)) then U.Later(what, Piece); return end end end
    if done then done() end end
  Piece()
end
function U.Attached(a) -- the things that hang on this car (or on this wheel, engine)
  local t, out = {}, {}; a:GetAttachedActors(out, true)
  for _, x in ipairs(out) do if type(x) == "userdata" and x.get then x = x:get() end; if ok(x) and not x.bActorIsBeingDestroyed and Name(x:GetClass()):find("^_?ITEM_") then t[#t+1] = x end end
  return t
end
-- Tires sit on the wheels and the air filter on the engine, not on the car, so a part's place can be a path: "WheelFL/socTire"
function U.PartPath(item, car)
  local path, at = Socket(item), item
  for _ = 1, 3 do
    local parent = at:GetAttachParentActor(); if not path or not ok(parent) then return nil end
    if parent:GetAddress() == car:GetAddress() then return path end
    if not Name(parent:GetClass()):find("^_?ITEM_") then return nil end
    local s = Socket(parent); if not s then return nil end
    path, at = s .. "/" .. path, parent
  end
end
function U.PartsOf(car) local t = {}
  local function Add(a, before, deep) for _, i in ipairs(U.Attached(a)) do local s = Socket(i); if s then t[before .. s] = i; if deep < 3 then Add(i, before .. s .. "/", deep + 1) end end end end
  Add(car, "", 1); return t end
local function CaptureCarParts(car, rec)
  if not ok(car) or not rec then return end
  rec.partSpecs = rec.partSpecs or {}; rec.items = rec.items or {}
  local tank = CarTank(car); rec.fuel = tank and tank.Fuel or rec.fuel
  for socket, item in pairs(U.PartsOf(car)) do
    do
      local vals = {}; for n, field in ipairs(VALUES) do local out = {}; local success = pcall(function() item:GetParameterCurrent(field, out, {}, {}, {}) end); vals[n] = success and (tonumber(out.Value) or 0) or 0 end
      local cls = item:GetClass(); local full = cls:GetFullName(); local path = full:match("%s(.+)$"); rec.items[socket] = item; rec.partSpecs[socket] = { class = cls, path = path, values = vals }
    end
  end
  rec.partCount = 0; for _ in pairs(rec.partSpecs) do rec.partCount = rec.partCount + 1 end
end
local sentTo, wanted = {}, {}
-- Parts belong to one car. Up to build 11 they were kept per class, so with two CAR_Bear_C the second one counted the
-- first one's parts as its own and stayed an empty shell. Names differ between computers, so the host also tells
-- where each car stands (~Z) and a joiner pairs its own cars with the host's by class and place.
U.bare = {} -- joiner: cars I asked about once and that have no parts
U.carPos, U.carOf, U.keyOf = {}, {}, {} -- joiner: host's name -> place; host's name -> my name; my name -> host's name
function U.TellCars() -- host
  local t = {}
  for _, c in ipairs(All("Pawn")) do local k = Name(c:GetClass()); if k:find("^CAR_") then local l = c:K2_GetActorLocation(); t[#t+1] = string.format("%s,%s,%.0f,%.0f,%.0f", Name(c), k, l.X, l.Y, l.Z) end end
  for n = 1, #t, 6 do ToAll("Z|" .. (n == 1 and 1 or 0) .. "|" .. table.concat(t, ";", n, math.min(n + 5, #t))) end
end
function U.MatchCars() -- joiner
  local mineByName = {}
  for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") and c.Role ~= 3 then mineByName[Name(c)] = c end end
  local function free(key) local n = U.carOf[key]; U.carOf[key] = nil; if n then U.keyOf[n] = nil end; local w = wanted[key]; if w then w.fueled = nil; w.said = nil; for _, p in pairs(w.parts) do if p.itemName then fitted[p.itemName] = nil end; p.itemAddr, p.itemName = nil, nil end end end
  for key, name in pairs(U.carOf) do
    local c, at = mineByName[name], U.carPos[key]
    if not c or not at or Dist(c:K2_GetActorLocation(), at) > 5000 then free(key) end
  end
  local pairsFound = {}
  for key, at in pairs(U.carPos) do if not U.carOf[key] then
    for name, c in pairs(mineByName) do if not U.keyOf[name] and Name(c:GetClass()) == at.class then local d = Dist(c:K2_GetActorLocation(), at); if d < 2000 then pairsFound[#pairsFound+1] = { d, key, name } end end end
  end end
  table.sort(pairsFound, function(a, b) return a[1] < b[1] end)
  for _, p in ipairs(pairsFound) do if not U.carOf[p[2]] and not U.keyOf[p[3]] then U.carOf[p[2]] = p[3]; U.keyOf[p[3]] = p[2] end end
end
U.wheels, U.WHEELS = {}, { "FL", "FR", "RL", "RR" }
function U.TellWheels() -- host
  local t = {}; for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") then local o = {}
    for n, w in ipairs(U.WHEELS) do local x = c["Vehicle_Wheel_" .. w]; o[n] = 0; if ok(x) and ok(x.WheelMesh) then local bare = ok(x.StaticMesh) and Name(x.StaticMesh):find("NoTire"); o[n] = math.floor(x.WheelRadius * 10 + 0.5) * (bare and -1 or 1) end end
    t[Name(c)] = table.concat(o, ",") end end
  for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() then for k, s in pairs(t) do local id = Name(pc) .. k .. "/w"; if sentTo[id] ~= s then sentTo[id] = s; pc:ClientMessage("~O|" .. k .. "|" .. s, FName("UTN"), 0.0) end end end end
end
function U.FitWheels(car, key) -- joiner: the game's own wheel update, with the size the host has
  local s = U.wheels[key]; if not s then return end
  local n = 0; for v in s:gmatch("-?%d+") do n = n + 1; v = tonumber(v); local x = car["Vehicle_Wheel_" .. U.WHEELS[n]]; local r = math.abs(v) / 10
    if r > 1 and ok(x) and ok(x.WheelMesh) and math.abs(x.WheelRadius - r) > 0.3 then local was = x.WheelRadius
      car:UpdateWheel(false, x, r, v > 0)
      P(string.format("wheel %s of %s: %.1f -> %.1f, the host has %.1f", U.WHEELS[n], Name(car), was, x.WheelRadius, r)) end end
end
local function TellParts() -- host
  U.TellCars(); Try("tell wheels", U.TellWheels)
  U.Each("parts", "Pawn", function(car, k)
    if not Name(car:GetClass()):find("^CAR_") then return end
    local l, what = {}, {}; for _, i in ipairs(U.Attached(car)) do local s = Socket(i); if s then what[#what+1] = s .. "=" .. Name(i:GetClass())
      local v = {}; for n, k2 in ipairs(VALUES) do local o = {}; i:GetParameterCurrent(k2, o, {}, {}, {}); v[n] = string.format("%.1f", o.Value or 0) end
      l[#l+1] = s .. "=" .. Name(i:GetClass()) .. "=" .. table.concat(v, "=") end end
    if #l == 0 then return end
    table.sort(l); table.sort(what); local tank = CarTank(car); local text = table.concat(what, ";")
    for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() then local id = Name(pc) .. k
      if sentTo[id] ~= text then sentTo[id] = text
        for n = 1, #l, 6 do pc:ClientMessage("~P|" .. k .. "|" .. (tank and tank.Fuel or -1) .. "|" .. (n == 1 and 1 or 0) .. "|" .. table.concat(l, ";", n, math.min(n + 5, #l)), FName("UTN"), 0.0) end
        P("parts sent " .. k .. " " .. #l .. " fuel " .. tostring(tank and tank.Fuel))
      end end end
  end)
end
local function Heard(text) -- joiner
  local car, fuel, first, rest = text:match("^~P|([^|]+)|([^|]+)|(%d)|(.*)$")
  if not car then return end
  if first == "1" or not wanted[car] then wanted[car] = { fuel = tonumber(fuel), parts = {}, old = wanted[car] and wanted[car].parts } end
  for s, class, v in rest:gmatch("([^=;]+)=([^=;]+)=([^;]+)") do local o = wanted[car].old and wanted[car].old[s]; if o and o.class ~= class then o = nil end; wanted[car].parts[s] = { class = class, v = v, itemAddr = o and o.itemAddr, itemName = o and o.itemName } end
end
if not HOST then RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(_, s) if U.leaving then return end Try("heard", function() Heard(s:get():ToString()) end) end) end
local function FitParts() -- joiner: put the shared parts where the host has them
  if sec - (U.askedParts or -99) >= (U.askedGen == U.gen and 10 or 0) then
    local lacking = U.askedGen ~= U.gen
    for key in pairs(U.carOf) do if not wanted[key] and not U.bare[key] then lacking = true; U.bare[key] = true end end
    if lacking then U.askedParts, U.askedGen = sec, U.gen; U.askParts() end
  end
  if not next(wanted) and not next(U.wheels) then return end
  U.MatchCars()
  local alive, loose = {}, {}
  U.Each("fitparts", "__ITEM_Parent_C", function(i, n, id) local k = Name(i:GetClass()); if k:find("^_?ITEM_") then alive[id] = n; loose[k] = loose[k] or {}; table.insert(loose[k], id) end end, function()
    local held = {}; for _, w in pairs(wanted) do for _, p in pairs(w.parts) do if p.itemAddr and (not alive[p.itemAddr] or p.itemName and alive[p.itemAddr] ~= p.itemName) then p.itemAddr, p.itemName = nil, nil end; if p.itemName then held[p.itemName] = true end end end
    for n in pairs(fitted) do if not held[n] then fitted[n] = nil end end
    local turn, things, state = nil, nil, {}
    local function Thing(id) if turn ~= U.jobTurn then turn, things = U.jobTurn, {}; for _, i in ipairs(FindAllOf("__ITEM_Parent_C") or {}) do things[i:GetAddress()] = i end end
      local i = things[id]; if ok(i) and not i.bActorIsBeingDestroyed and Name(i) == alive[id] then return i end end
    U.Each("fitparts", "Pawn", function(car, name, addr)
      local key = U.keyOf[name]; if not key then return end
      local w = wanted[key]; local st = state[addr]
      if not st then st = { did = {}, done = 0, missing = {} }; state[addr] = st; Try("wheels", U.FitWheels, car, key) end
      if not w then return end
      local tank = CarTank(car); if tank and w.fuel and w.fuel >= 0 and not w.fueled then tank.Fuel = w.fuel; w.fueled = true end
      local onCar; local function On() onCar = {}; for _, i in ipairs(U.Attached(car)) do local s = Socket(i); if s then local k = s .. "/" .. Name(i:GetClass()); onCar[k] = onCar[k] or i end end end; On()
      for s, p in pairs(w.parts) do if not st.did[s] then st.did[s] = true
        local attached = onCar[s .. "/" .. p.class]
        if attached then p.itemAddr, p.itemName = attached:GetAddress(), Name(attached); fitted[p.itemName] = true; st.done = st.done + 1
        elseif p.itemAddr and alive[p.itemAddr] then st.done = st.done + 1
        elseif ok(car.VehicleMesh) then
          local at, best, far = car.VehicleMesh:GetSocketLocation(FName(s)), nil, 400
          for _, id in ipairs(loose[p.class] or {}) do if not fitted[alive[id]] then local i = Thing(id); if i then local d = Dist(i:K2_GetActorLocation(), at); if d < far then best, far = i, d end end end end
          if best then fitted[Name(best)] = true; p.itemAddr = best:GetAddress(); p.itemName = Name(best); st.done = st.done + 1
            U.fitAt[addr] = sec; pcall(function() best.RootComponent:SetCollisionEnabled(3) end); U.Quiet("fit", function() best:AttachItem(car, car.VehicleMesh, FName(s)) end)
            local n = 0; for x in p.v:gmatch("[^=]+") do n = n + 1; local what = VALUES[n]; Try("value", function() best:SetParameterCurrent(what, tonumber(x), false, 0) end) end
          else st.missing[#st.missing+1] = s end
          if U.Over() then return true end -- the rest of this car in the next frame
        end end end
      local say = st.done .. " fitted, missing " .. table.concat(st.missing, " "); if w.said ~= say then w.said = say; P(name .. " parts " .. say) end
    end)
  end)
end

-- ---------- talking: joiner -> host through ServerCamera (a word the game ignores), host -> joiner through ClientMessage
local records, driving, soft = {}, {}, {}
local moving, queuedServerTravel = -99, nil -- trip is declared at the top
local driverRelease, pendingDriverRelease = {}, {}
local savedOnce, lastSave, serverTraveling = nil, 0, false
local H = {}      -- what to do with each kind of message: H.x(words, sender)
local function Split(s) local t = {}; for w in (s .. "|"):gmatch("([^|]*)|") do t[#t+1] = w end return t end
local function ToHost(...)
  local words = { ... }
  if words[1] == "B" or words[1] == "X" then P("send ~" .. table.concat(words, "|")) end
  local pc = MyPC(); if pc then pc:ServerCamera(FName("~" .. table.concat(words, "|"))) end
end
function ToAll(text, except) for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() and not (except and Name(pc) == except) then pc:ClientMessage("~" .. text, FName("UTN"), 0.0) end end end -- ToAll is declared at the top
U.ASKS = { A = 2, B = 1, D = 3, E = 2, F = 0, G = 2, H = 2, I = 2, J = 1, L = 0, N = 4, Q = 1, S = 2, V = 6, W = 3, X = 0, Y = 0, Z = 0 } -- message -> words it needs
U.budget = {}
function U.Refuse(from, why) -- one line per player and reason, never one per message
  U.refused = U.refused or {}; local k = (ok(from) and Name(from) or "?") .. " " .. why
  if not U.refused[k] then U.refused[k] = true; P("refused from " .. k) end
end
function U.MayAsk(cmd, w, from) -- server: is this a message a player's game sends, and is there room for it?
  if not ok(from) then return false end
  local need = U.ASKS[cmd]; if not need then U.Refuse(from, "unknown message"); return false end
  if #w < need then U.Refuse(from, "short ~" .. cmd); return false end
  local id, now = Name(from), os.clock(); local k = U.budget[id]
  if not k then local n = 0; for _ in pairs(U.budget) do n = n + 1 end; if n > 200 then U.budget = {} end; k = { 400, now }; U.budget[id] = k end
  k[1] = math.min(400, k[1] + (now - k[2]) * 60); k[2] = now
  if k[1] < 1 then U.Refuse(from, "too many messages"); return false end
  k[1] = k[1] - 1; return true
end
function U.Num(s, low, high, other) local n = tonumber(s); if not n or n ~= n or n < low or n > high then return other end return n end
local function Take(text, from)
  if text:sub(1, 1) ~= "~" then return end
  local w = Split(text:sub(2)); local cmd = table.remove(w, 1)
  if HOST and not U.MayAsk(cmd, w, from) then return end
  if cmd == "B" or cmd == "C" or cmd == "X" then P("receive ~" .. cmd .. " from " .. (ok(from) and Name(from) or "unknown")) end
  local f = H[cmd]; if f then Try("msg ~" .. tostring(cmd), f, w, from) end
end
if HOST then RegisterHook("/Script/Engine.PlayerController:ServerCamera", function(self, m) if U.leaving then return end Try("take", function() Take(m:get():ToString(), self:get()) end) end)
else RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(_, s) if U.leaving then return end Try("take", function() Take(s:get():ToString()) end) end) end
function U.askParts() ToHost("Z"); P("asked the server for the parts of all cars") end
function H.Z(w, from) -- joiner: where the host's cars stand
  if HOST then -- a joiner has no parts list (what was sent while its world still loaded is lost): send it again
    if ok(from) then local who = Name(from); for id in pairs(sentTo) do if id:sub(1, #who) == who then sentTo[id] = nil end end; U.toldTo[who] = nil end
    return
  end
  if w[1] == "1" then U.carPos = {} end
  for key, class, x, y, z in tostring(w[2]):gmatch("([^,;]+),([^,;]+),(-?%d+),(-?%d+),(-?%d+)") do U.carPos[key] = { class = class, X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } end
end
U.ToHost = ToHost
function H.O(w) if not HOST then U.wheels[w[1]] = w[2] end end -- joiner: wheel sizes of one car
U.wantCar = {} -- host: controller -> name of the car that player says he got into
function H.J(w, from) if HOST and ok(from) then U.wantCar[Name(from)] = w[1] end end
local function Pos(l) return string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) end
local function UnPos(s) local x, y, z = s:match("^(-?%d+),(-?%d+),(-?%d+)$"); x, y, z = tonumber(x), tonumber(y), tonumber(z)
  if not x or math.abs(x) > 2e6 or math.abs(y) > 2e6 or math.abs(z) > 2e5 then return nil end return { X = x, Y = y, Z = z } end
local function Nearest(list, class, at, far) local best; if not at then return nil end; for _, a in ipairs(list) do if Name(a:GetClass()) == class then local d = Dist(a:K2_GetActorLocation(), at); if d < far then best, far = a, d end end end return best end

-- ---------- clock
local lastWeather
local function Sky() return All("BP_StylizedWeather_C")[1] end
local function Clock() local s = Sky(); if s then ToAll(string.format("T|%d|%d|%d", math.floor(s.CurrentHour), math.floor(s["Current Minute"]), s["Before Weather"])) end end
function H.T(w)
  local s = Sky(); if not s then return end
  local mine2, host = s.CurrentHour * 60 + s["Current Minute"], tonumber(w[1]) * 60 + tonumber(w[2])
  if math.abs(mine2 - host) > 5 or lastWeather ~= w[3] then lastWeather = w[3]; P(string.format("clock %d -> %d, weather %s -> %s", mine2, host, tostring(s["Before Weather"]), w[3])); s["Time Skip"](s, tonumber(w[1]), tonumber(w[2]), tonumber(w[3])) end
end

-- ---------- things in the hands. Whoever takes a thing gets it for himself (the engine tears it off), when he lets go the host makes it anew for all
local mineItem, lastPos, waiting = {}, {}, {}
U.lastCar, U.localItems = {}, {}
local function Values(i) return U.ParamText(i) end
function U.Hangers(i) local t = {}; for _, x in ipairs(U.Attached(i)) do local s = Socket(x); if s then t[#t+1] = { x, s } end end return t end -- a tire on a wheel, a filter on an engine
local function Held()
  local h, t = MyHero(), {}; if not h then return t end
  local a = h.ItemsInHand; for n = 1, #a do local i = a[n]; if i and ok(i) then t[Name(i)] = i end end
  local g = h.PhysicsHandleGrab; g = ok(g) and g.GrabbedComponent; if ok(g) then local o = g:GetOwner(); if ok(o) and Name(o:GetClass()):find("^_?ITEM_") then t[Name(o)] = o end end
  return t
end
local function Where(i) local car, s = i:GetAttachParentActor(), Socket(i); if s and ok(car) and Name(car:GetClass()):find("^CAR_") then return "@" .. Name(car:GetClass()) .. ":" .. s end; if s and ok(car) and Name(car:GetClass()):find("^_?ITEM_") then return "&" .. Name(car:GetClass()) .. ":" .. s end return Pos(i:K2_GetActorLocation()) end
function U.HangText(i) local t = {}; for _, x in ipairs(U.Hangers(i)) do t[#t+1] = x[2] .. ">" .. U.PathOf(x[1]:GetClass()) .. ">" .. U.ParamText(x[1]) end return table.concat(t, ";") end
function U.ShowHeld(i) local h = MyHero(); local a = h and h.ItemsInHand; local now = a and a[(h.ItemInHandIndex or 0) + 1]; if now and ok(now) and now:GetAddress() == i:GetAddress() and i.bHidden then i:SetActorHiddenInGame(false) end end -- the server hid it for the others
function U.mineItem() return mineItem end
local function Hands() -- joiner, a few times a second
  local held = Held()
  for id, i in pairs(held) do
    if not mineItem[id] then
      mineItem[id] = { item = i, still = 0 }; if i.bTearOff then U.Lost(Name(i:GetClass()), lastPos[id] or "") end -- in the same moment as somebody else, who was first
      if i.Role == 1 then ToHost("H", Name(i:GetClass()), lastPos[id] or Pos(i:K2_GetActorLocation()), U.lastCar[id] or ""); P("took " .. Name(i:GetClass()) .. " " .. tostring(lastPos[id])) end
    end
  end
  for id, m in pairs(mineItem) do
    if not ok(m.item) or m.item.bActorIsBeingDestroyed then mineItem[id] = nil -- eaten, sold, thrown away
    elseif held[id] then m.still = 0; if m.item.Role == 3 and not m.shown then m.shown = true; U.ShowHeld(m.item) end
    elseif m.item.Role == 3 then -- let go
      local at = Where(m.item); m.still = (at == m.at) and m.still + 1 or 0; m.at = at
      if m.still >= 2 then
        local on = m.item:GetAttachParentActor()
        ToHost("N", m.item:GetClass():GetFullName():match("%s(.+)$"), at, string.format("%.0f", m.item:K2_GetActorRotation().Yaw), Values(m.item), ok(on) and Pos(on:K2_GetActorLocation()) or "", U.HangText(m.item)); P("let go " .. Name(m.item:GetClass()) .. " " .. at)
        for _, x in ipairs(U.Hangers(m.item)) do x[1]:K2_DestroyActor() end; if at:find("^[@&]") then U.Quiet("off", function() m.item:DetachItemFrom() end) end
        m.item:K2_DestroyActor(); mineItem[id] = nil
      end
    end
  end
end
local function WatchThings() -- joiner, once a second: remember where things lie, and drop what somebody else has taken. Those far away every 5th time
  local turn, held, h, at; U.watchRound = (U.watchRound or 0) + 1; local round, n0 = U.watchRound, 0
  U.Each("watch things", "__ITEM_Parent_C", function(i, id)
    if turn ~= U.jobTurn then turn, held, h = U.jobTurn, Held(), MyHero(); at = h and h:K2_GetActorLocation() end
    n0 = n0 + 1; local l = i:K2_GetActorLocation()
    if lastPos[id] and at and (n0 + round) % 5 ~= 0 and math.abs(l.X - at.X) + math.abs(l.Y - at.Y) > 3000 then return end
    if not Name(i:GetClass()):find("^_?ITEM_") then return end
    if i.Role == 3 and not i.bTearOff and not mineItem[id] and not held[id] and not ok(i:GetAttachParentActor()) then
      -- made on this computer only. If it appeared after the spawn book was opened, hand it to the host for everybody
      U.localItems[id] = U.localItems[id] or sec
      if U.SHARE and h and U.menuAt and sec - U.menuAt <= 300 and U.localItems[id] >= U.menuAt and sec - U.localItems[id] >= 2 and Dist(l, at) < 1500 then
        ToHost("N", U.PathOf(i:GetClass()), Pos(l), string.format("%.0f", i:K2_GetActorRotation().Yaw), Values(i), "")
        P("my mod spawned " .. Name(i:GetClass()) .. "; sent to the server to make it shared"); i:K2_DestroyActor(); return
      end
    end
    local on = i.bTearOff and i:GetAttachParentActor(); if on and ok(on) and mineItem[Name(on)] then return end -- hangs on a thing of mine
    if i.bTearOff and not mineItem[id] and not held[id] then i:K2_DestroyActor(); P("gone " .. id)
    elseif i.Role == 1 and not mineItem[id] and not held[id] then local up = i:GetAttachParentActor() -- the engine shows a tire on its wheel, but the wheel itself does not know about it
      if ok(up) and not Socket(i) and Name(up:GetClass()):find("^_?ITEM_") then local n = Name(i:GetClass()); local s = n:find("Airfilter") and "socAirfilter" or n:find("WheelTire") and not ok(up:GetAttachParentActor()) and "socTire"
        if s and U.nested[id] ~= Name(up) then U.nested[id] = Name(up); U.Quiet("nested", function() i:AttachItem(up, up.RootComponent, FName(s)) end) end end
      lastPos[id] = Where(i); local on = i:GetAttachParentActor(); U.lastCar[id] = ok(on) and Pos(on:K2_GetActorLocation()) or nil end
  end)
end
local dying = {}
function H.H(w, from) -- host: somebody took it
  local i; if not w[1]:find("^_?ITEM_") or not (UnPos(w[2]) or w[2]:find("^[@&]")) then U.Refuse(from, "bad ~H"); return end
  local car, s = w[2]:match("^[@&]([^:]+):(.+)$")
  for _, x in ipairs(Items()) do if not x.bTearOff and Name(x:GetClass()) == w[1] then
    if car then if Where(x) == w[2] then
      local near = UnPos(w[3] or ""); local d = near and Dist(x:GetAttachParentActor():K2_GetActorLocation(), near) or 0
      if not i or d < (U.takeFar or 0) then i = x; U.takeFar = d end
    end else local d = Dist(x:K2_GetActorLocation(), UnPos(w[2])); if d < 200 and (not i or d < Dist(i:K2_GetActorLocation(), UnPos(w[2]))) then i = x end end
  end end
  if not i then P("taken but not found " .. w[1] .. " " .. w[2]); if sec - (U.takenAt and U.takenAt[w[1] .. w[2]] or -99) < 5 and ok(from) then from:ClientMessage("~I|X:" .. w[1] .. ":" .. w[2] .. "|lost=1", FName("UTN"), 0.0) end; if TEST then for _, x in ipairs(Items()) do if Name(x:GetClass()) == w[1] then P("  there is " .. Where(x) .. " really " .. Pos(x:K2_GetActorLocation()) .. " tear " .. tostring(x.bTearOff) .. " parent " .. (ok(x:GetAttachParentActor()) and Name(x:GetAttachParentActor()) or "-")) end end end return end
  if car or ok(i:GetAttachParentActor()) then i:DetachItemFrom() end; U.takenAt = U.takenAt or {}; U.takenAt[w[1] .. w[2]] = sec
  for _, x in ipairs(U.Hangers(i)) do x[1]:SetActorEnableCollision(false); x[1]:TearOff(); dying[#dying+1] = { x[1], sec + 3 } end
  i:SetActorHiddenInGame(true); i:SetActorEnableCollision(false); i:TearOff(); dying[#dying+1] = { i, sec + 3 }; P("taken " .. w[1] .. " " .. w[2])
end
local function Bury() for n = #dying, 1, -1 do local d = dying[n]; if sec >= d[2] then if ok(d[1]) then d[1]:K2_DestroyActor() end table.remove(dying, n) end end end
function U.GamePath(s, kind) -- "/Game/.../ITEM_x.ITEM_x_C": a clean path to a class whose name fits the pattern
  if type(s) ~= "string" or #s > 300 or s:find("//", 1, true) or s:find("..", 1, true) then return false end
  local last = s:match("^/Game/[%w_/%-]+%.([%w_%-]+_C)$"); return last ~= nil and last:find(kind) ~= nil
end
function H.N(w, from) -- host: a thing comes back into the world
  if not U.GamePath(w[1], "^_?ITEM_") or not (UnPos(w[2]) or w[2]:find("^@CAR_[%w_%-]+:.") or w[2]:find("^@Trailer[%w_%-]*:.") or w[2]:find("^&_?ITEM_[%w_%-]+:.")) then U.Refuse(from, "bad ~N"); return end
  local class = StaticFindObject(w[1]); if not ok(class) then LoadAsset(w[1]:match("^[^.]+")); class = StaticFindObject(w[1]) end
  if not ok(class) or not Name(class):find("^_?ITEM_") then P("unknown thing " .. w[1]); return end
  local cname, s = w[2]:match("^[@&]([^:]+):(.+)$"); local at, car = UnPos(w[2]), nil
  if cname then local near = UnPos(w[5] or ""); if near then car = Nearest(All(cname), cname, near, 3000) else for _, c in ipairs(All(cname)) do car = c end end; if not car then return end; at = car:K2_GetActorLocation(); at.Z = at.Z + 200 end
  local i = World():SpawnActor(class, { X = at.X, Y = at.Y, Z = at.Z + (car and 0 or 5) }, { Pitch = 0, Yaw = U.Num(w[3], -1e4, 1e4, 0), Roll = 0 })
  if not ok(i) then P("could not make " .. w[1]); return end
  U.SetParams(i, w[4])
  if car then local radio = s == "socCassette" and ok(car.childMagnitola) and car.childMagnitola.ChildActor; if radio and ok(radio) then i:AttachItem(car, car.VehicleMesh, FName(s)); radio:InsertCassette(i, false) else i:AttachItem(car, w[2]:sub(1, 1) == "&" and car.RootComponent or car.VehicleMesh, FName(s)) end end
  for sock, path, v in (w[6] or ""):gmatch("([%w_]+)>([^>;]+)>([^;]*)") do if U.GamePath(path, "^_?ITEM_") then local c = U.ClassOf(path); local l = i:K2_GetActorLocation(); local x = ok(c) and World():SpawnActor(c, { X = l.X, Y = l.Y, Z = l.Z + 30 }, { Pitch = 0, Yaw = 0, Roll = 0 })
    if x and ok(x) then U.SetParams(x, v); x:AttachItem(i, i.RootComponent, FName(sock)); x:SetReplicates(true); x:SetReplicateMovement(true); P("with " .. Name(c) .. " on it") end end end
  i:SetReplicates(true); i:SetReplicateMovement(true); P("back " .. Name(class) .. " " .. w[2])
end

-- ---------- doors, switches, boxes: what one player works, works for everybody
local replay, pendingDoors = false, {}
local WORKS = { "BP_Door_Universal_C", "OBJ_Switch_C", "BP_Container_Cardboard_C", "_ITEM_CarDoor_parent_C", "BP_PostContainer_C", "BP_Trasher_C", "BP_RecordPlayer_C", "OBJ_Tv_C" }
local worked, workHook = {}, {}
local function DoorKey(a) return Name(a:GetClass()) .. "|" .. (Socket(a) or "") end
local function CaptureTripDoors(car)
  local states, at = {}, car:K2_GetActorLocation()
  for _, door in ipairs(All("_ITEM_CarDoor_parent_C")) do
    if Dist(door:K2_GetActorLocation(), at) < 2500 then local key = DoorKey(door); states[key] = door.IsClosed; P("travel door captured " .. key .. " closed=" .. tostring(door.IsClosed)) end
  end
  return states
end
local function RestoreTripDoors(car)
  if not (trip and trip.doorStates and ok(car)) then return end
  local at, done = car:K2_GetActorLocation(), 0
  for _, door in ipairs(All("_ITEM_CarDoor_parent_C")) do
    if Dist(door:K2_GetActorLocation(), at) < 2500 then
      local key, wanted = DoorKey(door), trip.doorStates[DoorKey(door)]
      if wanted ~= nil then
        local changed = door.IsClosed ~= wanted
        if changed then replay = true; Try("restore car door", function() door:DoInteract(door.RootComponent) end); replay = false end
        if door.IsClosed == wanted then done = done + 1; if changed then ToAll("A|" .. Name(door:GetClass()) .. "|" .. Pos(door:K2_GetActorLocation()) .. "|" .. (wanted and "1" or "0")) end end
      end
    end
  end
  if done > 0 and trip.doorsRestoredFor ~= car:GetAddress() then trip.doorsRestoredFor = car:GetAddress(); P("travel car doors restored " .. done) end
end
local function SendTripDoors(pc)
  if not (trip and trip.doorStates and ok(pc)) then return end
  local at = ok(trip.vehicle) and trip.vehicle:K2_GetActorLocation() or trip.at
  if not at then return end
  for _, door in ipairs(All("_ITEM_CarDoor_parent_C")) do
    if Dist(door:K2_GetActorLocation(), at) < 2500 then local wanted = trip.doorStates[DoorKey(door)]; if wanted ~= nil then pc:ClientMessage("~A|" .. Name(door:GetClass()) .. "|" .. Pos(door:K2_GetActorLocation()) .. "|" .. (wanted and "1" or "0"), FName("UTN"), 0.0) end end
  end
end
function U.CanWork(a) -- is it one of WORKS, or made from one?
  local k = ok(a) and a:GetClass(); for _ = 1, 12 do if not ok(k) then return false end; local n = Name(k); for _, c in ipairs(WORKS) do if n == c then return true end end; k = k:GetSuperStruct() end return false
end
function U.PartOf(a, name) -- which part of it was pressed: the lid of the bin, the screen of the TV
  if name then local good, c = pcall(function() return a[name] end); if good and type(c) == "userdata" and ok(c) then local mine2, o = pcall(function() return c:GetOwner() end); if mine2 and ok(o) and o:GetAddress() == a:GetAddress() then return c end end end return a.RootComponent
end
local function Work(class, at, who, part)
  local a = class ~= "" and Nearest(All(class), class, UnPos(at), 250); if a and not U.CanWork(a) then a = nil end; if not a then P("nothing to work: " .. class .. " " .. at); return end
  replay = true; Try("work", function() a:DoInteract(U.PartOf(a, part)) end); replay = false; P("works " .. class .. " " .. at .. (class:find("CarDoor") and (" closed=" .. tostring(a.IsClosed)) or ""))
end
local function HookWorks()
  for _, c in ipairs(WORKS) do if c ~= "_ITEM_CarDoor_parent_C" and workHook[c] ~= U.gen then local a = FindFirstOf(c); if ok(a) then
    workHook[c] = U.gen; local k = a:GetClass(); while ok(k) and Name(k) ~= c do k = k:GetSuperStruct() end
    local path = k:GetFullName():match("%s(.+)$") .. ":DoInteract"; if Fresh(path) then Try("workhook " .. c, function() RegisterHook(path, function(self, comp) if replay or U.leaving then return end
      Try("worked", function() local x = self:get(); local at = Pos(x:K2_GetActorLocation()); local n = Name(x:GetClass()); P("I work " .. n .. " " .. at); local p = ""; pcall(function() local c = comp:get(); if ok(c) then p = c:GetFName():ToString() end end); if HOST then ToAll("A|" .. n .. "|" .. at .. "|c=" .. p) else ToHost("A", n, at, "c=" .. p) end end) end) end); P("watch " .. c) end
  end end end
end
function H.A(w, from)
  if w[3] == "0" or w[3] == "1" then
    if not HOST and not readyAt then pendingDoors[#pendingDoors + 1] = { w[1], w[2], w[3] }; return end
    local a = w[1] ~= "" and Nearest(All(w[1]), w[1], UnPos(w[2]), 250); if a and not U.CanWork(a) then a = nil end
    local wanted = w[3] == "1"
    if a and a.IsClosed ~= wanted then replay = true; Try("set door state", function() a:DoInteract(a.RootComponent) end); replay = false; P("set car door " .. w[1] .. " closed=" .. tostring(a.IsClosed)) end
  else local part = w[3] and w[3]:match("^c=([%w_]+)$"); Work(w[1], w[2], nil, part); if HOST then ToAll("A|" .. w[1] .. "|" .. w[2] .. (part and "|c=" .. part or ""), Name(from)) end end
end

-- ---------- states: what is open, how full, how worn and which colour a thing has. The game keeps all of this in each game by itself: a hood that one player
-- opened stayed shut for the others, fuel he poured in or repairs he made were seen by nobody else, and driving cost no fuel. The server's state counts.
-- A thing is named by its car and its place on it (C:car:path), or by its kind and where it lies (L:class:x,y,z)
U.OPENS = { _ITEM_CarHood_parent_C = { { "IsClosed" } }, _ITEM_CarTrunkDoor_parent_C = { { "IsOpened" } }, _ITEM_CarDoor_parent_C = { { "IsClosed" } }, _ITEM_Engine_parent_C = { { "CapIsOpen", "meshCap" } }, _ITEM_Radiator_parent_C = { { "CapOpened", "meshCap" } },
  BP_CarGasTank_C = { { "IsOpened", "meshCap" } }, BP_CarSunVisor_C = { { "IsOpened" } }, BP_CarCeilLamp_C = { { "HandedSwitchedOn", "SM_CarCeilLamp" } }, BP_PostContainer_Door_C = { { "LeftOpened", "meshLeft" }, { "RightOpened", "meshRight" } }, BP_CarMagnitola_C = {}, BP_Vending_C = {}, BP_SandSecret_C = {}, __ITEM_Parent_C = {} }
U.baseOf, U.st, U.toldTo, U.told, U.toldLoose = {}, {}, {}, {}, {}
function U.Base(o) local k = o:GetClass(); local n = Name(k); local b = U.baseOf[n]; if b == nil then b = false; for _ = 1, 12 do if not ok(k) then break end; if U.OPENS[Name(k)] then b = Name(k); break end; k = k:GetSuperStruct() end; U.baseOf[n] = b end return b end
function U.Params(i) local t = {}; pcall(function() i.Parameters_Current:ForEach(function(k, v) t[k:get():ToString()] = v:get() end) end); return t end
function U.ParamText(i) local t = {}; for k, v in pairs(U.Params(i)) do t[#t+1] = k .. "=" .. string.format("%.0f", v) end; table.sort(t); return table.concat(t, ",") end
function U.SetParams(i, text) for k, v in text:gmatch("([%w_ ]+)=(%-?%d+)") do Try("value", function() i:SetParameterCurrent(k, math.floor(U.Num(v, 0, 1e7, 0)), false, 0) end) end end
function U.PaintOf(o) for _, n in ipairs({ "COMP_Painting", "COMP_Painting1" }) do local a, c = pcall(function() return o[n] end); if a and type(c) == "userdata" and ok(c) then return c end end end
function U.Read(o) local t, b = {}, U.Base(o)
  if b then for _, f in ipairs(U.OPENS[b]) do t[f[1]] = o[f[1]] and "1" or "0" end end
  if b == "BP_CarGasTank_C" then t.Fuel = string.format("%.0f", o.Fuel) elseif b == "BP_CarMagnitola_C" then t.pause = o.InPause and "1" or "0"; t.vol = string.format("%.2f", o.NowVolume)
  elseif b == "BP_Vending_C" then t.left = tostring(o.ItemsCount) elseif b == "BP_SandSecret_C" then t.z = string.format("%.0f", U.SandLeft(o))
  elseif b and not b:find("^BP_") then for k, v in pairs(U.Params(o)) do t["#" .. k] = string.format("%.0f", v) end end
  local p = b ~= "BP_CarGasTank_C" and U.PaintOf(o); if p then local c = p.MyColor; t.col = string.format("%.3f,%.3f,%.3f,%.2f", c.R, c.G, c.B, p.MyMetallic) end
  return t end
function U.SandLeft(o) local z = 60; o.ParametersCurrent:ForEach(function(k, v) if k:get():ToString() == "ScaleZ" then z = tonumber(v:get()) or 0 end end); return z end
function U.IsAmount(f) return f == "Fuel" or f:sub(1, 1) == "#" end
function U.Write(o, f, v) local b = U.Base(o)
  if f == "col" then local r, g, l, m = v:match("^([%d%.]+),([%d%.]+),([%d%.]+),([%d%.]+)$"); local p = U.PaintOf(o); if r and p then p:LoadColor({ R = U.Num(r, 0, 100, 0), G = U.Num(g, 0, 100, 0), B = U.Num(l, 0, 100, 0), A = 1.0 }, U.Num(m, 0, 1, 0)) end
  elseif f == "Fuel" and b == "BP_CarGasTank_C" then o.Fuel = math.floor(U.Num(v, 0, o.Fuel_Max > 0 and o.Fuel_Max or 1e7, o.Fuel))
  elseif f:sub(1, 1) == "#" then o:SetParameterCurrent(f:sub(2), math.floor(U.Num(v, 0, 1e7, 0)), false, 0)
  elseif f == "left" and b == "BP_Vending_C" then o.ItemsCount = math.floor(U.Num(v, 0, 100, 0))
  elseif f == "z" and b == "BP_SandSecret_C" then for _ = 1, 12 do if o.bActorIsBeingDestroyed or U.SandLeft(o) <= U.Num(v, 0, 100, 0) + 4 then break end; o:Dig(0.1, {}) end -- somebody digs there
  elseif f == "pause" then o:SetIsPause(v == "1") elseif f == "vol" then o:SetVolume(U.Num(v, 0, 1, 0.5))
  elseif b then for _, x in ipairs(U.OPENS[b]) do if x[1] == f and (o[f] and "1" or "0") ~= v then o:DoInteract(x[2] and o[x[2]] or o.RootComponent) end end end end
function U.Quiet(what, f) -- the game puts a part on "with the hands of the hero", and it takes the first thing out of my hands when somebody else did it
  if not HOST then for _, h in ipairs(All("BP_Hero_C")) do if not (mine and ok(mine) and h:GetAddress() == mine:GetAddress()) then U.other = h; break end end end
  local r = Try(what, f); U.other = nil; return r end
function U.CarThings(car) local t, out = { ["~body"] = car }, {}; for k, i in pairs(U.PartsOf(car)) do t[k] = i end
  car:GetAttachedActors(out, true); for _, x in ipairs(out) do if type(x) == "userdata" and x.get then x = x:get() end; if ok(x) then local n = Name(x):match("^child(%w+)_GEN"); if n and U.Base(x) then t["~" .. n] = x end end end
  return t end
function U.StateMine(car, o) -- did I do this, with a tool or at the wheel?
  local h = MyHero(); if not h then return false end; if car and ok(h.ImInCar) and h.ImInCar:GetAddress() == car:GetAddress() then return true end
  return os.clock() - (U.toolAt or -9) < 2.5 and Dist(h:K2_GetActorLocation(), o:K2_GetActorLocation()) < 700 end
function U.FarOff(a, b) a, b = tonumber(a) or 0, tonumber(b) or 0; return math.abs(a - b) > math.max(20, math.abs(b) * 0.005) end
function U.StateOf(key, o, told, car) -- joiner: compare one thing with what I last saw and with what the server says
  local id, now = o:GetAddress() .. Name(o), os.clock(); local r = U.st[id]; if not r then r = { born = now, f = {} }; U.st[id] = r end; r.at = now
  local say = {}
  for f, v in pairs(U.Read(o)) do local s, want, amount = r.f[f], told and told[f], U.IsAmount(f); if not s then s = { seen = v }; r.f[f] = s end
    if now < (s.hold or 0) then s.seen = v
    elseif want and (want ~= s.told or now < r.born + 3 and v ~= want and not (amount and not U.FarOff(v, want))) then s.told = want
      if v ~= want then U.Quiet("state", function() U.Write(o, f, want) end); s.hold = now + 1.5; s.seen = want end
    elseif v ~= s.seen and now > r.born + 3 then
      if amount then
        if U.StateMine(car, o) then if (U.FarOff(v, s.seen) or tonumber(v) == 0) and now > (s.sent or -9) + 1.5 then say[#say+1] = f .. "=" .. v; s.seen, s.told, s.sent = v, v, now; if told then told[f] = v end end
        elseif want and math.abs((tonumber(v) or 0) - (tonumber(want) or 0)) > 1500 then U.Quiet("state", function() U.Write(o, f, want) end); s.seen = want
        elseif want then s.seen = v end
      elseif f ~= "col" or U.StateMine(car, o) then say[#say+1] = f .. "=" .. v; s.seen, s.told = v, v; if told then told[f] = v end; P("I changed " .. key .. " " .. f .. " to " .. v) end
    end
  end
  if #say > 0 then ToHost("I", key, table.concat(say, ";")) end
end
function U.LooseTold(class, at) local best, far; for _, e in ipairs(U.toldLoose[class] or {}) do local d = Dist(e.at, at); if d < 40 and (not far or d < far) then best, far = e, d end end return best end
function U.MyStates() -- joiner
  local h = MyHero(); if not h then return end; local at = h:K2_GetActorLocation()
  local t = {}; for n, i in pairs(Held()) do t[#t+1] = n .. U.ParamText(i) end; table.sort(t); t = table.concat(t); if t ~= U.toolWas then if U.toolWas and #t > 0 and #U.toolWas > 0 and t:gsub("%d", "") == U.toolWas:gsub("%d", "") then U.toolAt = os.clock() end; U.toolWas = t end
  for _, c in ipairs(All("Pawn")) do local key = U.keyOf[Name(c)]; if key and Name(c:GetClass()):find("^CAR_") and Dist(c:K2_GetActorLocation(), at) < 12000 then
    U.Later("state " .. key, function() if not ok(c) or c.bActorIsBeingDestroyed then return end; local all = U.CarThings(c); local radio, tape = all["~Magnitola"], all.socCassette
      if radio then if tape and not ok(radio.MyCassette) then U.Quiet("tape", function() radio:InsertCassette(tape, true) end); P("tape in the radio of " .. key) elseif not tape and not ok(radio.MyCassette) and ok(radio.Audio) and radio.Audio:IsPlaying() then radio.Audio:Stop() end end
      for path, o in pairs(all) do local k = key .. ":" .. path; U.told[k] = U.told[k] or {}; Try("car state", U.StateOf, "C:" .. k, o, U.told[k], c) end end) end end
end
function U.LooseStates(near, f) -- things that lie about, and doors that belong to no car: f(thing, class, place)
  local function One(i) if i.bTearOff or i.bHidden or i.bActorIsBeingDestroyed then return end; local l = i:K2_GetActorLocation(); if not near(l) then return end
    local p = i:GetAttachParentActor(); if ok(p) and not Name(p:GetClass()):find("^_?ITEM_") then return end; if ok(p) and ok(p:GetAttachParentActor()) then return end
    f(i, Name(i:GetClass()), l) end
  U.Each("loose states", "__ITEM_Parent_C", One, function() for _, k in ipairs({ "BP_PostContainer_Door_C", "BP_Vending_C", "BP_SandSecret_C" }) do U.Each("loose " .. k, k, One) end end) end
function U.MyLoose() -- joiner
  local h = MyHero(); if not h then return end; local at, held = h:K2_GetActorLocation(), Held()
  U.LooseStates(function(l) return math.abs(l.X - at.X) + math.abs(l.Y - at.Y) < 2500 end, function(i, class, l) if i.Role == 3 and class:find("^_?ITEM_") or held[Name(i)] then return end
    local e = U.LooseTold(class, l); if not e then return end; U.StateOf("L:" .. class .. ":" .. Pos(l), i, e.f)
    if e.f.sell == "1" and not i.IsSelling and not i.InHand then i.IsSelling = true; if (tonumber(e.f.price) or 0) > 0 then i.Price = math.floor(tonumber(e.f.price)) end
      local s, far; for _, x in ipairs(All("BP_ItemShopper_C")) do local d = Dist(x:K2_GetActorLocation(), l); if d < 60 and (not far or d < far) then s, far = x, d end end
      U.goods[Name(i)] = i.Price; if s then s.MyItem = i; i.MyShopper = s; Try("price", function() s:SetPrice(); U.goods[Name(i)] = i.Price end) end end end)
  for _, v in ipairs(All("BP_Vending_C")) do if v.ImBusy and Dist(v:K2_GetActorLocation(), at) < 800 then U.menuAt = sec end end end -- what a machine gives me is for everybody
function U.TellState(pc, key, id, t) -- server: what this player does not know yet
  local who = Name(pc); local c = U.toldTo[who]; if not c then c = {}; U.toldTo[who] = c end; local k, say, now = c[key], {}, os.clock()
  if not k or k.id ~= id then k = { id = id, f = {}, at = {} }; c[key] = k end
  for f, v in pairs(t) do local was = k.f[f]; if was ~= v and (not was or not U.IsAmount(f) or U.FarOff(v, was) and now > (k.at[f] or -9) + 2) then k.f[f] = v; k.at[f] = now; say[#say+1] = f .. "=" .. v end end
  if #say > 0 then pc:ClientMessage("~I|" .. key .. "|" .. table.concat(say, ";"), FName("UTN"), 0.0) end end
function U.Guests() local t = {}; for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() and ok(pc.Pawn) and not U.leftBy[Name(pc)] then t[#t+1] = { pc, pc.Pawn:K2_GetActorLocation() } end end return t end
U.leftBy, U.goods, U.nested = {}, {}, {}
function U.HostStates() -- server
  local g = U.Guests(); if #g == 0 then return end
  for _, x in ipairs(g) do for _, y in ipairs(g) do local v = U.sits[Name(y[1])]; if v and x ~= y and ok(y[1].PlayerState) then U.TellState(x[1], "P:" .. y[1].PlayerState.PlayerId .. ":sit", Name(y[1]), { sit = v }) end end end
  for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") then local l, near = c:K2_GetActorLocation(), false; for _, x in ipairs(g) do if Dist(l, x[2]) < 12000 then near = true end end
    if near then local key = Name(c); U.Later("state " .. key, function() if not ok(c) or c.bActorIsBeingDestroyed then return end; local l2, guests = c:K2_GetActorLocation(), U.Guests()
      for path, o in pairs(U.CarThings(c)) do local t = U.Read(o); for _, x in ipairs(guests) do if Dist(l2, x[2]) < 12000 then U.TellState(x[1], "C:" .. key .. ":" .. path, Name(o), t) end end end end) end end end
end
function U.HostLoose() local g, sent = U.Guests(), 0; if #g == 0 then return end; U.lay = U.lay or {}
  U.LooseStates(function(l) for _, x in ipairs(g) do if math.abs(l.X - x[2].X) + math.abs(l.Y - x[2].Y) < 3000 then return true end end end, function(i, class, l)
    local id, p = i:GetAddress(), Pos(l); if U.lay[id] ~= p then U.lay[id] = p return end -- still moving
    local t = U.Read(i); if class:find("^_?ITEM_") then t.sell = i.IsSelling and "1" or "0"; if i.IsSelling then t.price = tostring(i.Price) end end
    for _, x in ipairs(U.Guests()) do if math.abs(l.X - x[2].X) + math.abs(l.Y - x[2].Y) < 3000 then U.TellState(x[1], "L:" .. class .. ":" .. p, Name(i), t) end end end) end
function U.Named(key, near, far) -- server: the thing that a message means
  local kind, a, b = key:match("^(%u):([%w_%-]+):(.+)$"); if kind == "C" then for _, c in ipairs(All("Pawn")) do if Name(c) == a and Name(c:GetClass()):find("^CAR_") and Dist(c:K2_GetActorLocation(), near) < far then return U.CarThings(c)[b] end end
  elseif kind == "L" then local at = UnPos(b); if at and Dist(at, near) < far then local o = Nearest(All(a), a, at, 150); return o end end end
function H.I(w, from)
  if not HOST then local kind, a, b = w[1]:match("^(%u):([^:]+):(.+)$"); local e
    if kind == "P" then U.sitTold[a] = w[2]:match("^sit=([%-%d%.,]+)$"); return end
    if kind == "X" then U.Lost(a, b); return end
    if kind == "C" then local k = a .. ":" .. b; U.told[k] = U.told[k] or {}; e = U.told[k] elseif kind == "L" then local at = UnPos(b); if not at then return end; U.toldLoose[a] = U.toldLoose[a] or {}
      for _, x in ipairs(U.toldLoose[a]) do if Dist(x.at, at) < 8 then e = x.f; break end end; if not e then local l = U.toldLoose[a]; e = {}; l[#l+1] = { at = at, f = e }; if #l > 150 then table.remove(l, 1) end end end
    if e then for f, v in w[2]:gmatch("([^=;]+)=([^;]*)") do e[f] = v end end return end
  local pawn = ok(from) and from.Pawn; if not ok(pawn) or #w[2] > 500 then return end
  if w[1] == "P:me:sit" then local v = w[2]:match("^sit=(%-?%d+,%-?%d+,%-?%d+,%-?%d+,[01])$"); local p = v and UnPos(v:match("^(.+),[^,]+,[^,]+$")); U.sits[Name(from)] = p and Dist(p, pawn:K2_GetActorLocation()) < 1000 and v or "0"; return end
  local o = U.Named(w[1], pawn:K2_GetActorLocation(), 3500); if not o or not ok(o) or not U.Base(o) and not Name(o:GetClass()):find("^CAR_") then if U.nothingAt ~= sec then U.nothingAt = sec; P("state of nothing " .. w[1]:sub(1, 80)) end; return end
  local have, c = U.Read(o), U.toldTo[Name(from)]; c = c and c[w[1]]
  for f, v in w[2]:gmatch("([^=;]+)=([^;]*)") do if have[f] and (f == "col" and v:match("^[%d%.]+,[%d%.]+,[%d%.]+,[%d%.]+$") or v:match("^%d+%.?%d*$")) then Try("state", U.Write, o, f, v); if c then c.f[f] = v end; if not U.IsAmount(f) then P("state " .. w[1] .. " " .. f .. "=" .. v) end end end
end
U.sitTold, U.sits, U.sitDone = {}, {}, {}
function U.MySeat() -- joiner: the game does not show the others that I sit
  local h = MyHero(); if not h then return end; local say = "0"
  if h.ImSitting and not ok(h.ImInCar) then local best, far; for _, x in ipairs(All("BP_RestPlace_C")) do local d = Dist(x:K2_GetActorLocation(), h:K2_GetActorLocation()); if d < 250 and (not far or d < far) then best, far = x, d end end
    local lie = best and Name(best:GetClass()):find("Bed") and best.CHAR_Hero_Sleep
    if lie and ok(lie) then say = Pos(lie:K2_GetComponentLocation()) .. "," .. string.format("%.0f", lie:K2_GetComponentRotation().Yaw) .. ",1"
    elseif best and ok(best.Arrow) then say = Pos(best.Arrow:K2_GetComponentLocation()) .. "," .. string.format("%.0f", best.Arrow:K2_GetComponentRotation().Yaw) .. ",0" end end
  if say ~= U.sitSaid and (say ~= "0" or U.sitSaid) then U.sitSaid = say; ToHost("I", "P:me:sit", "sit=" .. say) end end
function U.OthersSit() -- everybody else who sits on a chair or a bed: the game's own sitting pose
  local me = MyHero(); for _, h in ipairs(All("BP_Hero_C")) do local ps, id = h.PlayerState, Name(h)
    if ok(ps) and not (me and me:GetAddress() == h:GetAddress()) and ok(h.childCharacter) then local v = U.sitTold[tostring(ps.PlayerId)]; if v == "0" then v = nil end; local body = h.childCharacter.ChildActor
      if ok(body) and v ~= U.sitDone[id] and not ok(h.ImInCar) then U.sitDone[id] = v
        if v then U.OnChair(body, v); P("sits " .. id .. " " .. v) else U.StandUp(body); U.Restand(h, body); P("stands " .. id) end end end end end
function U.Lost(class, at) -- joiner: somebody else was a moment faster
  for id, m in pairs(U.mineItem()) do if ok(m.item) and Name(m.item:GetClass()) == class and (lastPos[id] or "") == at then U.mineItem()[id] = nil; local paid = U.goods[id]; local ps = MyPC().PlayerState
    if paid and paid > 0 and ok(ps) then ps.Money = ps.Money + paid end; local h = MyHero(); if h and m.item.InHand then Try("lost", function() h:UnsetItemFromHand() end) end; m.item:K2_DestroyActor(); P("somebody else was faster: " .. class); return end end end
function U.CashWatch() -- joiner: the game takes the cash away in my game only
  local ps = MyPC(); ps = ps and ps.PlayerState; if not ok(ps) then return end; local h = MyHero(); if not h then return end; local at, now, seen = h:K2_GetActorLocation(), ps.Money, {}
  for _, m in ipairs(All("ITEM_Money_C")) do local l = m:K2_GetActorLocation(); if m.Role == 1 and Dist(l, at) < 1500 then seen[Name(m)] = Pos(l) end end
  if U.cashGen == U.gen and now > (U.cashWas or now) then for n, p in pairs(U.cash or {}) do if not seen[n] then ToHost("H", "ITEM_Money_C", p, ""); P("took cash " .. p) end end end
  U.cash, U.cashWas, U.cashGen = seen, now, U.gen end
LoopAsync(HOST and 500 or 350, function() ExecuteInGameThread(function() if crossing or U.leaving or serverTraveling or not readyAt or sec < readyAt + 4 then return end; U.stateRound = (U.stateRound or 0) + 1
  if HOST then Try("states", U.HostStates); if U.stateRound % 2 == 0 then Try("loose", U.HostLoose) end
  else Try("cash", U.CashWatch); Try("seat", U.MySeat); Try("others sit", U.OthersSit); Try("states", U.MyStates); if U.stateRound % 3 == 0 then Try("loose", U.MyLoose) end; if U.stateRound % 100 == 0 then local t = os.clock() - 60; for k, r in pairs(U.st) do if r.at < t then U.st[k] = nil end end end end end) return false end)

-- Whoever stands on something movable tells the server his place measured from that thing. A mound of sand or a machine is made in each game by itself, the server
-- does not know the one I stand on, and took me to be at the middle of the map. On things that do not count as movable the real place is told
U.firm = {}
function U.Firm(c) if c.Mobility == 2 then c.Mobility = 1 end end
if not HOST then
  LoopAsync(50, function() if U.leaving or crossing or not readyAt then return false end; ExecuteInGameThread(function() if U.leaving or crossing then return end; Try("base", function() local h = MyHero(); local b = h and h.BasedMovement.MovementBase
    if b and ok(b) and b.Mobility == 2 then local o = b:GetOwner(); if ok(o) and o.Role == 3 and not o.bNetStartup then U.Firm(b); P("standing on " .. Name(o)) end end end) end) return false end)
  LoopAsync(2000, function() if U.leaving or crossing or not readyAt then return false end; ExecuteInGameThread(function() if U.leaving or crossing then return end
    U.Each("firm", "_BP_SavedObject_Parent_C", function(a, n, id) if U.firm[id] == n then return end; U.firm[id] = n; if a.Role ~= 3 then return end
      for _, x in ipairs(a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.StaticMeshComponent"))) do if type(x) == "userdata" and x.get then x = x:get() end; if ok(x) then U.Firm(x) end end end) end) return false end)
end
-- ---------- money and needs of each player, kept by the host in one small file per name
local STATS, restored, lastStats = { "Money", "StatHealth", "StatHungry", "StatThirst", "StatSleep", "DistanceTraveled" }, false, nil
function U.SafeName(n) n = n:sub(1, 60); local s = n:upper(); if s == "" or s == "CON" or s == "PRN" or s == "AUX" or s == "NUL" or s:find("^COM%d$") or s:find("^LPT%d$") then return "_" .. n end return n end -- Windows keeps these names for itself
local function File(name) name = U.SafeName(name); return (E("PLAYERS") or ".") .. "/" .. name:gsub("[^%w_%-]", "_") .. ".txt" end
local function MyStats() local pc = MyPC(); local ps = pc and pc.PlayerState; if not ok(ps) then return end local v = {}; for n, k in ipairs(STATS) do v[n] = string.format("%.1f", type(ps[k]) == "number" and ps[k] or 0) end return table.concat(v, ","), ps end
function U.StatsFile(name, id) return File(id and #id == 32 and id:match("^%x+$") and "id_" .. id:lower() or name) end
function H.Q(w, from) local f = io.open(U.StatsFile(w[1], w[3]), "r"); local s = f and f:read("a") or (E("OWN_MONEY") == "1" and w[2] and w[2] ~= "" and w[2]) or "2500,100,100,100,100,0"; if f then f:close() end; from:ClientMessage("~R|" .. s, FName("UTN"), 0.0); P("player " .. w[1] .. " has " .. s); if trip and sec - moving < 240 and trip.who[w[1]] then from:ClientMessage("~K|" .. trip.who[w[1]] .. "|" .. trip.car, FName("UTN"), 0.0) end; SendTripDoors(from) end
function H.S(w, from)
  local n, good = 0, true; for v in (w[2] .. ","):gmatch("([^,]*),") do n = n + 1; if not v:match("^%-?%d+%.?%d*$") or not U.Num(v, -1e9, 1e12) then good = false end end
  if not good or n ~= 6 or #w[2] > 150 then U.Refuse(from, "bad ~S"); return end
  local f = io.open(U.StatsFile(w[1], w[3]), "w"); if f then f:write(w[2]); f:close() end end
function H.R(w) local _, ps = MyStats(); if not ps then return end local n = 0; for v in w[1]:gmatch("[^,]+") do n = n + 1; local k = STATS[n]; if not k or not tonumber(v) then break end; ps[k] = type(ps[k]) == "number" and math.type(ps[k]) == "integer" and math.floor(tonumber(v)) or tonumber(v) end; restored = true; P("my things back: " .. (MyStats() or "")) end
local function Stats() if not restored then ToHost("Q", E("NAME", "Player"), myStart or "", E("ACCOUNT", "")) else local s = MyStats(); if s and s ~= lastStats then lastStats = s; ToHost("S", E("NAME", "Player"), s, E("ACCOUNT", "")) end end end

-- ---------- passengers: G beside a car that somebody drives
local riding
-- Seats besides the driver's: 1 front, 2 behind the driver, 3 behind the front seat. The car's inside camera sits at the driver's eyes,
-- so the front seat is its mirror image; only cars with rear doors have a back row, as far behind as those doors are.
U.seatCache = {}
function U.Rel(car, p) local o, f, r, u = car:K2_GetActorLocation(), car:GetActorForwardVector(), car:GetActorRightVector(), car:GetActorUpVector(); local x, y, z = p.X - o.X, p.Y - o.Y, p.Z - o.Z
  return { X = x * f.X + y * f.Y + z * f.Z, Y = x * r.X + y * r.Y + z * r.Z, Z = x * u.X + y * u.Y + z * u.Z } end
U.BENCH = { CAR_Wagon_C = -84, CAR_Huntress_C = -84, CAR_Hamster_C = false } -- how far the back bench is behind the front seats, measured; the Hamster has back doors but no bench
function U.SeatsOf(car) -- { X, Y, Z = where a passenger's hero goes, dx, dy = how far that is from the driver }
  local k = Name(car:GetClass()); if U.seatCache[k] then return U.seatCache[k] end
  local eye = U.Rel(car, car.camInside:K2_GetComponentLocation()); local w = 2 * math.abs(eye.Y); local list = { { dx = 0, dy = w } }
  local names, has = car.VehicleMesh:GetAllSocketNames(), {}; for i = 1, #names do local s = names[i]; has[(s.get and s:get() or s):ToString()] = true end
  if has.socDoorLeft_Rear and has.socDoorLeft then
    local m = car.VehicleMesh; local back = m:GetSocketTransform(FName("socDoorLeft_Rear"), 2).Translation.X - m:GetSocketTransform(FName("socDoorLeft"), 2).Translation.X
    local row = U.BENCH[k]; if row == nil then row = back * 0.71 end -- the bench is nearer than its doors: 84 against 118 in the cars measured
    if row then list[2], list[3] = { dx = row, dy = 0 }, { dx = row, dy = w } end
  end
  for _, s in ipairs(list) do s.X, s.Y, s.Z = eye.X + s.dx, eye.Y + s.dy, eye.Z - 76 end -- a hero's eyes are 76 above its middle
  U.seatCache[k] = list; P(string.format("seats of %s: %d for passengers, eyes (%.0f %.0f %.0f)", k, #list, eye.X, eye.Y, eye.Z)); return list
end
local function Sit(hero, car, n)
  local s = U.SeatsOf(car)[n]; if not s then return end
  U.Seated(hero); hero:SetActorEnableCollision(false); hero.CharacterMovement:SetMovementMode(0, 0); hero:K2_AttachToActor(car, FName("None"), 2, 1, 2, false)
  hero:K2_SetActorRelativeLocation({ X = s.X, Y = s.Y, Z = s.Z }, false, {}, true)
end
local function Stand(hero, car, n) -- beside his own door, so nobody lands on somebody else
  local s = U.SeatsOf(car)[n or 1] or { dx = 0, dy = 1 }; local side, back = s.dy > 0 and 230 or -230, s.dx
  hero:K2_DetachFromActor(1, 1, 1); local l, r, f = car:K2_GetActorLocation(), car:GetActorRightVector(), car:GetActorForwardVector()
  hero:K2_SetActorLocation({ X = l.X + r.X * side + f.X * back, Y = l.Y + r.Y * side + f.Y * back, Z = l.Z + 110 }, false, {}, true); hero:SetActorEnableCollision(true); hero:K2_SetActorRotation({ Pitch = 0, Yaw = car:K2_GetActorRotation().Yaw, Roll = 0 }, false); hero.CharacterMovement:SetMovementMode(WALK, 0)
end
function U.AskSeat(car) if U.askAt and sec - U.askAt < 2 then return end U.askAt, U.askCar = sec, car; U.carFull = nil; ToHost("G", Name(car:GetClass()), Pos(car:K2_GetActorLocation()), E("NAME", "Player")) end
local function ToggleRide()
  local h = MyHero(); if not h or U.getOut or ok(h.ImInCar) then return end
  if riding then ToHost("L"); if ok(riding) then U.getOut = { riding, U.rideSeat, os.clock() + 1.5 } end; riding = nil; P("I get out"); return end
  local best, far = nil, TEST and 5000 or 500; for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") then local d = Dist(c:K2_GetActorLocation(), h:K2_GetActorLocation()); if d < far then best, far = c, d end end end
  if best then U.AskSeat(best) end
end
function H.U(w) -- joiner: the server's answer, my seat number or 0 when the car is full
  local n, c, h = tonumber(w[1]) or 0, U.askCar, MyHero(); U.askAt, U.askCar = nil, nil
  if n == 0 then U.carFull = true; P("no free seat in that car"); return end
  if not h or ok(h.ImInCar) or not ok(c) or c.bActorIsBeingDestroyed then ToHost("L", "D"); return end
  riding, U.rideSeat = c, n; Sit(h, c, n); P("I ride in " .. Name(c) .. " seat " .. n)
end
local rides = {}
function U.SeatFor(id, h, c, want) -- server: the free seat nearest to him; players who left or whose car is gone hold none
  local here, taken = {}, {}; for _, pc in ipairs(All("PlayerController")) do here[Name(pc)] = true end
  for who, r in pairs(rides) do if who == id or not here[who] or not ok(r[1]) or not ok(r[2]) or r[2].bActorIsBeingDestroyed then rides[who] = nil elseif r[2]:GetAddress() == c:GetAddress() then taken[r[3]] = true end end
  if want and U.SeatsOf(c)[want] and not taken[want] then return want end
  local at, best, far = U.Rel(c, h:K2_GetActorLocation()), nil, 1e30
  for n, s in ipairs(U.SeatsOf(c)) do if not taken[n] then local d = Dist(at, s); if d < far then best, far = n, d end end end
  return best
end
function H.G(w, from)
  if not w[1]:find("^CAR_") then U.Refuse(from, "bad ~G"); return end
  local h, id = from.Pawn, Name(from); if not ok(h) or Name(h:GetClass()) ~= "BP_Hero_C" then return end
  local c, want = Nearest(All(w[1]), w[1], UnPos(w[2]), 1500), nil
  if c and U.tripTell and ok(U.tripTell[1]) and c:GetAddress() == U.tripTell[1]:GetAddress() and trip and trip.seatOf and w[3] then want = trip.seatOf[w[3]]; trip.seatOf[w[3]] = nil; P("back from the tunnel: " .. w[3] .. " had seat " .. tostring(want)) end
  local n = c and U.SeatFor(id, h, c, want)
  if n then rides[id] = { h, c, n }; Sit(h, c, n); P("passenger " .. id .. " in " .. Name(c) .. " seat " .. n) else P("no seat for " .. id .. " in " .. w[1]) end
  from:ClientMessage("~U|" .. (n or 0), FName("UTN"), 0.0)
end
function H.L(w, from) local r = rides[Name(from)]; rides[Name(from)] = nil; if r and w[1] == "D" then P("passenger took the wheel or lost his seat " .. Name(from)); if ok(r[1]) and ok(from.Pawn) and from.Pawn:GetAddress() == r[1]:GetAddress() and ok(r[2]) then Stand(r[1], r[2], r[3]) end return end
  if r and ok(r[1]) and ok(r[2]) then Stand(r[1], r[2], r[3]); P("passenger out") end end
if not HOST then RegisterKeyBind(Key.G, function() ExecuteInGameThread(function() Try("ride", ToggleRide) end) end); LoopAsync(300, function() if readyAt and sec > readyAt + 4 and not crossing and not U.leaving then ExecuteInGameThread(function() if not crossing and not U.leaving then Try("hands", Hands) end end) end return false end) end

-- ---------- my own character in the outside view (C). The game hides my head (and my body) because its camera sits in it, and does not
-- bring them back for the outside camera. A passenger has no outside camera in the game, so C gives him one on the engine's camera arm.
function U.OwnBody(h, show)
  local b = ok(h.childCharacter) and h.childCharacter.ChildActor; if not ok(b) or not ok(b.skBase) then return end
  local s, head = b.skBase, FName("head")
  if show then
    if U.ownWas ~= b:GetAddress() then U.ownWas = b:GetAddress(); U.ownHid = b.bHidden; P("outside view: showing my own character") end
    if b.bHidden then b:SetActorHiddenInGame(false) end
    if s:IsBoneHiddenByName(head) then s:UnHideBoneByName(head) end
  elseif U.ownWas then
    if U.ownWas == b:GetAddress() then if not s:IsBoneHiddenByName(head) then s:HideBoneByName(head, 0) end; if U.ownHid then b:SetActorHiddenInGame(true) end; P("inside view: my head is out of the way again") end
    U.ownWas = nil
  end
  return b
end
function U.RideCam(h, car) -- passenger: car = outside, nil = back to his own eyes
  local cam = nil; for _, c in ipairs(All("CameraComponent")) do local o = c:GetOwner(); if ok(o) and o:GetAddress() == h:GetAddress() and c:IsActive() then cam = c end end
  if car and not U.rideCam then
    if not cam then return end
    local arm = h:AddComponentByClass(StaticFindObject("/Script/Engine.SpringArmComponent"), false, { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false); if not ok(arm) then return end
    local p, r = cam:GetAttachParent(), cam.RelativeLocation; U.rideCam = { cam = cam, arm = arm, parent = p, sock = cam:GetAttachSocketName(), X = r.X, Y = r.Y, Z = r.Z, turn = cam.bUsePawnControlRotation }
    arm.bUsePawnControlRotation = true; arm.bDoCollisionTest = false; arm.TargetArmLength = 650; arm.TargetOffset = { X = 0, Y = 0, Z = 130 }
    cam:K2_AttachToComponent(arm, FName("SpringEndpoint"), 2, 2, 1, false); cam:K2_SetRelativeLocation({ X = 0, Y = 0, Z = 0 }, false, {}, true)
    U.FaceAhead(car, -8) -- start behind the car, like the driver's
    local b = U.OwnBody(h, true)
    if b and ok(car.VehicleMesh) then U.rideCam.solid = b:GetActorEnableCollision(); b:SetInCar(true); b:SetActorEnableCollision(false); b:K2_AttachToComponent(car.VehicleMesh, FName("socDriver"), 2, 2, 2, false); U.SitDown(b, car, U.rideSeat)
      for _, p2 in ipairs(PARTS) do local c = b[p2]; if ok(c) and p2 ~= "skBase" then c:SetMasterPoseComponent(b.skBase, true) end end end
  elseif not car and U.rideCam then
    local k = U.rideCam; U.rideCam = nil
    if ok(k.cam) and ok(k.parent) then k.cam:K2_AttachToComponent(k.parent, k.sock, 2, 2, 1, false); k.cam:K2_SetRelativeLocation({ X = k.X, Y = k.Y, Z = k.Z }, false, {}, true); k.cam.bUsePawnControlRotation = k.turn end
    if riding and ok(riding) then U.FaceAhead(riding, 0) end
    if ok(k.arm) then k.arm:K2_DestroyComponent(k.arm) end
    if ok(h.childCharacter) and ok(h.childCharacter.ChildActor) then local b = h.childCharacter.ChildActor; U.StandUp(b); if ok(h.ImInCar) then b:SetInCar(true) end end
    if ok(h.childCharacter) and ok(h.childCharacter.ChildActor) and not ok(h.ImInCar) then local b = h.childCharacter.ChildActor; b:SetInCar(false); b:SetActorEnableCollision(false); b:K2_AttachToComponent(h.childCharacter, FName("None"), 2, 2, 2, false); if k.solid then b:SetActorEnableCollision(true) end end
    U.OwnBody(h, false)
  end
end
function U.FaceAhead(car, pitch) local pc = MyPC(); if ok(pc) then pc:SetControlRotation({ Pitch = pitch, Yaw = car:K2_GetActorRotation().Yaw, Roll = 0 }) end end
function U.RideTurn() -- a passenger looks where he likes, and his view turns with the car as the driver's does
  local o = U.getOut -- getting out: the server holds me on the seat until it hears of it, so I stay without collision until then, or I would shove the car away
  if o then local h = MyHero(); if not h or ok(h.ImInCar) then U.getOut = nil elseif not ok(h:GetAttachParentActor()) or os.clock() > o[3] then U.getOut = nil; if ok(o[1]) and not o[1].bActorIsBeingDestroyed then Stand(h, o[1], o[2]) else h:SetActorEnableCollision(true); h.CharacterMovement:SetMovementMode(WALK, 0) end end end
  if not riding or not ok(riding) or riding.bActorIsBeingDestroyed then U.turnCar = nil; return end
  local yaw = riding:K2_GetActorRotation().Yaw
  if U.turnCar ~= riding:GetAddress() then U.turnCar, U.turnYaw = riding:GetAddress(), yaw; U.FaceAhead(riding, 0); return end
  local d = (yaw - U.turnYaw + 180) % 360 - 180; if math.abs(d) < 0.01 then return end
  U.turnYaw = yaw; local pc = MyPC(); local r = pc:GetControlRotation(); pc:SetControlRotation({ Pitch = r.Pitch, Yaw = r.Yaw + d, Roll = 0 })
end
function U.CarAwake(car) -- a shared car is made asleep on the server, and the copy in my game can stay asleep: when I take the wheel it has to move here, my game drives it
  local m = car.VehicleMesh
  if car.Role ~= 2 or not ok(m) or car.bActorIsBeingDestroyed or m:IsSimulatingPhysics(FName("None")) then U.stuckAt = nil; return end
  U.stuckAt = U.stuckAt or os.clock(); if os.clock() < U.stuckAt + 0.6 then return end
  if U.Ground(car) == false then return end
  U.stuckAt = nil; car:SetPhysics(true); m:WakeAllRigidBodies(); P("my car was asleep in my game; woke " .. Name(car) .. ", moves now " .. tostring(m:IsSimulatingPhysics(FName("None"))))
end
U.softHero = {}
function U.SoftRiders() -- the server takes a passenger's collision away, but that is not sent to the other games: there he would push the car from the inside
  local me = MyHero(); local mine = me and me:GetAddress(); local seen = {}
  local new = me and sec - readyAt < 25 and ok(me.ImInCar) and me.ImInCar:K2_GetActorLocation() -- just out of the tunnel: also those who stand at my car, they are about to get in
  for _, h in ipairs(All("BP_Hero_C")) do local id = h:GetAddress()
    if id ~= mine then seen[id] = true; local a = h:GetAttachParentActor()
      if ok(a) and Name(a:GetClass()):find("^CAR_") or not ok(a) and not ok(h.PlayerState) or new and Dist(h:K2_GetActorLocation(), new) < 700 then if h:GetActorEnableCollision() then h:SetActorEnableCollision(false); U.softHero[id] = true end
        local b = ok(h.childCharacter) and h.childCharacter.ChildActor; if ok(b) and b:GetActorEnableCollision() then b:SetActorEnableCollision(false) end
      elseif U.softHero[id] then U.softHero[id] = nil; h:SetActorEnableCollision(true) end end end
  for id in pairs(U.softHero) do if not seen[id] then U.softHero[id] = nil end end
end
function U.OwnLook()
  local h = MyHero(); if not h then return end
  local car, seat = h.ImInCar, riding and ok(riding) and not riding.bActorIsBeingDestroyed or U.getOut
  if not seat or ok(car) then U.rideOut = nil end
  if U.rideOut and not U.rideCam then U.RideCam(h, riding) elseif U.rideCam and not U.rideOut then U.RideCam(h, nil) end
  if ok(car) then U.CarAwake(car); if next(U.pass) then Try("pass through", U.PassThrough, car) end else U.stuckAt = nil end
  U.OwnBody(h, U.rideCam ~= nil or ok(car) and car.NowIsFirstPersonCamera == false)
end
U.wheelRest = {}
function U.WheelsDown() -- a car that somebody else drives (or nobody) has no physics in my game: its wheels hang still at one height. Put each on the ground, as its springs would
  local me, K = MyHero(), StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"); if not me or not ok(K) then return end
  local at, seen, black = me:K2_GetActorLocation(), {}, { R = 0, G = 0, B = 0, A = 0 }; U.wheelRound = (U.wheelRound or 0) + 1
  for n0, c in ipairs(All("Pawn")) do local rest = U.wheelRest[c:GetAddress()]; local glide = U.glide[c:GetAddress()]
    if rest and (rest.ticks or 0) == 0 and (n0 + U.wheelRound) % 10 ~= 0 and not (glide and glide.putAt and Lib():GetRealTimeSeconds(c) - glide.putAt < 0.2) then seen[c:GetAddress()] = true
    elseif Name(c:GetClass()):find("^CAR_") and not c.bActorIsBeingDestroyed and ok(c.VehicleMesh) then
    local l = c:K2_GetActorLocation(); local id = c:GetAddress()
    -- a car that I do not drive follows the server. With physics of its own here (after a tunnel) it fights the server's place and shakes
    if c.Role == 1 and c.VehicleMesh:IsSimulatingPhysics(FName("None")) and not (ok(me.ImInCar) and me.ImInCar:GetAddress() == id) then
      c:SetPhysics(false); if c.VehicleMesh:IsSimulatingPhysics(FName("None")) then c.VehicleMesh:SetSimulatePhysics(false) end
      U.calmed = (U.calmed or 0) + 1; if U.calmed <= 5 or U.calmed % 200 == 0 then P("physics off for " .. Name(c) .. ", it follows the server (" .. U.calmed .. ")") end end
    if Dist(l, at) < 6000 and not c.VehicleMesh:IsSimulatingPhysics(FName("None")) then seen[id] = true
      local k = U.wheelRest[id] or {}; U.wheelRest[id] = k
      local r = c:K2_GetActorRotation(); local moved = not k.at or Dist(k.at, l) > 1 or math.abs(k.pitch - r.Pitch) + math.abs(k.roll - r.Roll) > 0.2
      if moved then k.at, k.pitch, k.roll, k.ticks = l, r.Pitch, r.Roll, 12 end
      for _, n in ipairs(U.WHEELS) do local x = c["Vehicle_Wheel_" .. n]; local w = ok(x) and x.WheelMesh; if ok(w) and (k["r" .. n] ~= x.WheelRadius or k["z" .. n] and math.abs(k["z" .. n] - w.RelativeLocation.Z) > 0.3) then k["r" .. n] = x.WheelRadius; k.ticks = 12; if TEST then k.resets = (k.resets or 0) + 1; if k.resets % 10 == 1 then P("wheels set back " .. k.resets .. " times on " .. Name(c)) end end end end -- the game put it back
      if (k.ticks or 0) > 0 and c:GetActorUpVector().Z > 0.7 then k.ticks = k.ticks - 1
        for _, n in ipairs(U.WHEELS) do local x = c["Vehicle_Wheel_" .. n]; local w = ok(x) and x.WheelMesh
          if ok(w) and ok(w:GetAttachParent()) then local q = w.RelativeLocation
            local p, hit = w:K2_GetComponentLocation(), {}
            if K:LineTraceSingleForObjects(c, { X = p.X, Y = p.Y, Z = p.Z + 60 }, { X = p.X, Y = p.Y, Z = p.Z - 150 }, { 0 }, false, {}, 0, hit, true, black, black, 0.0) and hit.ImpactPoint then
              local z = math.max(-14, math.min(20, q.Z + hit.ImpactPoint.Z + x.WheelRadius - p.Z)); z = math.abs(z - q.Z) > 0.2 and q.Z + (z - q.Z) * 0.6 or q.Z
              k["z" .. n] = z; if z ~= q.Z then w:K2_SetRelativeLocation({ X = q.X, Y = q.Y, Z = z }, false, {}, true) end end end end end end end end
  for id in pairs(U.wheelRest) do if not seen[id] then U.wheelRest[id] = nil end end
end
function U.RideView() if riding and not (MyHero() and ok(MyHero().ImInCar)) then U.rideOut = not U.rideOut; U.OwnLook() end end
if not HOST then LoopAsync(50, function() if readyAt and sec > readyAt + 4 and not crossing and not U.leaving then ExecuteInGameThread(function() if not crossing and not U.leaving then Try("wheels down", U.WheelsDown) end end) end return false end) end
if not HOST then RegisterKeyBind(Key.C, function() ExecuteInGameThread(function() Try("ride view", U.RideView) end) end)
  LoopAsync(10, function() if riding or U.turnCar or U.getOut then ExecuteInGameThread(function() if not crossing and not U.leaving then Try("ride turn", U.RideTurn) end end) end return false end)
  LoopAsync(100, function() if readyAt and not crossing and not U.leaving then ExecuteInGameThread(function() if not crossing and not U.leaving then Try("soft riders", U.SoftRiders); if sec > readyAt + 4 then Try("own look", U.OwnLook) end end end) end return false end) end
local tunnelTested = false
local function Far() -- test only
  if not (HOST and TEST and readyAt) or E("TUNNEL") or E("CRASH") or sec ~= readyAt + 34 then return end
  local far, bd, me = nil, 0, anchor; for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") then local d = Dist(c:K2_GetActorLocation(), me); if d > bd then far, bd = c, d end end end
  local n, a = {}, All("BP_ChunkSpawner_C"); P("chunks " .. #a)
  if far then for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() and ok(pc.Pawn) and ok(pc.PlayerState) and pc.PlayerState.PlayerNamePrivate:ToString():find("^join2") then
    local l = far:K2_GetActorLocation(); local to = { X = l.X + 300, Y = l.Y, Z = l.Z + 150 }; pc.Pawn:K2_SetActorLocation(to, false, {}, true); pc:ClientSetLocation(to, ZERO); P("test: join2 goes far " .. Name(far) .. string.format(" %.0f m ", bd / 100) .. V(to)) end end end
end
-- other players never push a car on this computer: somebody sitting in it would throw it into the sky
local function Soften() local me = MyHero(); for _, h in ipairs(All("BP_Hero_C")) do local id = h:GetAddress(); if soft[id] == nil and not (me and me:GetAddress() == id) then soft[id] = true
  if not (ok(h.CapsuleComponent) and ok(h.Mesh)) then soft[id] = nil; return end
  h.CapsuleComponent:SetCollisionResponseToChannel(5, 0); h.CapsuleComponent:SetCollisionResponseToChannel(6, 0); h.Mesh:SetCollisionEnabled(0); P("soft " .. Name(h)) end end end
-- ---------- the next region, fainting, saving
local function Level() return All("CONT_Level_C")[1] end
local gates = {}

-- ---------- on foot: the game sets the speed (walk, sprint, crouch) only in the game of the player himself. A server that does not know it
-- walks him at the old speed and pulls him back all the time. So he tells his speed and height, and the server takes his place from him.
U.gait, U.feet = {}, {}
function H.E(w, from) if HOST then U.gait[Name(from)] = { U.Num(w[1], 50, 1500, 350), U.Num(w[2], 30, 120, 88) } end end
function U.Trust(h, yes) local m = h.CharacterMovement; if ok(m) then m.bIgnoreClientMovementErrorChecksAndCorrection = yes; m.bServerAcceptClientAuthoritativePosition = yes end end
function U.Hold(h) if HOST and ok(h) then U.feet[Name(h)] = os.clock(); U.Trust(h, false) end end -- the server is moving him: for a moment the server is right
function U.Seated(h) if HOST and ok(h) then U.Hold(h); local m = h.CharacterMovement; if ok(m) then m.bIgnoreClientMovementErrorChecksAndCorrection = true end end end -- on a seat the car decides where he is: no corrections, they shake his view
function U.Feet()
  for _, pc in ipairs(All("PlayerController")) do local h = pc.Pawn
    if not pc:IsLocalPlayerController() and ok(h) and Name(h:GetClass()) == "BP_Hero_C" then
      local id, m, g = Name(h), h.CharacterMovement, U.gait[Name(pc)]
      if ok(m) then
        if ok(h:GetAttachParentActor()) then U.Seated(h) elseif m.MovementMode == 0 or not U.feet[id] then U.Hold(h) -- in a car or on a seat, or new
        elseif os.clock() - U.feet[id] > 1.5 and not m.bServerAcceptClientAuthoritativePosition then U.Trust(h, true); if not U.trustSaid then U.trustSaid = true; P("players on foot lead their own steps") end end
        if g then if math.abs(m.MaxWalkSpeed - g[1]) > 0.5 then m.MaxWalkSpeed = g[1] end
          local c = h.CapsuleComponent; if math.abs(c:GetUnscaledCapsuleHalfHeight() - g[2]) > 0.5 then c:SetCapsuleHalfHeight(g[2], true) end end
      end end end end
function U.TellGait() local h = MyHero(); if not h or ok(h.ImInCar) then return end
  if riding then local m = h.CharacterMovement; if ok(riding) and ok(h:GetAttachParentActor()) and m.MovementMode ~= 0 then m:SetMovementMode(0, 0) end return end -- on a seat nobody walks or falls
  local s = string.format("%.0f|%.0f", h.CharacterMovement.MaxWalkSpeed, h.CapsuleComponent:GetUnscaledCapsuleHalfHeight())
  if s ~= U.gaitSaid or U.gaitGen ~= U.gen or sec - (U.gaitAt or -99) >= 10 then U.gaitSaid, U.gaitGen, U.gaitAt = s, U.gen, sec; ToHost("E", s:match("^[^|]+"), s:match("[^|]+$")) end end
LoopAsync(HOST and 100 or 50, function() ExecuteInGameThread(function() if crossing or U.leaving or serverTraveling or not readyAt then return end; if HOST then Try("feet", U.Feet) else Try("gait", U.TellGait) end end) return false end)
local function Tunnel() -- clients report crossing; the headless authority also watches replicated player pawns
  if tunnelled or crossing then return end
  if HOST then
    for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() and ok(pc.Pawn) then
      local pawn, h, c = pc.Pawn, pc.Pawn, nil
      if Name(pawn:GetClass()):find("^CAR_") then c = pawn; local d = driving[Name(pc)]; h = d and d.hero or nil
      else c = pawn.ImInCar; c = ok(c) and c or nil end
      local actor = c or pawn; local l = actor:K2_GetActorLocation()
      for _, g in ipairs(gates) do local dx, dy, a = l.X - g.at.X, l.Y - g.at.Y, -math.rad(g.q.Yaw); local x, y = dx * math.cos(a) - dy * math.sin(a), dx * math.sin(a) + dy * math.cos(a)
        if math.abs(x) < g.e.X + 150 and math.abs(y) < g.e.Y + 150 and math.abs(l.Z - g.at.Z) < g.e.Z + 300 then
          tunnelled = true; P("server saw player " .. Name(pc) .. " enter tunnel " .. g.to); H.B({ g.to, c and Name(c:GetClass()) or "" }, pc); return
        end
      end
    end end
    return
  end
  if not readyAt then return end
  local h = MyHero(); if not h then return end
  local c = h.ImInCar; c = ok(c) and c or nil; local l = (c or h):K2_GetActorLocation()
  for _, g in ipairs(gates) do local dx, dy, a = l.X - g.at.X, l.Y - g.at.Y, -math.rad(g.q.Yaw); local x, y = dx * math.cos(a) - dy * math.sin(a), dx * math.sin(a) + dy * math.cos(a)
    if math.abs(x) < g.e.X + 150 and math.abs(y) < g.e.Y + 150 and math.abs(l.Z - g.at.Z) < g.e.Z + 300 then tunnelled = true; _G.UTSNetPendingTunnel = g.to; P("tunnel to " .. g.to); Dark(); ToHost("B", g.to, c and Name(c:GetClass()) or ok(riding) and Name(riding:GetClass()) or ""); return end end
end
local function HookTravel()
  local p = "/Game/_MAPS/CONT_Level.CONT_Level_C:"
  -- Instrumentation: who calls the game's own region change, and when. Blueprint hooks report after the call returns,
  -- so a crash inside one shows as the "travel trace" line before it with no "returned" line after it.
  local cb = "/Game/_OBJECTS/ChangeBiom/BP_ChangeBiom.BP_ChangeBiom_C:SetBiomToGo"
  if Fresh(cb) then Try("hook SetBiomToGo", function() RegisterHook(cb, function(self) P("travel trace: native SetBiomToGo returned on " .. ROLE .. (U.serverOwnTravel and " during UTSNet travel" or ", called by the game itself")) end) end); P("watch SetBiomToGo") end
  if Fresh(p .. "GoToNextBiom") then Try("hook GoToNextBiom", function() RegisterHook(p .. "GoToNextBiom", function() P("travel trace: native GoToNextBiom returned on " .. ROLE) end) end); P("watch GoToNextBiom") end
  -- nobody leaves the region alone: the last box of each tunnel is switched off (the fading box before it stays) and watched here
  local boxes = {}; for _, a in ipairs(All("BP_ChangeBiom_C")) do for _, n in ipairs({ "boxTransit", "boxStartFade" }) do local x = a[n]; if x and ok(x) then boxes[#boxes+1] = x end end end
  for _, x in ipairs(boxes) do local id = x:GetAddress(); if soft[id] == nil then local o = x:GetOwner(); soft[id] = false
    if ok(o) and Name(o:GetClass()) == "BP_ChangeBiom_C" then
      local e = x:GetScaledBoxExtent(); P("biombox " .. Name(x) .. " to " .. o.GoToBiom:ToString() .. " at " .. V(x:K2_GetComponentLocation()) .. " extent " .. V(e))
      -- Off on the server too: a remote player's pawn overlapping it there made the game start its own region change
      -- at the same time as ours.
      if Name(x) == "boxTransit" or Name(x) == "boxStartFade" then x:SetCollisionEnabled(0) end
      if Name(x) == "boxTransit" then
        gates[#gates+1] = { at = x:K2_GetComponentLocation(), q = x:K2_GetComponentRotation(), e = { X = e.X, Y = e.Y, Z = e.Z }, to = o.GoToBiom:ToString() }; P("tunnel " .. gates[#gates].to .. " at " .. V(gates[#gates].at)) end end end end
  if HOST then
    if Fresh(p .. "AddWorldLoopNumber") then RegisterHook(p .. "AddWorldLoopNumber", function()
      if trip and ok(trip.vehicle) then trip.loopSeen = true; trip.vehicle.Founded = true; P("native biome save event; driven car marked found") end
    end) end
    local savePath = "/Game/_WORK/UnrealSaves/BP_SaveController.BP_SaveController_C:SavingGame"
    if Fresh(savePath) then RegisterHook(savePath, function(self)
      if SERVER and trip then P("native SavingGame begin on " .. Name(self:get())) end
    end, function(self)
      if SERVER and trip then P("native SavingGame returned on " .. Name(self:get())) end
    end) end
    return
  end
  if Fresh(p .. "QuitGame") then RegisterHook(p .. "QuitGame", function() stay = true; P("player leaves") end) end
end
function H.B(w, from) -- host: use the game's own tunnel transition
  w[2] = w[2] or ""; local real = false; for _, a in ipairs(All("BP_ChangeBiom_C")) do if a.GoToBiom:ToString() == w[1] then real = true end end
  if not real or not (w[2] == "" or w[2]:find("^CAR_")) then U.Refuse(from, "tunnel to nowhere " .. w[1]:sub(1, 40)); return end
  driverRelease, pendingDriverRelease = {}, {}
  local l, me = Level(), MyHero()
  P("tunnel asked " .. tostring(l) .. " " .. tostring(me))
  if not l or not me or sec - moving < 60 then return end
  local ride = ok(from) and rides[Name(from)]; ride = ride and ok(ride[2]) and ride[2] or nil; if ride then w[2] = Name(ride:GetClass()) end -- a passenger reached the tunnel first
  if w[2] == "" then for _, d in pairs(driving) do if ok(d.car) then w[2] = Name(d.car:GetClass()) end end end
  moving = sec
  local car
  if w[2] ~= "" then -- the car this player drives, not just any car of its class
    local d = ok(from) and driving[Name(from)]; car = ride
    if not car and d and ok(d.car) and Name(d.car:GetClass()) == w[2] then car = d.car end
    if not car then for _, x in pairs(driving) do if ok(x.car) and Name(x.car:GetClass()) == w[2] then car = x.car end end end
    local near = ok(from) and ok(from.Pawn) and from.Pawn:K2_GetActorLocation()
    if not car and near then car = Nearest(All(w[2]), w[2], near, 1e9) end
    if not car then for _, c in ipairs(All(w[2])) do car = c end end
  end
  if car then
    car.Founded = true -- the native save omits driven cars until they are marked found
    local rec = records[Name(car)] or { class = car:GetClass(), items = {} }
    records[Name(car)] = rec; rec.car = car; rec.by = "trip"
    CaptureCarParts(car, rec)
    trip = { car = w[2], classPath = U.PathOf(car:GetClass()), vehicle = car, sourceGen = U.gen, who = {}, record = rec, doorStates = CaptureTripDoors(car), target = w[1], loopSeen = false,
      at = car:K2_GetActorLocation(), yaw = car:K2_GetActorRotation().Yaw }
  else
    trip = { car = w[2], sourceGen = U.gen, who = {}, target = w[1], loopSeen = false }
  end
  for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() and ok(pc.PlayerState) then
    local identity = pc.PlayerState.PlayerNamePrivate:ToString()
    local n = identity:match("^[^|]*")
    local sender = ok(from) and Name(from) == Name(pc)
    local advertised = identity:match("|(CAR_[%w_]*)$")
    local r = rides[Name(pc)]; local mate = r and ok(r[2]) and car and r[2]:GetAddress() == car:GetAddress()
    trip.seatOf = trip.seatOf or {}; trip.seatOf[n] = mate and r[3] or nil; trip.who[n] = mate and "R" or r and "W" or sender and w[2] ~= "" and "D" or advertised and advertised == trip.car and "D" or "W"
    if trip.who[n] == "D" then driverRelease[Name(pc)] = false end
    P("  " .. n .. " " .. trip.who[n])
    pc:ClientMessage("~K|" .. trip.who[n] .. "|" .. trip.car, FName("UTN"), 0.0)
  end end
  P("travel trace: tunnel request from " .. (ok(from) and Name(from) or "the server itself") .. " to " .. w[1] .. ", car " .. (w[2] ~= "" and w[2] or "none") .. ", class " .. tostring(trip.classPath))
  P("tunnel requested to " .. w[1] .. " with " .. w[2] .. (SERVER and "; waiting for clients to finish loading" or "; the host must drive into the tunnel"))
  if SERVER then
    serverTraveling = true; savedOnce = nil
    local dir = E("HANDS"); if dir then local s = Sky(); Note(dir .. "/status.json", string.format('{"ready":false,"players":[],"hour":%d,"at":%d}', s and s.CurrentHour or 0, os.time())) end
    queuedServerTravel = { level = l, hero = me, car = car, target = w[1], queuedAt = sec }
    P("server queued native travel; giving clients time to enter reconnect wait")
  elseif TEST and E("TUNNEL") then -- test the native save/reopen path after simulating the host's tunnel entry
    local start = All("BPChangeBiomStart_C")[1]
    if ok(start) then Try("test native tunnel save", function()
      if ok(car) then car:SetPhysics(false); car:TeleportVehicle(start:K2_GetActorLocation(), { Pitch = 0, Yaw = 90, Roll = 0 }) end
      me:K2_SetActorLocation(start:K2_GetActorLocation(), false, {}, true)
      l.BiomToLoad_Name = w[1]; l:AddWorldLoopNumber()
      local sc = All("BP_SaveController_C")[1]; local sg = ok(sc) and sc.SaveGameObject or nil
      if ok(sc) then sc:SavingGame() end
      if ok(sg) then
        if ok(car) then sg.SavedHero["InCar_52_14A9127B4BCE4F363B912EB78A06B85D"] = car:GetClass()
        else sg.SavedHero["InCar_52_14A9127B4BCE4F363B912EB78A06B85D"] = StaticFindObject("/Script/Engine.Note") end
        sg.SavedHero.HeroPosition_26_5BE1FD134D957FCFDDA27C9266021325.Translation = start:K2_GetActorLocation()
        P("test native save " .. tostring(Lib():SaveGameToSlot(sg, E("SLOT", "UTSR_SaveSlot_1"), 0)) .. " cars " .. tostring(#sg.SavedCars))
      end
       Lib():OpenLevel(Context(), FName(MAP), true, "ChangeBiom?listen?bIsLanMatch")
    end) end
  end
end
function U.FreeExit(at, car) -- the tunnel exit, or when a car stands there the next free place along the road (the exit looks along Y)
  local others = {}; for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") and not (ok(car) and c:GetAddress() == car:GetAddress()) then others[#others+1] = c:K2_GetActorLocation() end end
  local function free(p) for _, l in ipairs(others) do if math.sqrt((l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2) < 650 then return false end end return true end
  if free(at) then return at end
  local base = U.GroundAt(car, at, 100, 400)
  for n = 1, 16 do local p = { X = at.X, Y = at.Y + n * 350, Z = at.Z }
    if free(p) then local g = base and U.GroundAt(car, p, 300, 600)
      if g and math.abs(g - base) < 150 then p.Z = g + (at.Z - base); P(string.format("the tunnel exit is taken; our car goes %.0f m further, to %s", n * 3.5, V(p))); return p end end end
  P("the tunnel exit is taken and no free place near it was found"); return at
end
function U.ServerTravel(q) -- headless authority: save the trip the way the game does, then reopen the map as a listen server
  local l, me, car = q.level, q.hero, q.car
  local function step(n, what) P("travel trace: server step " .. n .. " " .. what) end
  U.serverOwnTravel = true
  local done = Try("server travel", function()
    step(1, "destination " .. q.target)
    -- Plain text, exactly as the tested TUNNEL path sets it. Build 2 tried an FName first: the server process ended
    -- right here with exit code 3 (abort). A wrong-type property write throws inside UE4SS in C++, which pcall
    -- cannot catch, so no type experiments on game properties in this path.
    l.BiomToLoad_Name = q.target
    step(1, "BiomToLoad_Name set")
    local start = All("BPChangeBiomStart_C")[1]
    if ok(start) then
      local at = start:K2_GetActorLocation()
      local home = at; if ok(car) then Try("free exit", function() at = U.FreeExit(home, car) end) end
      if trip then trip.exitAt = { X = at.X, Y = at.Y, Z = at.Z } end
      if ok(car) then Try("trip car to tunnel start", function() car.Founded = true; car:SetPhysics(false); car:TeleportVehicle(at, { Pitch = 0, Yaw = 90, Roll = 0 }) end) end
      if ok(me) then me:K2_SetActorLocation(at, false, {}, true) end
      step(2, "trip car and server hero at the tunnel start " .. V(at))
    else step(2, "no BPChangeBiomStart in this world; positions stay as they are") end
    step(3, "AddWorldLoopNumber"); l:AddWorldLoopNumber(); step(3, "AddWorldLoopNumber returned")
    local sc = All("BP_SaveController_C")[1]; local sg = ok(sc) and sc.SaveGameObject or nil
    if ok(sc) then step(4, "SavingGame"); sc:SavingGame(); step(4, "SavingGame returned") else step(4, "no save controller") end
    if ok(sg) then
      -- The car the travellers sit in goes into the save as the hero's car, so the destination brings that very class back.
      if ok(car) then sg.SavedHero["InCar_52_14A9127B4BCE4F363B912EB78A06B85D"] = car:GetClass() else sg.SavedHero["InCar_52_14A9127B4BCE4F363B912EB78A06B85D"] = StaticFindObject("/Script/Engine.Note") end
      if ok(start) then sg.SavedHero.HeroPosition_26_5BE1FD134D957FCFDDA27C9266021325.Translation = trip and trip.exitAt or start:K2_GetActorLocation() end
      step(5, "save written " .. tostring(Lib():SaveGameToSlot(sg, E("SLOT", "UTSR_SaveSlot_1"), 0)) .. ", saved cars " .. tostring(#sg.SavedCars) .. ", hero car " .. (ok(car) and Name(car:GetClass()) or "none"))
    else step(5, "no save object to patch") end
    step(6, "OpenLevel ChangeBiom as listen server")
    Lib():OpenLevel(Context(), FName(MAP), true, "ChangeBiom?listen?bIsLanMatch?MaxPlayers=" .. tostring(MAX_PLAYERS + 1))
    step(6, "OpenLevel returned; the engine changes the map on its next frame")
    return true
  end)
  if not done then U.serverOwnTravel = false; serverTraveling = false; if Leaving then U.leaving = false end; P("travel trace: server travel failed before the map change; the world stays as it is") end
end
local function AdvanceServerWorld()
  local q = queuedServerTravel
  if not (SERVER and q and sec - q.queuedAt >= 1) then return end
  local ready = _G.UTSNetClientReady or {}
  local allReady = true
  for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() and (ready[Name(pc)] or -999) < sec - 10 then allReady = false end end
  if not allReady then if not q.waitLog or sec - q.waitLog >= 5 then q.waitLog = sec; P("waiting for connected clients to finish chunk loading") end; if sec - q.queuedAt < 60 then return end; P("one player is not ready after 60 s; the trip goes on without waiting for him") end
  if not q.notifiedAt then ToAll("C|" .. q.target); q.notifiedAt = sec; P("all connected clients report ready; preparing native biome transition"); return end
  local travelAge = sec - q.notifiedAt
  if travelAge < 5 then return end
  local pendingDriver = false; for _, released in pairs(driverRelease) do if not released then pendingDriver = true end end
  if pendingDriver then if travelAge < 15 then return end; P("native travel continuing after driver handoff timeout") end
  queuedServerTravel = nil
  if not (ok(q.level) and ok(q.hero)) then serverTraveling = false; P("native GoToNextBiom canceled: level or server hero disappeared"); return end
  if E("NATIVE_GOTO") ~= "1" then U.ServerTravel(q); return end
  -- Old path, only with UTSNET_NATIVE_GOTO=1: in the 05:30 and 05:34 validation runs the headless server process
  -- died inside GoToNextBiom every time and PM2 restarted it (the trip state was lost with it).
  Try("native GoToNextBiom", function()
    if ok(q.car) then
      local inCar = q.hero.ImInCar
      if not (ok(inCar) and inCar:GetAddress() == q.car:GetAddress()) then Try("server enters trip car", function() q.car:EnterToCar(); P("headless authority took the native trip car") end) end
      q.hero.ImInCar = q.car; q.hero.LastCar = q.car; q.car.Founded = true
    end
    P("calling native GoToNextBiom for " .. q.target)
    q.level:GoToNextBiom(q.target)
    P("native GoToNextBiom returned for " .. q.target)
  end)
end
function H.C(w) pendingCross = w[1]; _G.UTSNetPendingTunnel = w[1]; P("queued client travel to " .. w[1]) end
function H.Y(w, from)
  local ready = _G.UTSNetClientReady or {}; _G.UTSNetClientReady = ready; ready[Name(from)] = sec
end -- client has finished loading its world chunks
local function Go() end -- the game owns the biome transition and map load
function H.K(w) seat = w; U.carFull = nil; seatAt = sec; P("my seat: " .. w[1] .. " " .. w[2]) end -- joiner
function H.X(w, from)
  local pc, id = from, Name(from)
  for _, candidate in ipairs(All("PlayerController")) do if candidate:GetAddress() == from:GetAddress() then pc = candidate; id = Name(candidate); break end end
  pendingDriverRelease[id] = true; P("driver release RPC matched " .. id)
  ExecuteInGameThread(function()
    if not ok(pc) then P("driver release controller disappeared " .. id); return end
    local key = Name(pc); local d = driving[key]; driving[key] = nil
    if d and ok(d.hero) then
      pcall(function() d.hero:K2_DetachFromActor(1, 1, 1) end)
      pcall(function() d.hero:SetActorEnableCollision(true) end)
      pcall(function() pc:Possess(d.hero) end)
      pcall(function() if ok(d.hero.CharacterMovement) then d.hero.CharacterMovement:SetMovementMode(WALK, 0) end end)
      if ok(d.car) then local l = d.car:K2_GetActorLocation(); pcall(function() d.hero:K2_SetActorLocation({ X = l.X, Y = l.Y + 220, Z = l.Z + 120 }, false, {}, true) end) end
    else
      P("driver release has no tracked car " .. key); pcall(function() pc:UnPossess() end)
    end
    pendingDriverRelease[key] = nil; driverRelease[key] = true; P("driver handoff complete " .. key)
  end)
end
U.pass = {}
function U.PassThrough(mine) -- driver: cars that overlap mine have no collision in my game until I am clear of them (the server does the same)
  local at = mine:K2_GetActorLocation(); local again = U.passSec ~= sec; U.passSec = sec
  for _, c in ipairs(All("Pawn")) do local id = c:GetAddress(); if Name(c:GetClass()):find("^CAR_") and not c.bActorIsBeingDestroyed then
    local l = c:K2_GetActorLocation(); local d = math.sqrt((l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2) -- not the height: a car without collision must not count as gone because it sank
    if U.pass[id] and (id == mine:GetAddress() or d > 900) then U.pass[id] = nil; U.Solid(c, true); P(Name(c) .. " is solid again in my game")
    elseif not U.pass[id] and U.passNew and id ~= mine:GetAddress() and d < 700 then U.pass[id] = true; U.Solid(c, false); P(Name(c) .. " stands where I came out; no collision with it until I am clear") end
    if U.pass[id] and again then U.Solid(c, false) end -- its parts are fitted one by one
    if U.pass[id] and ok(c.VehicleMesh) and c.VehicleMesh:IsSimulatingPhysics(FName("None")) then c:SetPhysics(false); c.VehicleMesh:SetSimulatePhysics(false) end end end -- it would fall through the ground
  U.passNew = nil
end
local function TakeSeat() -- joiner: back into the car, then the picture opens
  if type(cover) ~= "table" or not readyAt or not (restored or seat) then return end
  if seat and sec - seatAt < 100 then
    local h, best, far = MyHero(), nil, 1e30
    local known = U.tripAt and sec - U.tripSec <= 3; local by = known and U.tripAt or h and h:K2_GetActorLocation()
    if known or sec >= seatAt + 12 then for _, c in ipairs(All(seat[2])) do local d = by and Dist(c:K2_GetActorLocation(), by) or 0; if d < far and (not known or d < 800) then best, far = c, d end end end
    if seat[1] == "D" then if h and ok(h.ImInCar) then P("travel trace: driver reseated in " .. Name(h.ImInCar)); seat = nil
      elseif best and h and sec >= seatAt + 3 and sec - (U.enterAt or -99) >= 3 then U.enterAt = sec; U.passNew = true; Try("pass through", U.PassThrough, best); best:EnterToCar(); P(string.format("back behind the wheel of %s (%.0f m away)", Name(best), far / 100))
      elseif not best and sec - seatAt == 10 then P("travel trace: no " .. seat[2] .. " in this world to sit in yet") end
    elseif seat[1] == "R" then if riding or U.carFull then seat = nil; U.carFull = nil elseif best and h and sec >= seatAt + 4 then U.AskSeat(best) end else seat = nil end
    if seat then return end
  end
  seat = nil; if sec >= readyAt + 4 then Uncover() end
end
function H.F(w, from) local h, at = from.Pawn, anchor; if not ok(h) or not at then return end
  for _, o in ipairs(All("BP_Hero_C")) do if placed[Name(o)] and Name(o) ~= Name(h) then local l = o:K2_GetActorLocation(); if l.Z > -3000 and l.X ~= 0 then at = l end end end
  local to = { X = at.X + 200, Y = at.Y + 200, Z = at.Z + 150 }; U.Hold(h); h:K2_SetActorLocation(to, false, {}, true); from:ClientSetLocation(to, ZERO); P("woke up beside the others " .. V(to)) end
local function Faint() local s, ps = MyStats(); if not ps or not restored then return end
  local h = MyHero(); local deep = h and h:K2_GetActorLocation().Z < -20000
  local hp = ps.StatHealth; if (type(hp) == "number" and hp <= 4) or deep then ps.StatHealth = 50; for _, k in ipairs({ "StatHungry", "StatThirst", "StatSleep" }) do local v = ps[k]; if type(v) == "number" then ps[k] = math.max(v, 40) end end; P("fainted"); if h and not ok(h.ImInCar) and not riding then ToHost("F") end end end
local function Keep() -- host: the world goes into its save file, and a small note tells the gate who is here
  local dir = E("HANDS"); local names = {}
  for _, h in ipairs(All("BP_Hero_C")) do local ps = h.PlayerState; if ok(ps) and placed[Name(h)] then names[#names+1] = '"' .. (ps.PlayerNamePrivate:ToString():match("^[^|]*") or ""):gsub('[%c"\\]', "") .. '"' end end
  local sc = All("BP_SaveController_C")[1]
  if dir and savedOnce == U.gen and Exists(dir .. "/save.txt") then os.remove(dir .. "/save.txt"); lastSave = -999 end -- the owner stops his server: save now
  if sc and not serverTraveling and sec > readyAt + 4 and (savedOnce ~= U.gen or sec - lastSave > 180) and sec - moving > 20 then savedOnce = U.gen; lastSave = sec; local c = os.clock(); sc:SavingGame(); P(string.format("world saved in %.0f ms", (os.clock() - c) * 1000)) end
  if dir and sec % 3 == 0 then local s = Sky(); Note(dir .. "/status.json", string.format('{"ready":%s,"players":[%s],"hour":%d,"at":%d}', tostring(not serverTraveling and savedOnce == U.gen), table.concat(names, ","), s and s.CurrentHour or 0, os.time())) end
end
LoopAsync(100, function() if not crossing and not U.leaving then ExecuteInGameThread(function() if crossing or U.leaving then return end if not HOST then Try("cover", Cover) end; Try("tunnel", Tunnel) end) end return false end)
if not HOST then LoopAsync(200, function() if not crossing and not U.leaving and readyAt and sec > readyAt + 6 then ExecuteInGameThread(function() if not crossing and not U.leaving then Try("faint", Faint) end end) end return false end) end
-- the engine throws a car away together with a driver whose game closes: remember driven cars and put them back
local parkedVehicles = {}
U.goodSpot, U.groundTry, U.ghostCars = {}, {}, {}
function U.Ground(c) -- is there ground under this car on the server right now? nil when the check itself is not available
  local K = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"); if not ok(K) then return nil end
  local at = c:K2_GetActorLocation(); local hit = {}
  local g, r = pcall(function() return K:LineTraceSingle(c, { X = at.X, Y = at.Y, Z = at.Z + 200 }, { X = at.X, Y = at.Y, Z = at.Z - 3000 }, 0, false, {}, 0, hit, true, { R = 0, G = 0, B = 0, A = 0 }, { R = 0, G = 0, B = 0, A = 0 }, 0.0) end)
  if not g then return nil end
  return r == true
end
-- Headless server: the ground only exists where the world has loaded. A car with physics on over unloaded ground
-- falls forever (the CAR_Wagon_C in the validation runs). Cars keep physics off until the world is settled, a real
-- player is near, and a line trace finds ground under them; one that falls anyway goes back to its last place on
-- the ground instead of beside the server's hidden hero.
function U.Solid(c, on) -- a car with every part on it
  c:SetActorEnableCollision(on)
  for _, i in pairs(U.PartsOf(c)) do if i:GetActorEnableCollision() ~= on then i:SetActorEnableCollision(on) end end
end
local function ParkFarCars()
  if not SERVER then return end
  local authority = MyHero(); local me = ok(authority) and authority:GetAddress()
  local heroes = {}
  for _, h in ipairs(All("BP_Hero_C")) do if h:GetAddress() ~= me then heroes[#heroes+1] = h end end
  local settled = readyAt and sec >= readyAt + 10
  for _, c in ipairs(All("Pawn")) do
    if Name(c:GetClass()):find("^CAR_") then
      local id = c:GetAddress()
      local activelyDriven = false
      for _, d in pairs(driving) do if ok(d.car) and d.car:GetAddress() == id then activelyDriven = true; break end end
      local at = c:K2_GetActorLocation()
      local nearest = 1e30
      for _, h in ipairs(heroes) do
        local p = h:K2_GetActorLocation(); local dx, dy = at.X - p.X, at.Y - p.Y
        local d = math.sqrt(dx * dx + dy * dy); if d < nearest then nearest = d end
      end
      local vz = math.abs(c:GetVelocity().Z)
      local ghostOf = U.ghostCars[id]
      if ghostOf then
        local clear = true
        for _, o in ipairs(All("Pawn")) do if o:GetAddress() == ghostOf and Dist(o:K2_GetActorLocation(), at) < 900 then clear = false end end
        if clear then U.ghostCars[id] = nil; pcall(U.Solid, c, true); P("vehicle " .. Name(c) .. " has room again; collision back on") elseif U.ghostSec ~= sec and sec % 3 == 0 then U.ghostSec = sec; pcall(U.Solid, c, false) end
      elseif activelyDriven and parkedVehicles[id] then
        pcall(function() c:SetPhysics(true); c:ForceNetUpdate() end); parkedVehicles[id] = nil; P("woke driven vehicle " .. Name(c))
      elseif not activelyDriven then
        if at.Z < -5000 then
          local back = U.goodSpot[id]
          if not back and ok(authority) then local p = authority:K2_GetActorLocation(); back = { X = p.X + 900, Y = p.Y + 700, Z = p.Z + 100 } end
          if back then
            local q = c:K2_GetActorRotation()
            pcall(function() c:SetPhysics(false); c:TeleportVehicle({ X = back.X, Y = back.Y, Z = back.Z + 50 }, q); c:SetReplicates(true); c:SetReplicateMovement(true); c:ForceNetUpdate() end)
            parkedVehicles[id] = true; U.groundTry[id] = sec + 5
            P("recovered vehicle that fell through the unloaded world " .. Name(c) .. " to " .. V(back) .. (U.goodSpot[id] and " (its last place on the ground)" or " (beside the server hero)"))
          end
        else
          -- only a car standing still is on the ground; a falling one passes -3000 on its way down
          if (parkedVehicles[id] or nearest < 5000) and at.Z > -3000 and vz < 30 then U.goodSpot[id] = { X = at.X, Y = at.Y, Z = at.Z } end
          if not settled or nearest > 15000 then
            if not parkedVehicles[id] then pcall(function() c:SetPhysics(false) end); parkedVehicles[id] = true; P("parked vehicle " .. Name(c) .. (settled and " (no player near)" or " (world still loading)")) end
          elseif parkedVehicles[id] and sec >= (U.groundTry[id] or 0) then
            local ground = U.Ground(c)
            if ground == false then U.groundTry[id] = sec + 2; if not U.groundTry[id .. "said"] then U.groundTry[id .. "said"] = true; P("vehicle " .. Name(c) .. " stays parked: no ground under it on the server yet") end
            else
              pcall(function() c:SetPhysics(true); c:ForceNetUpdate() end); parkedVehicles[id] = nil; U.groundTry[id .. "said"] = nil
              P("woke nearby vehicle " .. Name(c) .. (ground and " (ground found)" or " (ground check not available)"))
            end
          end
        end
      end
      if activelyDriven and at.Z > -3000 and vz < 30 then U.goodSpot[id] = { X = at.X, Y = at.Y, Z = at.Z } end
    end
  end
end
if SERVER then LoopAsync(100, function() if not serverTraveling and not U.leaving then ExecuteInGameThread(function() if not serverTraveling and not U.leaving then Try("parkcars", ParkFarCars) end end) end; return false end) end
local function KeepCars()
  if sec - moving < 60 then return end
  for id, d in pairs(driving) do local c = d.car
    if ok(c) and not c.bActorIsBeingDestroyed then
      local k = Name(c); local rec = records[k] or { class = c:GetClass(), items = {} }; records[k] = rec; rec.at, rec.yaw = c:K2_GetActorLocation(), c:K2_GetActorRotation().Yaw; rec.car = c; rec.by = id
      if sec % 3 == 0 or not rec.full then rec.full = true; CaptureCarParts(c, rec) end
    end end
  for k, rec in pairs(records) do
    if not ok(rec.car) or rec.car.bActorIsBeingDestroyed then
      if trip and trip.record == rec then rec.car = nil; driving[rec.by] = nil
      else
        records[k] = nil; driving[rec.by] = nil
        local c = World():SpawnActor(rec.class, { X = rec.at.X, Y = rec.at.Y, Z = rec.at.Z + 40 }, { Pitch = 0, Yaw = rec.yaw, Roll = 0 }); local n = 0
        if ok(c) then for s, i in pairs(rec.items) do if not s:find("/") and ok(i) and not i.bActorIsBeingDestroyed then i.NowAttachedToSocket = FName("None"); i:AttachItem(c, c.VehicleMesh, FName(s)); n = n + 1 end end; local tank = CarTank(c); if tank and rec.fuel then tank.Fuel = rec.fuel end end
        for who, x in pairs(rides) do if ok(c) and not (ok(x[2]) and not x[2].bActorIsBeingDestroyed) then rides[who] = nil; if ok(x[1]) then Stand(x[1], c, x[3]) end end end
        P("car of a lost driver is back: " .. k .. " parts " .. n)
      end
    elseif not driving[rec.by] and not (trip and trip.record == rec) then records[k] = nil end
  end
end
local function RestoreTripParts(car, rec)
  if not ok(car) or not rec then return end
  local restoredParts, ready = 0, 0
  rec.partMissLogged = rec.partMissLogged or {}
  local have, order = U.PartsOf(car), {}
  for socket in pairs(rec.partSpecs or {}) do order[#order+1] = socket end
  table.sort(order) -- a wheel comes before its own tire
  for _, path in ipairs(order) do
    local spec, socket = rec.partSpecs[path], path
    local attachedItem = have[path]
    local on, mesh = car, car.VehicleMesh
    local below, last = path:match("^(.*)/([^/]+)$")
    if below then on, socket = have[below], last; mesh = ok(on) and (ok(on.StaticMesh) and on.StaticMesh or on.RootComponent) or nil end
    if not attachedItem and ok(on) and ok(mesh) then
      local cls = spec.path and U.ClassOf(spec.path)
      if not ok(cls) and spec.path then local package = spec.path:match("^[^.]+"); if package then pcall(function() LoadAsset(package) end); cls = StaticFindObject(spec.path) end end
      if ok(cls) then
        local at = mesh:GetSocketLocation(FName(socket))
        local item = World():SpawnActor(cls, at, car:K2_GetActorRotation())
        if ok(item) then
          item.NowAttachedToSocket = FName("None"); item:AttachItem(on, mesh, FName(socket))
          if U.PartPath(item, car) == path then attachedItem = item; have[path] = item; restoredParts = restoredParts + 1 end
        end
      end
    end
    if attachedItem then
      ready = ready + 1
      for n, value in ipairs(spec.values or {}) do local field = VALUES[n]; Try("trip part value", function() attachedItem:SetParameterCurrent(field, value, false, 0) end) end
    elseif not rec.partMissLogged[path] then
      rec.partMissLogged[path] = true
      P("traveling part pending " .. path .. " " .. tostring(spec.path or "invalid class"))
    end
  end
  local tank = CarTank(car); if tank and rec.fuel then tank.Fuel = rec.fuel end
  if ready == (rec.partCount or 0) and rec.partsRestoredFor ~= car:GetAddress() then
    rec.partsRestoredFor = car:GetAddress(); P("traveling car parts restored " .. ready .. "/" .. tostring(rec.partCount or 0))
  elseif rec.partsRestoredFor ~= car:GetAddress() and not rec.partRestoreLogged then
    rec.partRestoreLogged = true; P("traveling car parts pending " .. ready .. "/" .. tostring(rec.partCount or 0))
  end
end
local function AnnounceTripSeats(car)
  if not (trip and trip.who and trip.car and ok(car)) then return end
  local id = car:GetAddress()
  if trip.seatsAnnouncedFor == id then return end
  trip.seatsAnnouncedFor = id; U.tripTell = { car, sec + 90 }
  for _, pc in ipairs(All("PlayerController")) do
    if not pc:IsLocalPlayerController() and ok(pc.PlayerState) then
      local n = pc.PlayerState.PlayerNamePrivate:ToString():match("^[^|]*")
      local role = trip.who[n]
      if role then pc:ClientMessage("~K|" .. role .. "|" .. trip.car, FName("UTN"), 0.0) end
    end
  end
end
function U.TellTripCar() -- server, once a second: where the car that made the trip stands now
  local t = U.tripTell; if not t then return end
  if sec > t[2] or not ok(t[1]) or t[1].bActorIsBeingDestroyed then U.tripTell = nil; return end
  local at = Pos(t[1]:K2_GetActorLocation()); for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() then pc:ClientMessage("~M|" .. at, FName("UTN"), 0.0) end end
end
function H.M(w) if not HOST then U.tripAt, U.tripSec = UnPos(w[1]), sec end end
local function RestoreTripCar()
  if not (HOST and trip and trip.classPath and readyAt and U.gen ~= trip.sourceGen and sec >= readyAt + 6) then return end
  local found
  if ok(trip.vehicle) and trip.vehicleGen == U.gen then found = trip.vehicle
  else found = Nearest(All("Pawn"), trip.car, trip.exitAt or trip.at or anchor or { X = 0, Y = 0, Z = 0 }, 1e9) end -- with two of a class: the one at the tunnel exit
  if not found then
    if sec < (trip.restoreAt or 0) then return end
    trip.restoreAt = sec + 5
    local h = MyHero(); local base = ok(h) and h:K2_GetActorLocation() or trip.at
    if not base then return end
    local at = { X = base.X + 350, Y = base.Y + 250, Z = base.Z + 120 }
    if not trip.carsLogged then trip.carsLogged = true; local here = {}; for _, x in ipairs(All("Pawn")) do if Name(x:GetClass()):find("^CAR_") then here[#here+1] = Name(x:GetClass()) end end; P("travel trace: expected " .. trip.car .. " in the destination; cars here: " .. (#here > 0 and table.concat(here, ", ") or "none")) end
    local cls = U.ClassOf(trip.classPath); if not cls then P("could not load the class of the traveling car " .. tostring(trip.classPath)); return end
    local c = World():SpawnActor(cls, at, { Pitch = 0, Yaw = trip.yaw or 90, Roll = 0 })
    if not ok(c) then P("could not recreate traveling car " .. trip.car); return end
    found = c
    pcall(function() c:SetOwner(nil); c:SetPhysics(false); c.Founded = true; c:SetReplicates(true); c:SetReplicateMovement(true); c.ReplicateMovement = true; c:SetShouldSyncWithServer(true); c.NetUpdateFrequency = 60; c:FlushNetDormancy(); c:ForceNetUpdate() end)
    P("recreated traveling car " .. Name(c) .. " at " .. V(c:K2_GetActorLocation()))
  end
  trip.vehicle, trip.vehicleGen = found, U.gen
  if trip.record then trip.record.car = found; records[Name(found)] = trip.record end
  if not found.bActorIsBeingDestroyed then
    pcall(function() found:SetOwner(nil); found.Founded = true end)
    if not trip.record or trip.record.partsRestoredFor ~= found:GetAddress() then RestoreTripParts(found, trip.record) end
    RestoreTripDoors(found)
  end
  if not trip.spread then
    -- The game can bring more than one found car to the same exit spot. Build 5 teleported the others away and one
    -- landed inside the scenery and was thrown 100 m into the air. Now they stay where the game put them, frozen and
    -- without collision, until the trip car has driven clear; then they get their collision back.
    trip.spread = true; local at = found:K2_GetActorLocation()
    for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") and c:GetAddress() ~= found:GetAddress() and Dist(c:K2_GetActorLocation(), at) < 700 then
      Try("ghost car", function() c:SetPhysics(false); U.Solid(c, false); c:ForceNetUpdate() end)
      U.ghostCars[c:GetAddress()] = found:GetAddress(); parkedVehicles[c:GetAddress()] = true
      P("travel trace: " .. Name(c) .. " arrived on top of the trip car; frozen without collision until the trip car drives clear")
    end end
  end
  AnnounceTripSeats(found)
end
-- ---------- spare cars: in this mod a car seats its driver and one passenger, so a group needs a car for every two
-- players. The server makes copies of the best car near the start (same class, every part, full tank) until there is
-- one for every two players. UTSNET_SPARE_CARS = most copies per world (0 = off), UTSNET_SPARE_CAR_CLASS = another
-- class path to copy instead, UTSNET_SPARE_FUEL = fuel in a copy's tank.
U.SPARE_MAX, U.SPARE_CLASS, U.SPARE_FUEL = tonumber(E("SPARE_CARS", "0")) or 0, E("SPARE_CAR_CLASS"), tonumber(E("SPARE_FUEL", "36800")) or 36800
U.spareRecs, U.spareMade = {}, 0
U.SPARE_MIN_PARTS = tonumber(E("SPARE_MIN_PARTS", "4")) or 4
function U.GroundAt(ref, at, up, down) -- ground height under a point, or nil (the trace runs from up above to down below)
  local K = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"); if not ok(K) then return nil end
  local hit = {}
  local g, r = pcall(function() return K:LineTraceSingle(ref, { X = at.X, Y = at.Y, Z = at.Z + (up or 1500) }, { X = at.X, Y = at.Y, Z = at.Z - (down or 4000) }, 0, false, {}, 0, hit, true, { R = 0, G = 0, B = 0, A = 0 }, { R = 0, G = 0, B = 0, A = 0 }, 0.0) end)
  if not (g and r == true) then return nil end
  local l = hit.Location or hit.ImpactPoint; return l and tonumber(l.Z) or nil
end
function U.Spares()
  if not SERVER or U.SPARE_MAX <= 0 or not anchor or not readyAt or sec < readyAt + 15 or sec < (U.spareNext or 0) then return end
  U.spareNext = sec + 10
  for addr, rec in pairs(U.spareRecs) do -- finish fitting the copies made earlier
    local car; for _, c in ipairs(All("Pawn")) do if c:GetAddress() == addr then car = c end end
    if not car then U.spareRecs[addr] = nil elseif rec.partsRestoredFor ~= addr then RestoreTripParts(car, rec) else U.spareRecs[addr] = nil end
  end
  local players = 0; for _, pc in ipairs(All("PlayerController")) do if not pc:IsLocalPlayerController() then players = players + 1 end end
  if players < 3 then return end -- two players fit in one car
  local counts, cars, all = {}, {}, {}
  for _, i in ipairs(Items()) do local c = i:GetAttachParentActor(); if ok(c) and Socket(i) and Name(c:GetClass()):find("^CAR_") then counts[c:GetAddress()] = (counts[c:GetAddress()] or 0) + 1 end end
  for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") then all[#all+1] = c; if Dist(c:K2_GetActorLocation(), anchor) < 30000 then cars[#cars+1] = c end end end
  -- the car to copy: the most fitted car in the whole world (of the class asked for, if one is set), never a bare
  -- one; the copies are parked near the start, beside the car closest to it
  local source, best = nil, -1
  for _, c in ipairs(all) do local n = counts[c:GetAddress()] or 0; if (not U.SPARE_CLASS or U.PathOf(c:GetClass()) == U.SPARE_CLASS) and n > best then source, best = c, n end end
  local cls = (source and U.ClassOf(U.PathOf(source:GetClass()))) or (U.SPARE_CLASS and U.ClassOf(U.SPARE_CLASS))
  if not cls then if not U.spareSaid then U.spareSaid = true; P("spare cars: no car to copy in this world") end return end
  local template, near = nil, 1e30
  for _, c in ipairs(cars) do local d = Dist(c:K2_GetActorLocation(), anchor); if d < near then template, near = c, d end end
  local rec = {}; if source then CaptureCarParts(source, rec) end
  local tr = trip and trip.record
  if tr and tr.classPath and U.PathOf(cls) == tr.classPath and (tr.partCount or 0) > (rec.partCount or 0) then
    rec = { partSpecs = {}, fuel = tr.fuel, partCount = tr.partCount }; for k, v in pairs(tr.partSpecs or {}) do rec.partSpecs[k] = { path = v.path, values = v.values } end
  end
  rec.partCount = rec.partCount or 0
  if rec.partCount < U.SPARE_MIN_PARTS then
    if sec > readyAt + 180 then if not U.spareSaid then U.spareSaid = true; P(string.format("spare cars: no %s with %d or more parts to copy in this world, so no copies (best has %d)", Name(cls), U.SPARE_MIN_PARTS, rec.partCount)) end
    elseif not U.spareWait then U.spareWait = true; P(string.format("spare cars: waiting for a fitted %s to copy (best has %d parts)", Name(cls), rec.partCount)) end
    return
  end
  local usable = 0; for _, c in ipairs(cars) do if (counts[c:GetAddress()] or 0) >= U.SPARE_MIN_PARTS then usable = usable + 1 end end
  local need = math.ceil(players / 2)
  if usable >= need or U.spareMade >= U.SPARE_MAX then return end
  rec.items = {}; rec.fuel = math.max(rec.fuel or 0, U.SPARE_FUEL)
  for _, spec in pairs(rec.partSpecs or {}) do spec.class = nil end
  -- park the copy on open ground beside the start car: try spots behind, beside and in front of it, and only take
  -- one whose ground is close to the start car's own height (a high hit is a roof, rock or wall, not road)
  local ref = template or (MyHero())
  local base = template and template:K2_GetActorLocation() or anchor
  local fwd = template and template:GetActorForwardVector() or { X = 1, Y = 0, Z = 0 }
  local side = { X = -fwd.Y, Y = fwd.X }
  local yaw = template and template:K2_GetActorRotation().Yaw or 0
  -- Spots on the road ahead of and behind the start car first, then beside it. The trace starts only 2 m above
  -- the car, below a tunnel roof or a bridge (in build 7 a trace from 15 m up hit the tunnel roof at the exit
  -- every time), and the ground it finds must be near the car's own height. Each spot keeps 4.5 m from every car.
  local tries = {}
  for n = 1, 6 do tries[#tries+1] = { 900 * n, 0 }; tries[#tries+1] = { -900 * n, 0 } end
  for n = 1, 3 do tries[#tries+1] = { 900 * n, 450 }; tries[#tries+1] = { 900 * n, -450 }; tries[#tries+1] = { -900 * n, 450 }; tries[#tries+1] = { -900 * n, -450 } end
  local at, how, seenZ = nil, nil, {}
  for _, t in ipairs(tries) do
    local p = { X = base.X + fwd.X * t[1] + side.X * t[2], Y = base.Y + fwd.Y * t[1] + side.Y * t[2], Z = base.Z }
    local clear = true; for _, c in ipairs(all) do local l = c:K2_GetActorLocation(); if math.sqrt((l.X - p.X)^2 + (l.Y - p.Y)^2) < 450 then clear = false; break end end
    local g = clear and U.GroundAt(ref, p, 200, 1500)
    if #seenZ < 8 then seenZ[#seenZ+1] = clear and (g and string.format("%.0f", g) or "none") or "car" end
    if g and g > base.Z - 500 and g < base.Z + 150 then p.Z = g + 120; at, how = p, string.format("ground %.0f, %.0f m %s", g, math.abs(t[1]) / 100, t[1] > 0 and "ahead" or "behind"); break end
  end
  if not at then
    if not U.spareSpotSaid then U.spareSpotSaid = true; P(string.format("spare cars: no open ground found beside %s at %s; trying again later (ground found: %s)", template and Name(template) or "the start", V(base), table.concat(seenZ, " "))) end
    U.spareNext = sec + 30; return
  end
  local c = World():SpawnActor(cls, at, { Pitch = 0, Yaw = yaw, Roll = 0 })
  if not ok(c) then P("spare cars: could not make " .. Name(cls) .. " at " .. V(at)); U.spareNext = sec + 60; return end
  U.spareMade = U.spareMade + 1
  pcall(function() c:SetPhysics(false); c.Founded = true; c:SetReplicates(true); c:SetReplicateMovement(true); c.ReplicateMovement = true; c:SetShouldSyncWithServer(true); c:ForceNetUpdate() end)
  parkedVehicles[c:GetAddress()] = true
  U.spareRecs[c:GetAddress()] = rec; RestoreTripParts(c, rec)
  P(string.format("spare cars: made %s at %s (%s, start car at Z %.0f) for %d players (%d usable before), copying %d parts from %s, fuel %.0f", Name(c), V(at), how, base.Z, players, usable, rec.partCount, source and Name(source) or "the trip car", rec.fuel))
end
local function LostRide() if riding and ok(riding) then local h = MyHero(); if h and ok(h.ImInCar) then riding = nil; ToHost("L", "D"); P("I took the wheel") end end; if riding and (not ok(riding) or riding.bActorIsBeingDestroyed) then riding = nil; local h = MyHero(); if h then h:K2_DetachFromActor(1, 1, 1); h:SetActorEnableCollision(true); h.CharacterMovement:SetMovementMode(WALK, 0) end; P("my ride is gone") end end
local capacityWorld
local function Capacity()
  if not SERVER or capacityWorld == U.gen then return end
  local n, applied = MAX_PLAYERS + 1, false
  for _, gm in ipairs(All("GameModeBase")) do
    local session = gm.GameSession
    if ok(session) then applied = pcall(function() session.MaxPlayers = n end) or applied end
    if gm.MaxPlayers ~= nil then applied = pcall(function() gm.MaxPlayers = n end) or applied end
  end
  capacityWorld = U.gen
  P("server capacity " .. MAX_PLAYERS .. " remote players; game session limit " .. tostring(applied and n or "not exposed"))
end
-- ---------- cars a player spawns with a mod (the car menu on N): a car spawned on a player's own game exists only
-- there. The client sends its class, place, fuel and parts to the server, removes its own copy, and the server
-- spawns the same car, which every player sees and the world saves. Only cars that appear on this client as its
-- own (role 3, not from the server) within 2 minutes of pressing N and within 30 m of the player are sent.
-- UTSNET_SHARE_SPAWNS=0 turns it off. The server needs the same mod paks (launcher\sync-mods.ps1).
U.SHARE = E("SHARE_SPAWNS", "1") ~= "0"
U.localCars, U.sharedRecs, U.sharedBy, U.shareN = {}, {}, {}, 0
if not HOST and U.SHARE and RegisterKeyBind and Key and Key.N then RegisterKeyBind(Key.N, function() U.menuAt = sec end) end
-- ---------- cars somebody else drives: the car system of the game shows them in three uneven steps, 20 times a second (24 cm, 0, 7, 24, ...). Whoever rides
-- along or stands beside the road sees that as shaking. So here the car follows the server's place with a speed of its own, a little every frame.
U.glide = {} -- car address -> { states from the server, clock }. The server sends place, turn and speed with the time they were measured, 20 times a second
U.GLIDE_BEHIND = 0.11 -- shown this much late, so that there is nearly always a next place to move towards
function U.StopGlide(id, c) local g = U.glide[id]; if g and g.on then g.on = false; if c and ok(c) then c:SetShouldSyncWithServer(true) end end end
local function Turn(x, y) return (y - x + 180) % 360 - 180 end
function U.CarState(c, s) -- the message arrived
  if not ok(c) or c.Role ~= 1 then return end
  local id, now, t = c:GetAddress(), Lib():GetRealTimeSeconds(c), s.Timestamp; local p, r, v = s.Position, s.Rotation, s.Velocity
  local g = U.glide[id]; if not g then g = { q = {} }; U.glide[id] = g end; local q = g.q; local last = q[#q]
  if last and (t <= last.t or t - last.t > 1 or math.abs(p.X - last[1]) + math.abs(p.Y - last[2]) + math.abs(p.Z - last[3]) > 1500 + 400 * (t - last.t) * 40) then if t <= last.t and last.t - t < 1 then return end; g.q, g.off = {}, nil; q = g.q end -- late, a new driver, or put somewhere else
  q[#q+1] = { p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z, t = t }; if #q > 12 then table.remove(q, 1) end
  local off = now - t; if not g.off then g.off = off else g.off = g.off + (off - g.off) * (off < g.off and 0.12 or 0.015) end -- how far his clock is from mine, with the usual travel time in it
  g.heard = now
end
function U.Glide()
  if not next(U.glide) then return end
  local me = MyHero(); if not me then return end
  local now = Lib():GetRealTimeSeconds(me); if now <= (U.glideAt or 0) and now > (U.glideAt or 0) - 5 then return end; U.glideAt = now
  local mineCar = ok(me.ImInCar) and me.ImInCar:GetAddress(); local seen = {}
  for _, c in ipairs(All("Pawn")) do local id = c:GetAddress(); local g = U.glide[id]; if g then seen[id] = true; local q = g.q
    if c.Role ~= 1 or id == mineCar or not ok(c.VehicleMesh) or c.VehicleMesh:IsSimulatingPhysics(FName("None")) or now - (g.heard or 0) > 0.6 then U.StopGlide(id, c); if now - (g.heard or 0) > 0.6 then U.glide[id] = nil end
    elseif #q >= (g.on and 2 or 3) then
      local t = now - g.off - U.GLIDE_BEHIND; while #q > 2 and q[2].t <= t do table.remove(q, 1) end
      local a, b = q[1], q[2]; local h = b.t - a.t; local k = (t - a.t) / h; local o = {}
      if k <= 1 then k = math.max(0, k); local k2, k3 = k * k, k * k * k -- a curve through both places with the right speed at both ends
        for n = 1, 3 do o[n] = (2 * k3 - 3 * k2 + 1) * a[n] + (k3 - 2 * k2 + k) * h * a[n + 6] + (3 * k2 - 2 * k3) * b[n] + (k3 - k2) * h * b[n + 6] end
        for n = 4, 6 do o[n] = a[n] + Turn(a[n], b[n]) * k end
      else local more = math.min(t - b.t, 0.2); for n = 1, 3 do o[n] = b[n] + b[n + 6] * more end; for n = 4, 6 do o[n] = b[n] + Turn(a[n], b[n]) / h * math.min(more, 0.1) end end -- the next message is late: go on at the same speed
      if not g.on then g.on = true; local p, r = c:K2_GetActorLocation(), c:K2_GetActorRotation(); local w = { p.X - o[1], p.Y - o[2], p.Z - o[3], Turn(o[4], r.Pitch), Turn(o[5], r.Yaw), Turn(o[6], r.Roll) }; if math.abs(w[1]) + math.abs(w[2]) + math.abs(w[3]) < 800 then g.from, g.fromAt = w, now end -- ease over from where the game had it
        c:SetShouldSyncWithServer(false); if not U.glideSaid then U.glideSaid = true; P("cars of others glide " .. Name(c)) end end
      if g.from then local e = (now - g.fromAt) / 0.35; if e >= 1 then g.from = nil else local m = 1 - e * e * (3 - 2 * e); for n = 1, 6 do o[n] = o[n] + g.from[n] * m end end end
      local l = g.put; local moved = not l; if l then for n = 1, 6 do if math.abs(o[n] - l[n]) > 0.03 then moved = true end end end
      if moved or now - (g.putAt or 0) > 1 then g.put, g.putAt = o, now; c:K2_SetActorLocationAndRotation({ X = o[1], Y = o[2], Z = o[3] }, { Pitch = o[4], Yaw = o[5], Roll = o[6] }, false, {}, true) end
    else g.put = nil end end end
  for id in pairs(U.glide) do if not seen[id] then U.glide[id] = nil end end
end
if not HOST then Try("car state hook", function() RegisterHook("/Script/VehicleSystemPlugin.VehicleSystemBase:Client_ReceiveNetState", function(self, s) if U.leaving or crossing or not readyAt then return end; Try("car state", function() U.CarState(self:get(), s:get()) end) end) end) end
if not HOST then LoopAsync(4, function() ExecuteInGameThread(function() if readyAt and sec > readyAt + 3 and not crossing and not U.leaving then Try("glide", function() U.Glide() end) end end) return false end) end
-- Parts and wheels that are put on my car while it is already free to move give it a push, and it could land on its roof. For the first seconds after
-- a tunnel, and just after a part went on, a jump in speed that no engine can make is taken back. Driving, braking and landing go on as usual
function U.Steady()
  local me = MyHero(); local c = me and me.ImInCar; if not ok(c) or not ok(c.VehicleMesh) then U.steady = nil return end
  local id = c:GetAddress(); local on = sec - readyAt < 25 or sec - (U.fitAt[id] or -99) <= 2; if not on then U.steady = nil return end
  local m, now, none = c.VehicleMesh, Lib():GetRealTimeSeconds(c), FName("None"); local was = U.steady; if was and was.t == now then return end
  if not m:IsSimulatingPhysics(none) then U.steady = nil return end
  if sec - readyAt < 25 and (not was or was.id ~= id) then Try("soft riders", U.SoftRiders); was = { t = now - 0.02, id = id, X = 0, Y = 0, Z = 0, x = 0, y = 0, z = 0 } end -- a car that just came out of the tunnel stands still
  local v, w = m:GetPhysicsLinearVelocity(none), m:GetPhysicsAngularVelocityInDegrees(none); local n = { t = now, id = id, X = v.X, Y = v.Y, Z = v.Z, x = w.X, y = w.Y, z = w.Z }
  if was and was.id == id and now - was.t < 0.3 then
    local dt = now - was.t; local most, spin = 60 + 2500 * dt, 30 + 700 * dt; local fix = false
    local speed, before = math.sqrt(n.X ^ 2 + n.Y ^ 2), math.sqrt(was.X ^ 2 + was.Y ^ 2)
    if math.sqrt((n.X - was.X) ^ 2 + (n.Y - was.Y) ^ 2) > most and speed > before then n.X, n.Y, fix = was.X, was.Y, true end
    if n.Z > math.max(was.Z, 0) + most then n.Z, fix = math.max(was.Z, 0), true end
    if math.sqrt((n.x - was.x) ^ 2 + (n.y - was.y) ^ 2 + (n.z - was.z) ^ 2) > spin and n.x ^ 2 + n.y ^ 2 + n.z ^ 2 > was.x ^ 2 + was.y ^ 2 + was.z ^ 2 then n.x, n.y, n.z, fix = was.x / 2, was.y / 2, was.z / 2, true end
    if fix then m:SetPhysicsLinearVelocity({ X = n.X, Y = n.Y, Z = n.Z }, false, none); m:SetPhysicsAngularVelocityInDegrees({ X = n.x, Y = n.y, Z = n.z }, false, none)
      if (U.steadyN or 0) < 12 then U.steadyN = (U.steadyN or 0) + 1; P(string.format("held my car: a push of %.0f, spin %.0f", math.sqrt((v.X - was.X) ^ 2 + (v.Y - was.Y) ^ 2 + (v.Z - was.Z) ^ 2), math.sqrt(w.X ^ 2 + w.Y ^ 2 + w.Z ^ 2))) end end
  end
  U.steady = n
end
if not HOST then LoopAsync(4, function() ExecuteInGameThread(function() if readyAt and not crossing and not U.leaving then Try("steady", U.Steady) end end) return false end) end
-- ---------- trailers. The game's own hitch does the pulling and tells the server about it, but only where the trailer has physics: that is in the
-- game of the driver and on the server. Everybody else sees the trailer hang on the hitch of the car, which already moves smoothly there
U.towState, U.towMine, U.trailerSpot, U.trailerParked = {}, nil, {}, {}
function U.TowCar(t) -- the car this trailer hangs on
  local h = t.Trailer_Hitch; if not ok(h) then return nil end
  local o = {}; h:GetIsHitched(o); if not o.isHitched then return nil end
  local w = h.TowHitch; local c = ok(w) and w:GetOwner(); return ok(c) and not c.bActorIsBeingDestroyed and c:GetAddress() ~= t:GetAddress() and c or nil end
function U.TrailerPhysics(t, on)
  local m, none = t.VehicleMesh, FName("None"); if not ok(m) or m:IsSimulatingPhysics(none) == on then return false end
  t:SetPhysics(on); if m:IsSimulatingPhysics(none) ~= on then m:SetSimulatePhysics(on) end; if on then m:WakeAllRigidBodies() end; return true end
function H.D(w, from) -- server: a player on foot hitched a trailer to a car, or took it off
  if not HOST or not ok(from) or not ok(from.Pawn) then return end
  local at, on, car = UnPos(w[1]), w[2] == "1", UnPos(w[3]); if not at then U.Refuse(from, "bad ~D"); return end
  local here = from.Pawn:K2_GetActorLocation(); if Dist(here, at) > 3000 then U.Refuse(from, "~D too far"); return end
  local t, far = nil, 800; for _, x in ipairs(All("Vehicle_Demo_TrailerBase_C")) do local d = Dist(x:K2_GetActorLocation(), at); if d < far then t, far = x, d end end
  if not t then return end; local now = U.TowCar(t)
  if not on then if now then t.Trailer_Hitch:Unhitch(); P("trailer taken off " .. Name(now)) end return end
  if now or not car then return end
  local c, near = nil, 800; for _, x in ipairs(All("Pawn")) do if Name(x:GetClass()):find("^CAR_") and ok(x.Vehicle_Hitch) then local d = Dist(x:K2_GetActorLocation(), car); if d < near then c, near = x, d end end end
  if c and Dist(c.Vehicle_Hitch:K2_GetComponentLocation(), t.Trailer_Hitch:K2_GetComponentLocation()) < 600 then U.TrailerPhysics(t, true); c:HitchTrailer(t, c); if not U.TowCar(t) then c.Vehicle_Hitch:Hitch(t.Trailer_Hitch, 0.0) end; P("trailer hitched to " .. Name(c) .. " " .. tostring(U.TowCar(t) ~= nil)) end
end
function U.TowTold(t) -- client: my game hitched it or took it off. From a driver the server hears that by itself, from somebody on foot it does not
  local id, c, im = t:GetAddress(), U.TowCar(t), t.ImHitched == true; local was = U.towState[id]; local on = c ~= nil; if was and was.on ~= on and im ~= on then t.ImHitched = on; im = on; U.towState[id] = { on = on, im = im }; return c end; U.towState[id] = { on = on, im = im }
  if was and (was.on ~= on or was.im ~= im) then local want = on; if was.im ~= im then want = im end
    local to = c; if want and not to then local far = 700; for _, x in ipairs(All("Pawn")) do if Name(x:GetClass()):find("^CAR_") and ok(x.Vehicle_Hitch) then local d = Dist(x.Vehicle_Hitch:K2_GetComponentLocation(), t.Trailer_Hitch:K2_GetComponentLocation()); if d < far then to, far = x, d end end end end
    if want == on and was.on == on then return c end
    U.ToHost("D", Pos(t:K2_GetActorLocation()), want and "1" or "0", want and to and Pos(to:K2_GetActorLocation()) or ""); P("trailer " .. (want and "hitched to " .. (to and Name(to) or "?") or "taken off")) end
  return c end
function U.TowTick() -- client, 10 times a second
  local me = MyHero(); local car = me and ok(me.ImInCar) and me.ImInCar; local mine
  for _, t in ipairs(All("Vehicle_Demo_TrailerBase_C")) do if t.Role == 1 then
    local c = U.TowTold(t); local id = t:GetAddress()
    if c and car and c:GetAddress() == car:GetAddress() and car.VehicleMesh:IsSimulatingPhysics(FName("None")) then mine = id
      if U.towMine ~= id then U.towMine = id; P("my car pulls " .. Name(t)) end; if t.bReplicateMovement then t.bReplicateMovement = false end; U.TrailerPhysics(t, true)
    else -- it also gets its physics while I back up to it: the hitch closes the last bit
      if U.towMine == id then P("my car no longer pulls " .. Name(t)) end
      if not t.bReplicateMovement then t.bReplicateMovement = true end; U.TrailerPhysics(t, false) end end end
  U.towMine = mine end
function U.ParkTrailers() -- server: without a player near there is no ground under them, and they fell through the world for ever
  local heroes, me = {}, MyHero(); for _, h in ipairs(All("BP_Hero_C")) do if not me or h:GetAddress() ~= me:GetAddress() then heroes[#heroes+1] = h:K2_GetActorLocation() end end
  local settled = readyAt and sec >= readyAt + 10
  for _, t in ipairs(All("Vehicle_Demo_TrailerBase_C")) do local id, l = t:GetAddress(), t:K2_GetActorLocation(); local c = U.TowCar(t); if (t.ImHitched == true) ~= (c ~= nil) then t.ImHitched = c ~= nil end
    local near = false; for _, h in ipairs(heroes) do if math.abs(h.X - l.X) < 8000 and math.abs(h.Y - l.Y) < 8000 then near = true end end
    if l.Z < -3000 then local to = U.trailerSpot[id] or anchor and { X = anchor.X + 900, Y = anchor.Y - 900, Z = anchor.Z + 60 }
      if to then U.TrailerPhysics(t, false); if c then t.Trailer_Hitch:Unhitch() end; t:K2_SetActorLocationAndRotation({ X = to.X, Y = to.Y, Z = to.Z + 40 }, { Pitch = 0, Yaw = t:K2_GetActorRotation().Yaw, Roll = 0 }, false, {}, true); P("trailer that fell through the world is back at " .. V(to)) end
    elseif c then if c.VehicleMesh:IsSimulatingPhysics(FName("None")) then U.TrailerPhysics(t, true) else U.TrailerPhysics(t, false) end; U.trailerSpot[id] = { X = l.X, Y = l.Y, Z = l.Z }
    elseif settled and near then if not t.VehicleMesh:IsSimulatingPhysics(FName("None")) then if U.Ground(t) ~= false then U.TrailerPhysics(t, true) end elseif math.abs(t:GetVelocity().Z) < 30 then U.trailerSpot[id] = { X = l.X, Y = l.Y, Z = l.Z } end
    else U.TrailerPhysics(t, false) end end
end
if SERVER then LoopAsync(200, function() if not serverTraveling and not U.leaving then ExecuteInGameThread(function() if not serverTraveling and not U.leaving and readyAt then Try("park trailers", U.ParkTrailers) end end) end return false end)
elseif not HOST then LoopAsync(100, function() if readyAt and not crossing and not U.leaving then ExecuteInGameThread(function() if readyAt and not crossing and not U.leaving and sec > readyAt + 3 then Try("tow", U.TowTick) end end) end return false end) end
U.towTurn = {}
function U.HangTrailer(t, c, dt) -- behind a car that somebody else drives: on its hitch, dragged along like a real one, and gently turned to what the server has
  local id, h, th = t:GetAddress(), c.Vehicle_Hitch:K2_GetComponentLocation(), t.Trailer_Hitch.RelativeLocation
  local s, r = t.ReplicatedMovement.Rotation, t:K2_GetActorRotation(); local g = U.towTurn[id]
  if not g or g.car ~= c:GetAddress() then g = { car = c:GetAddress(), yaw = r.Yaw, pitch = r.Pitch, roll = r.Roll }; U.towTurn[id] = g end
  local L = 220; local a = math.rad(g.yaw)
  if g.x and Dist(h, { X = g.x, Y = g.y, Z = h.Z }) < 500 then local x, y = g.x - math.cos(a) * L, g.y - math.sin(a) * L; g.yaw = math.deg(math.atan(h.Y - y, h.X - x)) end
  g.x, g.y = h.X, h.Y
  local k = 1 - math.exp(-dt / 0.35); g.yaw = g.yaw + Turn(g.yaw, s.Yaw) * k; g.pitch = g.pitch + Turn(g.pitch, s.Pitch) * k; g.roll = g.roll + Turn(g.roll, s.Roll) * k
  local rot = { Pitch = g.pitch, Yaw = g.yaw, Roll = g.roll }; local up = StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):GetUpVector(rot)
  local to = { X = h.X - up.X * th.Z, Y = h.Y - up.Y * th.Z, Z = h.Z - up.Z * th.Z }
  local l = t:K2_GetActorLocation(); if Dist(l, to) > 0.05 or math.abs(Turn(r.Yaw, g.yaw)) + math.abs(Turn(r.Pitch, g.pitch)) > 0.03 then t:K2_SetActorLocationAndRotation(to, rot, false, {}, true) end
end
function U.MoveTrailers(dt) -- client: the server's place for a trailer arrives, but the game never applies it, so it would hang where it was made
  if sec ~= U.trailersAt then U.trailersAt = sec; U.trailers = All("Vehicle_Demo_TrailerBase_C") end
  for _, c in ipairs(U.trailers) do
    if ok(c) and c.Role == 1 and not c.bActorIsBeingDestroyed and ok(c.VehicleMesh) and not c.VehicleMesh:IsSimulatingPhysics(FName("None")) then
      local st = U.towState[c:GetAddress()]; local car = st and st.on and U.TowCar(c); if car then U.HangTrailer(c, car, dt); goto continue end; U.towTurn[c:GetAddress()] = nil
      local m = c.ReplicatedMovement; local to, rot = m.Location, m.Rotation; local at, r = c:K2_GetActorLocation(), c:K2_GetActorRotation()
      local d = Dist(at, to); local turn = function(x, y) return (y - x + 180) % 360 - 180 end
      local dp, dy, dr = turn(r.Pitch, rot.Pitch), turn(r.Yaw, rot.Yaw), turn(r.Roll, rot.Roll)
      if (to.X ~= 0 or to.Y ~= 0) and (d > 1 or math.abs(dp) + math.abs(dy) + math.abs(dr) > 0.5) then
        local k = d > 600 and 1 or 1 - 0.65 ^ (dt / 0.05)
        c:K2_SetActorLocationAndRotation({ X = at.X + (to.X - at.X) * k, Y = at.Y + (to.Y - at.Y) * k, Z = at.Z + (to.Z - at.Z) * k }, { Pitch = r.Pitch + dp * k, Yaw = r.Yaw + dy * k, Roll = r.Roll + dr * k }, false, {}, true)
      end
    end
    ::continue::
  end
end
if not HOST then LoopAsync(4, function() ExecuteInGameThread(function() if not readyAt or crossing or U.leaving then U.trailersAt, U.trailTime = nil, nil return end
  local w = World(); if not ok(w) then return end; local now = Lib():GetRealTimeSeconds(w); local dt = now - (U.trailTime or now); if dt == 0 and U.trailTime then return end; U.trailTime = now; if dt > 0 then Try("trailers", function() U.MoveTrailers(math.min(dt, 0.2)) end) end end) return false end) end
function U.OwnHero() -- client, once a second. The player state remembers one hero as "mine" and, with several heroes in the
  -- world, may pick the server's. The N menu then never opens, because it checks that this is the hero being played
  if HOST or U.leaving or crossing then return end
  local pc = MyPC(); local ps, me = ok(pc) and pc.PlayerState, ok(pc) and pc.Pawn
  if not ok(ps) or not ok(me) or Name(ps:GetClass()) ~= "PS_HeroState_C" or not Name(me:GetClass()):find("^BP_Hero") then return end
  local had = ps.refHero
  if not ok(had) or had:GetAddress() ~= me:GetAddress() then ps.refHero = me; P("own hero set: was " .. (ok(had) and Name(had) or "none") .. ", now " .. Name(me)) end
end
function U.ForwardLocalCars() -- client, once a second
  if HOST or not U.SHARE or not readyAt or crossing or U.leaving then return end
  local h = MyHero(); if not h then return end
  local here = h:K2_GetActorLocation(); local inCar = ok(h.ImInCar) and h.ImInCar:GetAddress()
  -- Any key can open a spawn menu (N, Ctrl + number, gamepad), so a car counts as spawned by a mod when it appears
  -- close by, on this computer only, after the world was ready. Trailers count too.
  local list = All("Pawn"); for _, t in ipairs(All("Vehicle_Demo_TrailerBase_C")) do list[#list+1] = t end
  for _, c in ipairs(list) do
    local kind = Name(c:GetClass())
    if (kind:find("^CAR_") or kind:find("^Trailer")) and c.Role == 3 and not c.bTearOff then
      local id = Name(c)
      local first = U.localCars[id]
      if not first then first = { at = sec, gen = U.gen, near = sec > readyAt + 3 and Dist(c:K2_GetActorLocation(), here) < 3000 }; U.localCars[id] = first end
      if first.gen == U.gen and first.near and not first.sent then -- remember it at its most complete: next to another car the game knocks wheels off
        local now = {}; CaptureCarParts(c, now)
        if not first.best or now.partCount > first.best.partCount then first.best, first.since = now, sec end
      end
      if first.gen == U.gen and first.near and not first.sent and sec - first.at >= 2 and c:GetAddress() ~= inCar and Dist(c:K2_GetActorLocation(), here) < 3000 then
        local rec = first.best
        -- the menu fits the parts over some time: wait until no more are added for 2 s (a bare car: 6 s)
        if kind:find("^CAR_") and sec - first.since < (rec.partCount > 0 and 2 or 6) and sec - first.at < 20 then goto continue end
        first.sent = true
        local path = U.PathOf(c:GetClass()); local l, yaw = c:K2_GetActorLocation(), c:K2_GetActorRotation().Yaw
        U.shareN = U.shareN + 1; local key = tostring(U.shareN)
        local n = 0; for _ in pairs(rec.partSpecs or {}) do n = n + 1 end
        ToHost("V", key, path, Pos(l), string.format("%.0f", yaw), string.format("%.0f", rec.fuel or 0), tostring(n))
        for socket, spec in pairs(rec.partSpecs or {}) do
          local v = {}; for k, x in ipairs(spec.values or {}) do v[k] = string.format("%.2f", x) end
          ToHost("W", key, socket, tostring(spec.path), table.concat(v, ":"))
        end
        P(string.format("my mod spawned %s with %d parts; sent to the server to make it shared", Name(c:GetClass()), n))
        -- our own copy goes, its parts first; the server's copy arrives in a moment
        for _, t in ipairs({ U.PartsOf(c), rec.items }) do for _, i in pairs(t) do if ok(i) and not i.bActorIsBeingDestroyed and i.Role == 3 then pcall(function() i:K2_DestroyActor() end) end end end
        pcall(function() c:K2_DestroyActor() end)
      end
    end
    ::continue::
  end
end
function H.V(w, from) -- server: a player's mod spawned a car
  if not HOST or not ok(from) then return end
  local who = Name(from); local n = (U.sharedBy[who] or 0) + 1; local at = UnPos(w[3] or "")
  if not (U.GamePath(w[2], "^CAR_") or U.GamePath(w[2], "^Trailer")) or not at then U.Refuse(from, "bad ~V"); return end
  local me = from.Pawn; if ok(me) and Dist(me:K2_GetActorLocation(), at) > 20000 then U.Refuse(from, "~V far from the player"); return end
  local all = 0; for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") then all = all + 1 end end
  if all >= 80 then U.Refuse(from, "~V, there are 80 cars already"); return end
  if n > 30 then if n == 31 then P("shared spawn: " .. who .. " has sent 30 cars in this world; ignoring more") end U.sharedBy[who] = n; return end
  U.sharedBy[who] = n
  U.sharedRecs[who .. "#" .. tostring(w[1])] = { path = w[2], at = at, yaw = U.Num(w[4], -1e4, 1e4, 0), fuel = U.Num(w[5], 0, 1e6, 0), partCount = U.Num(w[6], 0, 200, 0), partSpecs = {}, items = {}, got = 0, since = sec, by = who }
end
function H.W(w, from) -- server: one part of that car
  if not HOST or not ok(from) then return end
  local r = U.sharedRecs[Name(from) .. "#" .. tostring(w[1])]; if not r or r.car then return end
  local v = {}; for x in tostring(w[4] or ""):gmatch("[^:]+") do v[#v+1] = U.Num(x, 0, 1e6, 0) end
  if r.got < 200 and w[2] ~= "" and #v <= 8 and U.GamePath(w[3], "^_?ITEM_") then r.partSpecs[w[2]] = { path = w[3], values = v }; r.got = r.got + 1 end
end
function U.Overlaps(p, yaw, c, extra) -- would a car put at p touch the car c? Two turned rectangles seen from above
  local q, y2 = c:K2_GetActorLocation(), math.rad(c:K2_GetActorRotation().Yaw); local y1 = math.rad(yaw)
  if math.abs(q.Z - p.Z) > 500 then return false end
  local L, S, dx, dy = 260 + extra, 110 + extra, q.X - p.X, q.Y - p.Y
  for _, t in ipairs({ y1, y1 + math.pi / 2, y2, y2 + math.pi / 2 }) do
    local x, y = math.cos(t), math.sin(t)
    local function r(o) return L * math.abs(math.cos(o) * x + math.sin(o) * y) + S * math.abs(math.cos(o) * y - math.sin(o) * x) end
    if math.abs(dx * x + dy * y) > r(y1) + r(y2) then return false end
  end
  return true
end
function U.FreeSpot(r) -- server: the spot asked for, or free ground beside it. Two cars in one place throw each other far away
  local others = All("Pawn"); for _, t in ipairs(All("Vehicle_Demo_TrailerBase_C")) do others[#others+1] = t end
  local ref = MyHero(); local y = math.rad(r.yaw)
  for n, o in ipairs({ { 0, 0 }, { 0, 360 }, { 0, -360 }, { 0, 720 }, { 0, -720 }, { 700, 0 }, { -700, 0 }, { 700, 360 }, { 700, -360 }, { -700, 360 }, { -700, -360 }, { 0, 1080 }, { 0, -1080 }, { 1400, 0 }, { -1400, 0 } }) do
    local p = { X = r.at.X + o[1] * math.cos(y) - o[2] * math.sin(y), Y = r.at.Y + o[1] * math.sin(y) + o[2] * math.cos(y), Z = r.at.Z }
    local free = true
    for _, c in ipairs(others) do local k = Name(c:GetClass())
      if (k:find("^CAR_") or k:find("^Trailer")) and not c.bActorIsBeingDestroyed then if U.Overlaps(p, r.yaw, c, n == 1 and 0 or 20) then free = false; break end
      elseif n > 1 and k:find("^BP_Hero") and Dist(c:K2_GetActorLocation(), p) < 350 then free = false; break end
    end
    if free and n > 1 then local g = ok(ref) and U.GroundAt(ref, p, 300, 800); if g and g > r.at.Z - 250 and g < r.at.Z + 60 then p.Z = g + 90 else free = false end end
    if free then if n > 1 then P("shared spawn: another car stands at " .. V(r.at) .. ", using " .. V(p)) end return p end
  end
  return r.at
end
function U.MakeShared() -- server, once a second: spawn the cars whose parts have all arrived (or 5 s after the first word)
  if not HOST then return end
  for key, r in pairs(U.sharedRecs) do
    if not r.car and (r.got >= r.partCount or sec - r.since >= 5) then
      local cls = U.ClassOf(r.path)
      if not cls or not r.at then P("shared spawn: the server can't load " .. tostring(r.path) .. " from " .. r.by .. " (is that mod's pak on the server?)"); U.sharedRecs[key] = nil
      else
        r.at = U.FreeSpot(r); local c -- one that touches the ground or another car is destroyed at once by the game: then try a bit higher
        for _, up in ipairs({ 30, 120, 200, 350 }) do c = World():SpawnActor(cls, { X = r.at.X, Y = r.at.Y, Z = r.at.Z + up }, { Pitch = 0, Yaw = r.yaw, Roll = 0 }); if ok(c) and not c.bActorIsBeingDestroyed then break end c = nil end
        if not ok(c) then P("shared spawn: could not make " .. Name(cls) .. " at " .. V(r.at)); U.sharedRecs[key] = nil
        else
          if Name(cls):find("^CAR_") then
            pcall(function() c:SetPhysics(false); c.Founded = true; c:SetReplicates(true); c:SetReplicateMovement(true); c.ReplicateMovement = true; c:SetShouldSyncWithServer(true); c:ForceNetUpdate() end)
            parkedVehicles[c:GetAddress()] = true
          else pcall(function() c:SetReplicates(true); c:SetReplicateMovement(true); c:SetPhysics(true); if not c.VehicleMesh:IsSimulatingPhysics(FName("None")) then c.VehicleMesh:SetSimulatePhysics(true) end; c.VehicleMesh:WakeAllRigidBodies(); c:ForceNetUpdate() end) end -- a trailer; without its physics switched on it hangs in the air
          r.car, r.carAddr, r.sentCount, r.partCount = Name(c), c:GetAddress(), r.partCount, r.got
          RestoreTripParts(c, r)
          P(string.format("shared spawn: made %s for %s at %s with %d of %d parts, fuel %.0f", Name(c), r.by, V(r.at), r.got, tonumber(r.sentCount) or 0, r.fuel))
        end
      end
    elseif r.car then -- finish fitting its parts, then forget it
      local car; for _, c in ipairs(All("Pawn")) do if c:GetAddress() == r.carAddr then car = c end end
      if not car or r.partsRestoredFor == r.carAddr or sec - r.since > 60 then U.sharedRecs[key] = nil else RestoreTripParts(car, r) end
    end
  end
end
local function Sync() -- once a second, both sides
  if not HOST then Try("lostride", LostRide) end
  Try("capacity", Capacity)
  if HOST then Try("keepcars", KeepCars); Try("restoretrip", RestoreTripCar); Try("tell trip car", U.TellTripCar); Try("spares", U.Spares); Try("shared spawns", U.MakeShared) else Try("own hero", U.OwnHero); Try("local cars", U.ForwardLocalCars) end
  U.Later("travelhook", HookTravel); if HOST then Try("keep", Keep); Try("go", Go) else Try("seat", TakeSeat) end
  Try("soft", Soften)
  U.Later("hookworks", HookWorks)
  if HOST then Bury(); if sec % 5 == 0 then Clock() end else U.Later("watch things", WatchThings); if sec % (restored and 5 or 2) == 0 then Stats() end end
end

-- ---------- test only
if TEST and not HOST and E("NAME") == "join" then
  local step, auditedWorld = 0, nil
  LoopAsync(1000, function() ExecuteInGameThread(function() if U.leaving or crossing then return end Try("play", function()
    if not readyAt then return end local d = sec - readyAt; if auditedWorld ~= worldId then auditedWorld = worldId; local a, count = All("_ITEM_CarDoor_parent_C"), 0; for _, x in ipairs(All("Actor")) do local k = Name(x:GetClass()); if k:find("^_?ITEM_") or k:lower():find("^_?trailer") then count = count + 1 end end; local door = a[1]; P("test: state doors " .. #a .. (door and (" first=" .. Name(door) .. " closed=" .. tostring(door.IsClosed)) or "") .. " items=" .. count) end; if d <= step then return end step = d; local h = MyHero()
    if d == 12 then local best, far = nil, 1e9; for _, i in ipairs(Items()) do if i.Role == 1 and not Socket(i) and not ok(i:GetAttachParentActor()) and Name(i:GetClass()):find("Kit") then local x = Dist(i:K2_GetActorLocation(), h:K2_GetActorLocation()); if x < far then best, far = i, x end end end
      if best then P(string.format("test: take %s from %.0f role %d", Name(best:GetClass()), far, best.Role)); h:SetItemToHand(best, -1) else P("test: nothing to take") end
    elseif d == 16 then local n = 0; for k = 1, #h.ItemsInHand do local x = h.ItemsInHand[k]; P("  slot " .. k .. " " .. (x and ok(x) and Name(x) or "-")) end; for _, i in pairs(Held()) do n = n + 1; P("test: in hand " .. Name(i:GetClass()) .. " role " .. i.Role .. " tear " .. tostring(i.bTearOff)); end; P("test: held " .. n); h:DropItemInHand()
    elseif d == 18 then local a = All("_ITEM_CarDoor_parent_C")[1]; if a then P("test: door closed " .. tostring(a.IsClosed)); a:DoInteract(a.RootComponent) end
    elseif d == 20 then local a = All("_ITEM_CarDoor_parent_C")[1]; if a then P("test: door closed " .. tostring(a.IsClosed)) end; ToggleRide()
    elseif d == 28 then local s = Sky(); P("clock now " .. s.CurrentHour .. ":" .. s["Current Minute"]); ToggleRide() elseif d == 32 then ToggleRide() end
  end) end) return false end)
end

-- ---------- driving: the engine hands the car to whoever says "I drive this", so his computer steers it
local function Drivers()
  for _, pc in ipairs(All("PlayerController")) do
    local ps = pc.PlayerState
    if not pc:IsLocalPlayerController() and ok(ps) then
      local want, id = ps.PlayerNamePrivate:ToString():match("|(CAR_[%w_]*)$"), Name(pc)
      if pendingDriverRelease[id] then
        pendingDriverRelease[id] = nil
        local d = driving[id]; driving[id] = nil
        if d and ok(d.hero) then
          pcall(function() d.hero:K2_DetachFromActor(1, 1, 1) end)
          pcall(function() d.hero:SetActorEnableCollision(true) end)
          pcall(function() pc:Possess(d.hero) end)
          pcall(function() if ok(d.hero.CharacterMovement) then d.hero.CharacterMovement:SetMovementMode(WALK, 0) end end)
          if ok(d.car) then local l = d.car:K2_GetActorLocation(); pcall(function() d.hero:K2_SetActorLocation({ X = l.X, Y = l.Y + 220, Z = l.Z + 120 }, false, {}, true) end) end
        else P("driver handoff had no tracked car for " .. id .. "; releasing controller anyway"); pcall(function() pc:UnPossess() end) end
        driverRelease[id] = true; P("driver handoff complete " .. id)
      elseif want and not driving[id] and not driverRelease[id] and ok(pc.Pawn) then
        local hero, at, best, far = pc.Pawn, pc.Pawn:K2_GetActorLocation(), nil, 5000
        local named = U.wantCar[id]; U.wantCar[id] = nil
        for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()) == want then local l = c:K2_GetActorLocation(); local d = math.sqrt((l.X-at.X)^2 + (l.Y-at.Y)^2 + (l.Z-at.Z)^2); if d < far then best, far = c, d end end end
        if named and named ~= "" then for _, c in ipairs(All(want)) do if Name(c) == named then best, far = c, Dist(c:K2_GetActorLocation(), at) end end end -- the player said which one
        if best then driving[id] = { car = best, hero = hero }; pc:Possess(best); hero:SetActorEnableCollision(false); hero.CharacterMovement:SetMovementMode(0, 0); hero:K2_AttachToActor(best, FName("None"), 1, 1, 1, false)
          P("drives " .. id .. " " .. Name(best) .. string.format(" from %.0f", far)) end
      elseif not want and driving[id] then
        local d = driving[id]; driving[id] = nil
        if ok(d.hero) then d.hero:K2_DetachFromActor(1, 1, 1); d.hero:SetActorEnableCollision(true); pc:Possess(d.hero); d.hero.CharacterMovement:SetMovementMode(WALK, 0)
          local l = d.car:K2_GetActorLocation(); d.hero:K2_SetActorLocation({ X = l.X, Y = l.Y + 220, Z = l.Z + 120 }, false, {}, true); P("left the car " .. id) end
      end
    end
  end
end

-- ---------- host: things and trailers are shared by the engine as well, as soon as they are told to
local shared, nshared = {}, 0
local function ShareThings()
  local all = U.sharedAllGen ~= U.gen or sec - (U.sharedAllAt or -99) >= 30; if all then U.sharedAllGen, U.sharedAllAt = U.gen, sec end
  local function One(a, n, id)
    if shared[id] ~= n then shared[id] = n
      local k = Name(a:GetClass())
      if k:find("^_?ITEM_") or k:find("^_?TRAILER") or k:find("^Trailer") then
        nshared = nshared + 1; if not a.bReplicates then a:SetReplicates(true) end; a:SetReplicateMovement(true)
      end
    end
  end
  if all then U.Each("share", "Actor", One) else U.Each("share", "__ITEM_Parent_C", One, function() U.Each("share", "Vehicle_Demo_TrailerBase_C", One) end) end
end
U.asleep = {} -- things put to rest: address -> name
function U.Rest() -- server: wheels, engines and steering wheels run a script of their own every frame, and hundreds of them all over the world took 37 ms of each.
  -- One with nobody within 50 m rests, and goes on as soon as somebody comes near. A few hundred per frame
  local at, off, on = {}, 0, 0; local me = MyHero(); for _, h in ipairs(All("BP_Hero_C")) do if not me or h:GetAddress() ~= me:GetAddress() then at[#at+1] = h:K2_GetActorLocation() end end
  for _, d in pairs(driving) do if ok(d.car) then at[#at+1] = d.car:K2_GetActorLocation() end end
  U.Each("rest", "__ITEM_Parent_C", function(a, n, id) local p, near, rests = a:K2_GetActorLocation(), false, U.asleep[id]
    if rests and rests ~= n then rests, U.asleep[id] = nil, nil end
    for _, h in ipairs(at) do if math.abs(h.X - p.X) < 5000 and math.abs(h.Y - p.Y) < 5000 then near = true; break end end
    if near and rests then U.asleep[id] = nil; a:SetActorTickEnabled(true); on = on + 1
    elseif not near and not rests and a:IsActorTickEnabled() and Name(a:GetClass()):find("^_?ITEM_") then U.asleep[id] = n; a:SetActorTickEnabled(false); off = off + 1 end
  end, function() if off + on > 0 then P(string.format("things: %d put to rest, %d awake again", off, on)) end end)
end
local function CountThings() local n, by = 0, {}
  local function One(a) local k = Name(a:GetClass()); if k:find("^_?ITEM_") or k:lower():find("^_?trailer") then n = n + 1; local w = "r" .. a.Role; by[w] = (by[w] or 0) + 1 end end
  U.Each("count", "__ITEM_Parent_C", One, function() U.Each("count", "Vehicle_Demo_TrailerBase_C", One, function() local s = "things " .. n; for w, c in pairs(by) do s = s .. " " .. w .. "=" .. c end; P(s) end) end) end

-- ---------- a new map: forget everything about the old one
local function Reset()
  U.st, U.toldTo, U.told, U.toldLoose, U.lay, U.other, U.cash, U.sitTold, U.sits, U.sitDone, U.sitSaid, U.goods, U.takenAt, U.nested, U.firm = {}, {}, {}, {}, {}, nil, nil, {}, {}, {}, nil, {}, nil, {}, {}
  -- Everything below holds actors or components of the old world. After the map change they are freed, and a
  -- Lua reference to freed memory crashes the game the next time anything (even IsValid) looks at it.
  if trip then
    trip.vehicle = nil
    if trip.record then trip.record.car = nil; trip.record.items = {}; for _, spec in pairs(trip.record.partSpecs or {}) do spec.class = nil end end
    records = {}; if trip.record then records["trip"] = trip.record end
  else records = {} end
  parkedVehicles, U.goodSpot, U.groundTry, U.ghostCars, seen = {}, {}, {}, {}, {}
  mine, U.mineGen, riding = nil, nil, nil; U.jobs, U.queued, U.feet, U.gait, U.trustSaid, U.glide, U.fitAt, U.steady, U.steadyN, U.stilled, U.asleep, U.towState, U.towTurn, U.trailerSpot, U.towMine = {}, {}, {}, {}, nil, {}, {}, nil, 0, {}, {}, {}, {}, {}, nil
  U.localCars, U.sharedRecs, U.sharedBy = {}, {}, {}
  U.carPos, U.carOf, U.keyOf, U.lastCar, U.localItems, U.menuAt, U.bare, U.wantCar, U.wheels, U.wheelRest, U.pass = {}, {}, {}, {}, {}, nil, {}, {}, {}, {}, {}
  U.spareRecs, U.spareMade, U.spareSaid, U.spareNext, U.spareWait, U.spareSpotSaid = {}, 0, nil, nil, nil, nil
  driverRelease, pendingDriverRelease = {}, {}
  if queuedServerTravel and not U.serverOwnTravel then queuedServerTravel = nil; P("queued server travel dropped with the old world") end
  fitted, dressed, mine, readyAt, placed, anchor, told, seated, calm, quiet, sentTo, wanted, driving, shared, soft = {}, {}, nil, nil, {}, nil, false, {}, {}, {}, {}, {}, {}, {}, {}
  cover = nil; tunnelled = false; pendingCross = nil; _G.UTSNetPendingTunnel = nil; _G.UTSNetClientReady = {}; gates = {}; mineItem, lastPos, dying, rides, riding, restored, lastStats, lastWeather, remaster = {}, {}, {}, {}, nil, false, nil, nil, {}; U.tripAt, U.tripTell, U.onLegs, U.noAnims, U.sitMesh, U.softHero, U.getOut, U.rideOut, U.rideCam, U.ownWas, U.turnCar, U.stuckAt = nil, nil, {}, nil, {}, {}, nil, nil, nil, nil, nil, nil
end
ForgetWorld = Reset
Leaving = function(why)
  if not U.leaving then P("travel trace: leaving this world (" .. why .. ")") end
  U.leaving = true; U.leftAt = sec
  Reset()
end
local function NewWorld(world, gs)
  worldId = world:GetAddress(); U.gsId = gs and gs:GetAddress(); worldAt = sec; U.gen = U.gen + 1; U.forceNewWorld = false
  local was = U.leaving; U.leaving = false; U.leftAt = nil
  P("world " .. Name(world) .. (was and " (arrived after leaving the last one)" or ""))
  if SERVER and serverTraveling and trip and U.gen ~= trip.sourceGen then serverTraveling = false; savedOnce = nil; U.serverOwnTravel = false; P("travel trace: destination world loaded on the server; waiting for a fresh server save") end
  Reset()
end
-- ---------- once a second
P("loaded as " .. ROLE .. " (UTSNet travel fix build 21)")
P(U.gameTimers and "timers: on the game thread" or "WARNING: this UE4SS is too old for game-thread timers (needs 4.0.0); expect a memory leak and random exits")
-- the save remembers "I sit in that car": with several players everybody would sit in it
local CARFIELD, freedFor = "InCar_52_14A9127B4BCE4F363B912EB78A06B85D", nil
LoopAsync(30, function() ExecuteInGameThread(function() if not crossing then Try("free", function()
  local sc = FindFirstOf("BP_SaveController_C"); local sg = ok(sc) and sc.SaveGameObject or nil
  if sg and ok(sg) and freedFor ~= sg:GetAddress() then freedFor = sg:GetAddress(); Try("savedat", function() local p = sg.SavedHero.HeroPosition_26_5BE1FD134D957FCFDDA27C9266021325.Translation; savedAt = { X = p.X, Y = p.Y, Z = p.Z } end); local c = sg.SavedHero[CARFIELD]; saidCar = ok(c) and Name(c) or nil; P("save says car: " .. (saidCar or "none")); sg.SavedHero[CARFIELD] = StaticFindObject("/Script/Engine.Note")
    if not HOST then for _, k in ipairs({ "SavedCars", "SavedTrailers", "SavedItems" }) do Try("empty " .. k, function() local n = #sg[k]; sg[k]:Empty(); P(k .. " " .. n .. " -> " .. #sg[k]) end) end end -- these come from the host
    if not HOST and not LOOK then Try("savedlook", function() local s = sg.SavedHero
      if Lib():DoesSaveGameExist("MyCharacter", 0) then local me = Lib():LoadGameFromSlot("MyCharacter", 0); if ok(me) then s = me.SavedHero; P("my own character file") end end -- everybody brings the character and the money of his own game
      Try("mymoney", function() myStart = string.format("%d,%.0f,%.0f,%.0f,%.0f,0", s.Money_18_A576787945FEB9C1C07870A996F05091, s.Health_13_40F730F04A7FA5C44E8AB4AA11BFDC12, s.Hungry_15_ECF199754A155894791760AD9489E536, s.Thirst_16_D6525BB14A0A23FA87C63A8C8495EE95, s.Sleep_17_B38A3D6247C8794E99E966B99C3616FA) end)
      LOOK = string.format("%d|%d|%d|%d|%d|%s", s.IsFemale_38_4C08BEAD4C8F7DA7B4696AAC88983DCF and 1 or 0, s.CharHeadIndex_40_E1FDBCFC49F048D291D025BC1FB7D515, s.CharHairIndex_44_8EE56A3844E1650BB131A6884DADF279, s.CharEyebrowIndex_46_E78D47F54948C20DE8811FBAEBE13BCE, s.CharBeardIndex_45_9ED0B0DE49BD973FC0D05C91CF313E5F, s.CharCostumeName_49_78C6255C46BDF8AED761C6A4BBCD6C58:ToString()); P("look from my save " .. LOOK) end) end
    if not HOST and LOOK then Try("mylook", function() -- my own look goes into my copy of the world
      local g, head, hair, brows, beard, costume = LOOK:match("^(%d+)|(%d+)|(%d+)|(%d+)|(%d+)|(%w+)$"); local s = sg.SavedHero
      s.IsFemale_38_4C08BEAD4C8F7DA7B4696AAC88983DCF = g == "1"; s.CharHeadIndex_40_E1FDBCFC49F048D291D025BC1FB7D515 = tonumber(head)
      s.CharHairIndex_44_8EE56A3844E1650BB131A6884DADF279 = tonumber(hair); s.CharEyebrowIndex_46_E78D47F54948C20DE8811FBAEBE13BCE = tonumber(brows)
      s.CharBeardIndex_45_9ED0B0DE49BD973FC0D05C91CF313E5F = tonumber(beard); s.CharCostumeName_49_78C6255C46BDF8AED761C6A4BBCD6C58 = FName(costume)
    end) end P("now: " .. Name(sg.SavedHero[CARFIELD])) end
end) end end) return false end)
LoopAsync(1000, function() ExecuteInGameThread(function() Try("tick", function()
  sec = sec + 1
  local world, gs = World(); if not ok(world) then return end
  if worldId ~= world:GetAddress() or U.gsId ~= gs:GetAddress() or U.forceNewWorld then NewWorld(world, gs) end
  if U.leaving then
    if U.leftAt and sec - U.leftAt > 60 then U.leaving = false; P("travel trace: still in the same world 60 s after leaving it; carrying on here") else return end
  end
  Try("hook", HookGetHero); if HOST then Try("drivers", Drivers) end; Try("servertravel", AdvanceServerWorld)
  if pendingCross and not HOST then local target = pendingCross; pendingCross = nil; Cross("everybody to " .. target) end
  if crossing and not HOST then
    Dark(); Try("travel cover", U.TravelCover, world)
    if waitAt and sec >= waitAt then waitAt = nil; P("waiting for native disconnect before reconnect") end
    Again("crossing"); return
  end
  if Name(world):find("MainMenu") then if lastOpen < 0 then if sec >= 6 then Open(world) end elseif sec - lastOpen > 25 then Again("menu") end return end
  if not HOST and gs.Role == 3 then Again("alone"); return end
  U.aloneAt = nil
  -- parts and things only show what the host says, also while the world still loads: they would fall through it
  if not HOST then U.Later("things", function() local round, n0, none = sec, 0, FName("None")
    U.Each("things", "__ITEM_Parent_C", function(x, n) n0 = n0 + 1
      if x.Role ~= 1 or fitted[n] then U.stilled[n] = nil return end
      local r0 = x.RootComponent; if not ok(r0) or not r0.SetSimulatePhysics then return end
      if U.stilled[n] and (n0 + round) % 5 ~= 0 and not r0:IsSimulatingPhysics(none) then return end
      if not Name(x:GetClass()):find("^_?ITEM_") then return end
      U.stilled[n] = true; pcall(function() r0:SetSimulatePhysics(false) end); pcall(function() r0:SetCollisionEnabled(0) end) end)
  end) end
  local g = MyHero(); if HOST and g and not readyAt then g:SetActorEnableCollision(false); g.CharacterMovement:SetMovementMode(0, 0) end
  if not readyAt then
    local blocked = HOST and Loading() or not HOST and not ChunksReady()
    if blocked then
      if not HOST and sec % 10 == 0 then
        local chunks, done = All("BP_ChunkSpawner_C"), 0
        for _, c in ipairs(chunks) do if c.LoadComplete then done = done + 1 end end
        P("waiting for chunks " .. done .. "/" .. #chunks)
        if TEST and #chunks > done then
          local h, shown = MyHero(), 0; local hl = h and h:K2_GetActorLocation()
          for _, c in ipairs(chunks) do if not c.LoadComplete and shown < 8 then
            local at = c:K2_GetActorLocation(); local near = hl and string.format(" distance %.0f", Dist(hl, at)) or ""
            P("pending chunk " .. Name(c) .. " at " .. V(at) .. near); shown = shown + 1
          end end
        end
      end
      return
    else readyAt = sec; P("world ready") end
  end
  if not HOST and readyAt and sec % 5 == 0 then ToHost("Y") end
  if sec < readyAt + 2 then return end
  if not HOST and #pendingDoors > 0 then
    local queued = pendingDoors; pendingDoors = {}
    for _, w in ipairs(queued) do Try("deferred door state", H.A, w) end
  end
  if HOST and not anchor then
    local best; for _, p in ipairs(All("Pawn")) do if Name(p:GetClass()) == (saidCar or "") then best = p end end
    local starts = All("BP_HeroStart_C")
    -- After a region change everybody belongs beside the car they travelled in, not at the game's start parking lot:
    -- in the build 4 run the players were placed 760 m from the trip car, too far to get back in it.
    local arrived = trip and trip.car ~= "" and U.gen ~= trip.sourceGen and sec - moving < 600
    local tripCar; if arrived then local far = 1e30; for _, p in ipairs(All("Pawn")) do if Name(p:GetClass()) == trip.car then local l = p:K2_GetActorLocation(); local ref = trip.exitAt or trip.at; local d = ref and Dist(l, ref) or 0; if l.Z > -3000 and d < far then tripCar, far = p, d end end end end
    local exitStart = trip and U.gen ~= trip.sourceGen and sec - moving < 600 and All("BPChangeBiomStart_C")[1] or nil
    if tripCar then
      local l, r = tripCar:K2_GetActorLocation(), tripCar:GetActorRightVector()
      trip.vehicle, trip.vehicleGen = tripCar, U.gen -- the seats and the parts go to this one, wherever it rolls
      anchor = { X = l.X + r.X * 400, Y = l.Y + r.Y * 400, Z = l.Z + 100 }
      P("travel trace: anchor beside the trip car " .. Name(tripCar) .. " " .. V(anchor))
    elseif ok(exitStart) then
      local l = exitStart:K2_GetActorLocation(); anchor = { X = l.X, Y = l.Y + 400, Z = l.Z + 100 }
      P("travel trace: anchor at the tunnel exit start " .. V(anchor))
    elseif #starts > 0 then
      local l = starts[1]:K2_GetActorLocation()
      anchor = { X = l.X, Y = l.Y, Z = l.Z }
      P("anchor at the game start spawn (parking lot) " .. V(anchor))
    elseif not best and savedAt and savedAt.Z > -3000 then anchor = savedAt; P("anchor at the saved place " .. V(anchor))
    elseif not best then best = nil; for _, p in ipairs(All("Pawn")) do if Name(p:GetClass()):find("^CAR_") then best = p end end end
    if anchor then elseif best then local l = best:K2_GetActorLocation(); anchor = { X = l.X, Y = l.Y, Z = l.Z }; P("anchor at the car " .. V(anchor)) else return end
  end
  Try("sync", Sync)
  if sec % 2 == 0 then if HOST then U.Later("parts", TellParts) else U.Later("fitparts", FitParts) end end
  if HOST then Try("drivers", Drivers); Try("place", PlaceNew); if sec % 3 == 0 then U.Later("share", ShareThings); if SERVER then U.Later("rest", U.Rest) end end
    Try("ghost", function() local me = MyHero(); if me then me:SetActorHiddenInGame(true); me:SetActorEnableCollision(false); me.CharacterMovement:SetMovementMode(0, 0)
      -- the game builds the world around this hero, so the ghost stays with the players
      local at = anchor; for _, h in ipairs(All("BP_Hero_C")) do if h:GetAddress() ~= me:GetAddress() and placed[Name(h)] then local l = h:K2_GetActorLocation(); if l.Z > -3000 and l.X ~= 0 then at = l end break end end
      if at then me:K2_SetActorLocation({ X = at.X, Y = at.Y, Z = at.Z + 60 }, false, {}, true) end; local ps = me.PlayerState; ps.StatHealth = 100; ps.StatHungry = 100; ps.StatThirst = 100; ps.StatSleep = 100 end end) else Try("tell", TellLook) end
  for _, h in ipairs(All("BP_Hero_C")) do Try("legs", Legs, h) end
  if not HOST then U.Later("seats", Seats); U.Later("dress", Dress) end; U.Later("cars", Cars)
  if sec % 3 == 0 then U.Later("say cars", function() local c = {}; for _, p in ipairs(All("Pawn")) do local k = Name(p:GetClass()); if k:find("^CAR_") then c[#c+1] = Name(p) .. " r" .. p.Role .. " " .. V(p:K2_GetActorLocation()) .. string.format(" v%.0f e%s", math.sqrt(p:GetVelocity().X^2 + p:GetVelocity().Y^2), tostring(p.EngineRunning)) end end; P("cars " .. table.concat(c, ", ")) end); if sec % 15 == 0 then U.Later("count", CountThings) end end
  if sec % 4 == 0 then U.Later("say players", function()
    local t = {}; for _, h in ipairs(All("BP_Hero_C")) do local v = h:GetVelocity(); local ps = h.PlayerState
      t[#t+1] = (ok(ps) and ps.PlayerNamePrivate:ToString():match("^[^|]*") or Name(h)) .. (mine and mine:IsValid() and h:GetAddress() == mine:GetAddress() and "*" or "") .. " r" .. h.Role .. " " .. V(h:K2_GetActorLocation()) .. string.format(" v%.0f", math.sqrt(v.X^2 + v.Y^2)) .. (ok(h.ImInCar) and " in " .. Name(h.ImInCar) or "") end
    P("players=" .. #gs.PlayerArray .. " " .. table.concat(t, " | "))
  end) end
end) end) return false end)
LoopAsync(5, function() if U.jobs[1] then ExecuteInGameThread(function() if crossing or U.leaving or serverTraveling then U.jobs, U.queued = {}, {} return end
  local w = World(); if not ok(w) or not U.jobs[1] then return end; local now = Lib():GetRealTimeSeconds(w); if now == U.jobsAt then return end; U.jobsAt = now; U.NextJobs() end) end return false end)
if TEST then LoopAsync(50, function() ExecuteInGameThread(function() if U.leaving or crossing then return end Try("walk", function()
  if E("NAME") == "join2" and readyAt and sec > readyAt + 18 then
    local h = MyHero(); local c = h and h.ImInCar
    if ok(c) then
      if not tgo then tgo = true; Try("engine", function() c:SetEngineRunning(true) end); Try("engine2", function() c:RPC_Server_EngineRunning(true) end); Try("brake", function() c:SetHandbrakeInput(false) end); Try("can", function() local o = {}; c:CheckCanStartEngine(o); P("can start: " .. tostring(o.CanStart)) end); Try("hands off", function() c:DisableInput(MyPC()) end); P("test: driving, engine " .. tostring(c.EngineRunning)) end
      if sec >= readyAt + TEST_TUNNEL_DELAY and not tout then tout = true; P("test: getting out"); if E("TUNNEL") then P("test: tunnel"); local a = All("BP_ChangeBiom_C"); P("tunnels " .. #a .. " " .. a[1].GoToBiom:ToString()); local l; for _, x in ipairs(All("BoxComponent")) do local o = x:GetOwner(); if ok(o) and o:GetAddress() == a[1]:GetAddress() then P("box " .. Name(x)); if Name(x) == "boxTransit" then l = x:K2_GetComponentLocation() end end end; if not l then l = a[1]:K2_GetActorLocation() end; P("tunnel at " .. V(l)); Try("test brake", function() c:SetThrottleInput(0.0); c:SetBrakeInput(1.0); c:SetEngineRunning(false); c:SetPhysics(false) end); c:K2_SetActorLocation({ X = l.X, Y = l.Y - 700, Z = l.Z + 30 }, false, {}, true); P("test: approach tunnel detector before transit box"); tunnelTested = true; Try("test detector", Tunnel); return end Try("out", function() c:EnableInput(MyPC()); c:ExitFromCar() end) end
      if not (E("TUNNEL") and tunnelTested) and sec < readyAt + 25 then Try("gas", function() c:SetHandbrakeInput(false); c:SetBrakeInput(0.0); c:SetThrottleInput(1.0) end); if sec % 3 == 0 and tsay ~= sec then tsay = sec; Try("say", function() P(string.format("gas %s throttle %s gear %s hb %s", tostring(c.ThrottleInput), tostring(c.Throttle), tostring(c.CurrentGear), tostring(c.HandbrakeApplied))) end) end else Try("gas", function() c:SetThrottleInput(0.0); c:SetBrakeInput(1.0) end) end
    end
  end
  if E("NAME") == "join2" then
    if readyAt and sec >= readyAt + 15 and not tdone then tdone = true
      local best, far, most; local h = MyHero(); for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") then local d = h and Dist(c:K2_GetActorLocation(), h:K2_GetActorLocation()) or 0; local w = wanted[U.keyOf[Name(c)] or ""]; local n = 0; if w then for _ in pairs(w.parts) do n = n + 1 end end
        -- test: drive the car with the most parts (a wreck with only doors makes a poor travel test), nearest on a tie
        if not best or n > most or (n == most and d < far) then best, far, most = c, d, n end end end
      if best then P("test: picked " .. Name(best) .. " with " .. tostring(most) .. " parts") end
      if best then P("test: getting in"); best:EnterToCar()
        local k = best:GetClass(); local n = 0
        while ok(k) and n < 6 and not Name(k):find("^Pawn$") do local f = {}; k:ForEachFunction(function(x) local s = Name(x); if s:find("Net") or s:find("Server") or s:find("Multi") or s:find("Client") or s:find("Rep") or s:find("Input") or s:find("Own") or s:find("Sync") then f[#f+1] = s end end); local p = {}; k:ForEachProperty(function(x) local s = Name(x); if s:find("Net") or s:find("Rep") or s:find("Sync") or s:find("Auth") or s:find("Smooth") or s:find("Throttle") or s:find("Steer") or s:find("Engine") then p[#p+1] = s end end); P("class " .. Name(k) .. " F: " .. table.concat(f, " ") .. " P: " .. table.concat(p, " ")); k = k:GetSuperStruct(); n = n + 1 end
      end
    end
    return
  end
  if HOST or not readyAt or sec < readyAt + 14 or sec > readyAt + 17 then return end
  if E("TUNNEL") then return end local h = MyHero(); if h and not ok(h.ImInCar) then h:AddMovementInput({ X = 1, Y = 0, Z = 0 }, 1.0, true) end
end) end) return false end) end

-- ---------- test only: a picture of another player, without touching the screen
if E("SHOT") then
  local cap, rt, stage = nil, nil, 0
  LoopAsync(1000, function() ExecuteInGameThread(function() if U.leaving then return end Try("shot", function()
    if not readyAt or sec < readyAt + 21 or stage > 6 then return end
    stage = stage + 1
    local world = World(); local R = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    if stage == 1 then
      local who; for _, h in ipairs(All("BP_Hero_C")) do if dressed[Name(h)] then who = h end end
      for _, c in ipairs(All("Pawn")) do if Name(c:GetClass()):find("^CAR_") and ok(c.PlayerState) then who = c end end
      if not who then P("shot: nobody"); stage = 9; return end
      local l, car = who:K2_GetActorLocation(), Name(who:GetClass()):find("^CAR_")
      rt = R:CreateRenderTarget2D(world, 960, 540, 3, { R = 0, G = 0, B = 0, A = 1 }, false)
      local lamp = world:SpawnActor(StaticFindObject("/Script/Engine.PointLight"), { X = l.X + 250, Y = l.Y + 60, Z = l.Z + 150 }, ZERO)
      if ok(lamp) then lamp.PointLightComponent:SetMobility(2); lamp.PointLightComponent:SetIntensity(30000.0); lamp.PointLightComponent:SetAttenuationRadius(2500.0) end
      cap = world:SpawnActor(StaticFindObject("/Script/Engine.SceneCapture2D"), car and { X = l.X + 420, Y = l.Y + 520, Z = l.Z + 160 } or { X = l.X + 330, Y = l.Y + 60, Z = l.Z + 40 }, car and { Pitch = -10, Yaw = 231, Roll = 0 } or { Pitch = -5, Yaw = 190, Roll = 0 })
      local c = cap.CaptureComponent2D; c.TextureTarget = rt; c.CaptureSource = 2; c.bCaptureEveryFrame = true; P("shot: camera " .. V(l) .. " on " .. Name(who))
    elseif stage == 3 then R:ExportRenderTarget(world, rt, E("SHOT"), ROLE .. ".png"); P("shot: saved") end
  end) end) return false end)
end

-- ---------- test only: what this player really sees
if E("EYES") then
  local n = 0
  LoopAsync(1000, function() ExecuteInGameThread(function() if U.leaving then return end Try("eyes", function()
    if not readyAt then return end
    local d = sec - readyAt
    if d == 12 or d == 23 then if n ~= d then n = d
      StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):ExecuteConsoleCommand(World(), "HighResShot 960x540", MyPC())
      local h, cm = MyHero(), MyPC().PlayerCameraManager; P("eyes " .. V(cm:GetCameraLocation()) .. " hero " .. V(h:K2_GetActorLocation()) .. " view " .. Name(cm.ViewTarget.Target))
    end end
  end) end) return false end)
end
