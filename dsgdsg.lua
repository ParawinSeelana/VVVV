-- VaderHug: Anime Pixel Legends (place 127888232241302) automation with a VaderUI front end.
-- Every call mirrors what the game's own UI sends (see dump/src and the remote specs).
-- Never fire GiveGems, AddCurrency, GiveReward, GiveUnit, UnlockAll, AdminCommand, GetAdminRights, Admin:
-- no client script uses them, so they are bait remotes that flag the caller.
-- Left out on purpose: anything that spends Robux or paidGems, trades, auction, gifts to others, PvP, guild management.
if _G.VaderHug then pcall(_G.VaderHug.stop) end
if _G.APLHub then pcall(_G.APLHub.stop) end -- older name of this script

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local LP = Players.LocalPlayer
local Remotes = RS:WaitForChild("Remotes")

local UI = require(RS.Client.UI)
local Defs = require(RS.Shared.Defs)
local Meta = require(RS.Shared.Meta)
local Story = require(RS.Shared.Story)
local Raid = require(RS.Shared.Raid)
local BossRush = require(RS.Shared.BossRush)
local ElemRush = require(RS.Shared.ElemRush)
local Elements = require(RS.Shared.Elements)
local WorldBoss = require(RS.Shared.WorldBoss)
local Tavern = require(RS.Shared.Tavern)
local Ramen = require(RS.Shared.Ramen)
local Pets = require(RS.Shared.Pets)

-- Game modules lazy-require each other, which only works at the game's own thread identity.
local GAME_IDENTITY = 2

local cfg = {
	story = false, storyDiff = 1, storyRepeat = false, retryMin = 10,
	raid = false, raidBoss = Raid.List[1], raidDiff = 1,
	rush = false, elem = false, elemSlot = 4, worldBoss = false, secretBoss = false,
	leaveResults = true,
	roll = false, reserve = 0, banner = "Standard", freeRoll = true, applyDupes = true,
	bestTeam = false, scrolls = false, awaken = false,
	claim = true, openBags = true, hatch = false, sellExtras = false, tavern = false, ramen = false,
	antiAfk = true,
}

local state = {
	running = true,
	mode = "infinite", -- from the Battle "state" payload flags
	ended = nil, -- last result event not handled yet
	lastStart = 0,
	backoff = {}, -- mode -> os.clock() until which starts are skipped
	storyLoss = {}, -- "diff:stage" -> os.clock() of the loss
	startedWB = false,
	claimFail = {}, -- milestone id -> os.clock() until which it is not retried
	log = {},
	pulls = 0, best = "-",
}
local conns = {}

local function data() return UI.Data() end
local function now() return Defs.ServerNow() end

local function log(msg)
	table.insert(state.log, 1, os.date("%H:%M:%S ") .. msg)
	state.log[31] = nil
end

-- Every game RemoteFunction answers { ok = bool, msg = string?, ... }.
local lastInvoke = 0
local function invoke(name, ...)
	local remote = Remotes:FindFirstChild(name)
	if not remote then return nil, "no remote " .. name end
	local wait = 0.3 - (os.clock() - lastInvoke)
	if wait > 0 then task.wait(wait) end
	lastInvoke = os.clock()
	local ok, res = pcall(remote.InvokeServer, remote, ...)
	if not ok then return nil, tostring(res) end
	if type(res) ~= "table" then return nil, "bad reply" end
	if not res.ok then return nil, type(res.msg) == "string" and res.msg or "refused" end
	return res
end

local function setting(key, value) Remotes.Setting:FireServer(key, value) end
local function opt(key, value)
	local d = data()
	d.opts = d.opts or {}
	d.opts[key] = value
	setting("opt", { key, value })
end

-- Runs fn on its own thread at the game's identity; errors go to the log instead of killing the loop.
local function run2(fn, ...)
	local args = table.pack(...)
	task.spawn(function()
		setthreadidentity(GAME_IDENTITY)
		local ok, e = pcall(fn, table.unpack(args, 1, args.n))
		if not ok then log("error: " .. tostring(e)) end
	end)
end

---------------------------------------------------------------- battle tracking
local MODE_FLAGS = { "dg", "erush", "raid", "duel", "gboss", "arena", "rush", "story" }
local END_KINDS = { storyend = true, raidend = true, rushend = true, erushend = true, gbossend = true }
-- Result kind -> the backoff key to set when the fight was lost; a lost mode waits cfg.retryMin.
local LOSS = {
	rushend = function(p) return p.result == "lose" and "rush" end,
	erushend = function(p) return p.result ~= "win" and ("elem:" .. tostring(p.key)) end,
	raidend = function(p) return p.result ~= "win" and "raid" end,
}

table.insert(conns, Remotes.Battle.OnClientEvent:Connect(function(kind, p)
	if kind == "state" and type(p) == "table" then
		local m = "infinite"
		for _, f in ipairs(MODE_FLAGS) do
			if p[f] then m = f break end
		end
		state.mode = m
	elseif END_KINDS[kind] then
		p = type(p) == "table" and p or {}
		-- Record story losses here: story auto can drop back to infinite before handleEnd runs.
		if kind == "storyend" then
			if not p.win and p.stage then state.storyLoss[tostring(p.diff) .. ":" .. tostring(p.stage)] = os.clock() end
			log(("story %s-%s %s"):format(tostring(p.diff), tostring(p.stage), p.win and "WIN" or "LOSS"))
		elseif LOSS[kind] then
			local key = LOSS[kind](p)
			if key then state.backoff[key] = os.clock() + cfg.retryMin * 60 end
		end
		state.ended = { kind = kind, p = p, at = os.clock() }
	end
end))

local function pushStoryAuto()
	local v = cfg.story and (cfg.storyRepeat and "repeat" or true) or false
	data().storyAuto = v
	setting("storyAuto", v)
end

-- After a result: leave to infinite unless the server already queued the next fight.
local function handleEnd()
	local e = state.ended
	if not e or os.clock() - e.at < 2 then return end
	state.ended = nil
	if state.mode == "infinite" then return end -- the server already moved on
	local p = e.p
	if e.kind == "storyend" then
		if cfg.leaveResults and not p.autoNext then invoke("Story", "leave") end
	elseif e.kind == "raidend" then
		log("raid " .. tostring(p.result))
		if cfg.leaveResults and not p.autoIn then
			invoke("Raid", "back")
			invoke("Raid", "leave")
		end
	elseif e.kind == "rushend" then
		log("boss rush " .. tostring(p.result) .. " reached " .. tostring(p.reached))
		if cfg.leaveResults then invoke("Rush", "leave") end
	elseif e.kind == "erushend" then
		log("elem rush " .. tostring(p.key) .. " " .. tostring(p.result))
		if cfg.leaveResults then invoke("Elem", "leave") end
	elseif e.kind == "gbossend" then
		log("boss fight over, damage " .. tostring(p.damage))
		if cfg.leaveResults and state.startedWB then invoke("WorldBoss", "quit") end
		state.startedWB = false
	end
end

---------------------------------------------------------------- team helpers
-- nil when the game cannot rate the unit; callers then skip instead of treating it as 0.
local function power(d, key)
	local ok, p = pcall(function() return Meta.Power(Meta.FighterStats(d, key)) end)
	return ok and type(p) == "number" and p or nil
end

-- Strongest units (by the game's own power formula) that pass `allow`; nil if any rating failed.
local function strongest(d, allow)
	local list = {}
	for key in pairs(d.owned or {}) do
		if not Tavern.IsAway(d, key) and (not allow or allow(key)) then
			local p = power(d, key)
			if not p then return nil end
			table.insert(list, { key = key, p = p })
		end
	end
	table.sort(list, function(a, b) return a.p > b.p end)
	local team, total = {}, 0
	for i = 1, math.min(Defs.TeamSize, #list) do
		team[i] = list[i].key
		total += list[i].p
	end
	return team, total
end

local function setTeam(team)
	local d = data()
	Remotes.SetTeam:FireServer(team)
	d.team = table.clone(team)
	if type(d.teams) == "table" then d.teams[d.teamSlot or 1] = table.clone(team) end
end

local function sameTeam(a, b)
	if type(a) ~= "table" or #a ~= #b then return false end
	for i, k in ipairs(b) do
		if a[i] ~= k then return false end
	end
	return true
end

local function tryStart(mode, fn)
	if (state.backoff[mode] or 0) > os.clock() then return false end
	local res, msg = fn()
	if res then
		state.lastStart = os.clock()
		log("started " .. mode)
		return true
	end
	state.backoff[mode] = os.clock() + 120
	log(mode .. " start failed: " .. tostring(msg))
	return false
end

-- Starts the highest-priority enabled mode, only from infinite waves.
local function farmTick()
	handleEnd()
	if state.mode ~= "infinite" or state.ended or os.clock() - state.lastStart < 15 then return end
	local d, t = data(), now()

	if cfg.worldBoss and WorldBoss.Up(Tavern.Now()) then
		local view = invoke("WorldBoss", "view")
		if view and not view.dead and tryStart("worldboss", function() return invoke("WorldBoss", "fight") end) then
			state.startedWB = true
			return
		end
	end
	if cfg.rush and BossRush.RestLeft(d.rushClearAt, t) <= 0 then
		local id = BossRush.Rushes[1] and BossRush.Rushes[1].id or "bijuu"
		if tryStart("rush", function() return invoke("Rush", "start", id) end) then return end
	end
	-- Each element boss only accepts units of its weak element; build that team in a spare slot.
	if cfg.elem and (d.teamSlot or 1) ~= cfg.elemSlot then
		for _, key in ipairs(ElemRush.List) do
			if ElemRush.WinsLeft(d, key, d.day) > 0 and (state.backoff["elem:" .. key] or 0) < os.clock() then
				local team = strongest(d, function(unit) return ElemRush.Allowed(key, unit, Elements) end)
				if team and #team > 0 then
					if not sameTeam(d.teams and d.teams[cfg.elemSlot], team) then
						Remotes.TeamSave:FireServer(cfg.elemSlot, team)
						if type(d.teams) == "table" then d.teams[cfg.elemSlot] = table.clone(team) end
					end
					local ok = tryStart("elem:" .. key, function()
						local res, msg = invoke("Elem", "slot", key, cfg.elemSlot)
						if not res then return nil, msg end
						return invoke("Elem", "start", key)
					end)
					if ok then return end
				end
			end
		end
	end
	if cfg.raid then
		local ok = tryStart("raid", function()
			local res, msg = invoke("Raid", "create", cfg.raidDiff, cfg.raidBoss)
			if not res then return nil, msg end
			res, msg = invoke("Raid", "start")
			if not res then invoke("Raid", "leave") end -- do not sit in an empty lobby
			return res, msg
		end)
		if ok then return end
	end
	if cfg.story and Story.DiffUnlocked(d, cfg.storyDiff) then
		local stage = Story.Next(Story.Prog(d, cfg.storyDiff))
		local lost = state.storyLoss[cfg.storyDiff .. ":" .. stage]
		if not lost or os.clock() - lost > cfg.retryMin * 60 then
			tryStart("story", function() return invoke("Story", "start", stage, cfg.storyDiff) end)
		end
	end
end

---------------------------------------------------------------- summon
local function bannerId()
	if cfg.banner == "Standard" then return nil end
	return cfg.banner
end

local function rollTick()
	local d, t = data(), now()
	if cfg.freeRoll and Defs.FreeLeft(d, t) <= 0 then
		local res, msg = invoke("Roll", 10, nil, "free", RS:GetAttribute("FeaturedMythic"))
		log(res and "free 10x summoned" or ("free roll: " .. tostring(msg)))
	end
	if cfg.roll then
		local b = bannerId()
		if b and not (Defs.BannerById[b] and Defs.BannerLive(Defs.BannerById[b], t)) then
			log("banner " .. b .. " is not live")
			cfg.roll = false
			return
		end
		local cost = Defs.SummonCost(d, 10, nil, nil) or Defs.Roll10Cost
		if (d.gems or 0) - cost >= cfg.reserve then
			local res, msg = invoke("Roll", 10, b, nil, b == nil and RS:GetAttribute("FeaturedMythic") or nil, nil)
			if res then
				state.pulls += 10
				for _, r in ipairs(res.results or {}) do
					local c = Defs.Chars[r.key]
					if c and (c.rarity or 0) > (state.bestR or -1) then
						state.bestR = c.rarity or 0
						state.best = ("%s (r%d)"):format(c.name or r.key, state.bestR)
					end
				end
			elseif not tostring(msg):lower():find("fast") then
				log("roll: " .. tostring(msg))
			end
		end
	end
	if cfg.applyDupes then
		for key, n in pairs(d.dupes or {}) do
			if n > 0 and (d.owned[key] or 0) < Defs.MaxStars then
				local res = invoke("Level", "dupe", key)
				if res then log(("dupe applied: %s -> %s stars"):format(key, tostring(res.stars))) end
			end
		end
	end
end

---------------------------------------------------------------- units
-- One scroll batch per tick, on the first team unit below its cap.
local function scrollTick(d)
	for _, key in ipairs(d.team or {}) do
		local lv, cap = Defs.LevelOf(d, key)
		cap = cap or ((d.evo and d.evo[key]) and 80 or 60) -- Balance level caps
		if lv and lv < cap then
			for _, id in ipairs({ "l", "m", "s" }) do
				local have = d.scrolls and d.scrolls[id] or 0
				if have > 0 then
					local res = invoke("Level", "scroll", key, id, math.min(10, have))
					if res then log(("scroll %s on %s -> lv %s"):format(id, key, tostring(res.lv))) end
					return
				end
			end
			return
		end
	end
end

local function unitsTick()
	local d = data()
	if cfg.bestTeam and state.mode == "infinite" then
		local team, total = strongest(d)
		local cur = 0
		for _, key in ipairs(d.team or {}) do cur += power(d, key) or 0 end
		-- SetTeam restarts the wave, so only swap for a real gain.
		if team and #team > 0 and total > cur * 1.03 then
			setTeam(team)
			log(("team %s, power %d -> %d"):format(table.concat(team, ","), cur, total))
		end
	end
	if cfg.scrolls then scrollTick(d) end
	if cfg.awaken then
		for key in pairs(d.owned or {}) do
			if not (d.evo and d.evo[key]) and Defs.CanAwaken(d, key) then
				local res, msg = invoke("Evolve", key)
				log(res and ("awakened " .. key) or ("awaken " .. key .. ": " .. tostring(msg)))
			end
		end
	end
end

---------------------------------------------------------------- rewards and side systems
local MISSIONS = { "waves", "kills", "specials", "bosses", "rolls" }

local function claimTick()
	local d = data()
	local c = Meta.Claimable(d) or {}
	if c.daily then
		local res = invoke("Claim", "daily")
		if res then log("daily reward claimed") end
	end
	if c.missions or c.milestones then
		local res = invoke("Claim", "all")
		if res then log("claimed all (" .. tostring(res.reward and res.reward.count or "?") .. ")") end
	end
	-- "all" skips Index rewards, so claim every finished milestone by id.
	for _, m in ipairs(Meta.Milestones or {}) do
		if not (d.ms and d.ms[m.id]) and (state.claimFail[m.id] or 0) < os.clock() then
			local ok, prog = pcall(Meta.MilestoneProgress, d, m)
			if ok and type(prog) == "number" and prog >= (m.goal or math.huge) then
				local res, msg = invoke("Claim", "milestone", m.id)
				if res then
					log("milestone claimed: " .. m.id)
				else
					state.claimFail[m.id] = os.clock() + 600
					log("milestone " .. m.id .. ": " .. tostring(msg))
				end
			end
		end
	end
	local q = d.quest
	if type(q) == "table" and not q.bonus and type(q.done) == "table" then
		local all = true
		for _, id in ipairs(MISSIONS) do
			if not q.done[id] then all = false break end
		end
		if all and invoke("Claim", "bonus") then log("mission bonus claimed") end
	end
	if type(d.offline) == "table" and invoke("Claim", "offline") then log("offline reward claimed") end
end

local function bagsTick()
	local d = data()
	if (d.wbBags or 0) > 0 and invoke("WorldBoss", "openbag") then log("world boss bag opened") end
	if (d.lootBags or 0) > 0 and invoke("Guild", "openbag") then log("loot bag opened") end
end

local function hatchTick()
	local d = data()
	local hatched = false
	for _, kind in ipairs({ { "egg", "hatch" }, { "beast", "beast" } }) do
		local n = math.min(Pets.HatchMany or 10, Pets.Eggs(d, kind[1]), Pets.Room(d))
		if n > 0 then
			local res, msg = invoke("Pet", kind[2], n)
			log(res and ("hatched " .. n .. " " .. kind[1]) or ("hatch: " .. tostring(msg)))
			hatched = hatched or res ~= nil
		end
	end
	if hatched and cfg.sellExtras then invoke("Pet", "extras") end
end

local function tavernTick()
	local d, t = data(), Tavern.Now()
	if (d.guild or "") == "" then -- server: "Join a guild to take quests from the board"
		if not state.tavernWarned then log("tavern skipped: needs a guild") state.tavernWarned = true end
		return
	end
	local busy = 0
	for _, r in ipairs(Tavern.Runs(d, t)) do
		if r.left <= 0 then
			local res = invoke("Tavern", "collect", r.slot)
			if res then log("tavern collected " .. r.slot) end
		else
			busy += 1
		end
	end
	local free = Tavern.SlotCount(d) - busy
	if free <= 0 then return end
	local week, re, took = Tavern.Today(d)
	local board = Tavern.Board(LP.UserId, week, re)
	local inTeam = {}
	for _, key in ipairs(d.team or {}) do inTeam[key] = true end
	local pool = {}
	for key in pairs(d.owned or {}) do
		if not inTeam[key] and not Tavern.IsAway(d, key, t) then table.insert(pool, key) end
	end
	for idx, m in ipairs(board) do
		if free <= 0 then break end
		if idx <= Tavern.Count(d) and not (took and took[tostring(idx)]) and #pool >= (m.size or 4) then
			-- shortcut: random parties of spare units, no solver; upgrade if missions stay unsent.
			for _ = 1, 25 do
				local shuffled = table.clone(pool)
				for i = #shuffled, 2, -1 do
					local j = math.random(i)
					shuffled[i], shuffled[j] = shuffled[j], shuffled[i]
				end
				local party = table.move(shuffled, 1, m.size or 4, 1, {})
				local met = Tavern.Met(d, m, party)
				if met and met.all and met.full ~= false then
					if invoke("Tavern", "send", idx, party) then
						log("tavern sent mission " .. idx)
						free -= 1
						for _, k in ipairs(party) do table.remove(pool, table.find(pool, k)) end
					end
					break
				end
			end
		end
	end
end

local function ramenTick()
	local d = data()
	for i = #Ramen.Meals, 1, -1 do
		local id = Ramen.Meals[i].id
		local n = Ramen.MaxCook(d, id) or 0
		if n > 0 and invoke("Ramen", "cook", id, n) then log(("cooked %d %s"):format(n, id)) end
	end
	local meal = d.meal
	if type(meal) == "table" and (meal.untilT or 0) > now() then return end
	for i = #Ramen.Meals, 1, -1 do
		local id = Ramen.Meals[i].id
		if (Ramen.Food(d, id) or 0) >= 1 then
			if invoke("Ramen", "eat", id, false) then log("ate " .. id) end
			return
		end
	end
end

---------------------------------------------------------------- anti-AFK
-- Under Apex, VirtualUser input never reaches UserInputService, so it does not stop the 20-min idle kick.
-- VirtualInputManager key events do, which also resets the game's own AFK-rejoin clock (it would kill this script).
local VIM = game:GetService("VirtualInputManager")
local function nudge()
	VIM:SendKeyEvent(true, Enum.KeyCode.F15, false, game)
	VIM:SendKeyEvent(false, Enum.KeyCode.F15, false, game)
end
table.insert(conns, LP.Idled:Connect(function(t)
	if not cfg.antiAfk then return end
	log(("idle %ds reported, nudging"):format(math.floor(tonumber(t) or 0))) -- should never show if the 60 s nudge works
	pcall(nudge)
end))
task.spawn(function()
	while state.running do
		if cfg.antiAfk then pcall(nudge) end
		task.wait(60)
	end
end)

---------------------------------------------------------------- workers (game identity)
local function loop(every, fn)
	run2(function()
		while state.running do
			local ok, e = pcall(fn)
			if not ok then log("error: " .. tostring(e)) end
			task.wait(every)
		end
	end)
end

loop(2, farmTick)
loop(1.5, function() if cfg.roll or cfg.freeRoll or cfg.applyDupes then rollTick() end end)
loop(20, unitsTick)
loop(30, function()
	if cfg.claim then claimTick() end
	if cfg.openBags then bagsTick() end
	if cfg.hatch then hatchTick() end
	if cfg.tavern then tavernTick() end
	if cfg.ramen then ramenTick() end
end)

---------------------------------------------------------------- UI (VaderUI)
-- Some game functions (Defs.ServerNow and anything using it) leave the calling thread unable to touch
-- UI instances, so the UI thread gets their results from a throwaway thread.
local function offThread(fn)
	local done, ok, result = false, false, nil
	task.spawn(function()
		ok, result = pcall(fn)
		done = true
	end)
	while not done do task.wait() end
	return ok and result or nil
end

local VaderUI = loadstring(game:HttpGet("https://raw.githubusercontent.com/DONUT6599/ddgdhdf/refs/heads/main/VaderUI.lua"))()

local function stop()
	if not state.running then return end
	state.running = false
	for _, c in ipairs(conns) do c:Disconnect() end
	pcall(VaderUI.Destroy, VaderUI)
	_G.VaderHug = nil
end
_G.VaderHug = { stop = stop, cfg = cfg, state = state, ui = VaderUI }

local Window = VaderUI:CreateWindow({ Title = "VaderHug", SubTitle = "Anime Pixel Legends", Theme = "Dark" })

-- Toggle helper: VaderUI fires callbacks on creation, so a callback only acts on a real change.
local function toggle(section, id, title, desc, key, onChange)
	section:AddToggle(id, {
		Title = title, Description = desc, Default = cfg[key],
		Callback = function(v)
			if v == cfg[key] then return end
			cfg[key] = v
			if onChange then onChange(v) end
		end,
	})
end

-- Farm
local Farm = Window:AddTab({ Title = "Farm" })

local diffNames, diffIndex = {}, {}
for i, d in ipairs(Story.Diffs) do
	local n = d.name or ("DIFF " .. i)
	diffNames[i], diffIndex[n] = n, i
end

local S = Farm:AddSection("Story")
toggle(S, "AutoStory", "Auto story", "Plays the next unbeaten stage; the game's story auto chains maps", "story", pushStoryAuto)
S:AddDropdown("StoryDiff", { Title = "Difficulty", Values = diffNames, Default = diffNames[1],
	Callback = function(v) cfg.storyDiff = diffIndex[v] or 1 end })
toggle(S, "StoryRepeat", "Repeat same stage", "Replay one stage for drops instead of advancing", "storyRepeat",
	function() if cfg.story then pushStoryAuto() end end)
S:AddSlider("RetryMin", { Title = "Retry a lost fight after (min)", Description = "Applies to story stages, boss rush, elemental rush and raid", Min = 1, Max = 60, Rounding = 0, Default = cfg.retryMin,
	Callback = function(v) cfg.retryMin = v end })

local Rd = Farm:AddSection("Raid (solo)")
toggle(Rd, "AutoRaid", "Auto raid", "Creates and starts a solo raid; server repeats it while raid auto is on", "raid",
	function(v) setting("raidAuto", v) end)
local raidNames, raidKey = {}, {}
for _, k in ipairs(Raid.List) do
	local b = Raid.Bosses and Raid.Bosses[k]
	local n = (b and b.name or k) .. " [" .. k .. "]"
	table.insert(raidNames, n)
	raidKey[n] = k
end
Rd:AddDropdown("RaidBoss", { Title = "Boss", Values = raidNames, Default = raidNames[1],
	Callback = function(v) cfg.raidBoss = raidKey[v] or Raid.List[1] end })
local raidDiffs = {}
for i, rd in ipairs(Raid.Diffs) do raidDiffs[i] = rd.name or ("DIFF " .. i) end
Rd:AddDropdown("RaidDiff", { Title = "Difficulty", Values = raidDiffs, Default = raidDiffs[1],
	Callback = function(v) cfg.raidDiff = table.find(raidDiffs, v) or 1 end })

local B = Farm:AddSection("Bosses")
toggle(B, "AutoRush", "Auto boss rush", "Starts the rush whenever its 1 h cooldown is over; continues between bosses", "rush",
	function(v) if v then opt("rushAuto", true) end end)
toggle(B, "AutoElem", "Auto elemental rush", "Builds a team of each boss's weak element in team slot 4 and fights while daily wins remain", "elem")
toggle(B, "AutoWB", "Auto world boss", "Joins the world boss when it is up (first hour of every 6 h)", "worldBoss")
toggle(B, "AutoSecret", "Auto accept secret boss", "Game setting: always take the secret boss offer", "secretBoss",
	function(v) opt("sbAuto", v) end)
toggle(B, "LeaveResults", "Skip result screens", "Leave to infinite waves right after a result", "leaveResults")

-- Summon
local Sum = Window:AddTab({ Title = "Summon" })
local bannerNames = offThread(function()
	local names = { "Standard" }
	for id, b in pairs(Defs.BannerById) do
		if Defs.BannerLive(b, now()) then table.insert(names, id) end
	end
	return names
end) or { "Standard" }
local R = Sum:AddSection("Gems")
toggle(R, "AutoRoll", "Auto summon 10x", "Spends gems only (" .. Defs.Roll10Cost .. " per 10x); never Robux gems", "roll")
R:AddDropdown("Banner", { Title = "Banner", Description = "Live banners only", Values = bannerNames, Default = "Standard",
	Callback = function(v) cfg.banner = v end })
R:AddSlider("GemReserve", { Title = "Keep at least (gems)", Min = 0, Max = 100000, Rounding = 0, Default = 0,
	Callback = function(v) cfg.reserve = v end })
toggle(R, "FreeRoll", "Daily free 10x", "Uses the free summon every 24 h", "freeRoll")
toggle(R, "ApplyDupes", "Apply duplicates", "Turns queued dupes into star grades", "applyDupes")

-- Units
local Un = Window:AddTab({ Title = "Units" })
local U = Un:AddSection("Team")
toggle(U, "BestTeam", "Auto best team", "Puts the 4 strongest units (game power formula) in the team; only from infinite waves", "bestTeam")
U:AddButton({ Title = "Set best team now", Description = "One-shot", Callback = function()
	run2(function()
		local team, total = strongest(data())
		if #team > 0 then setTeam(team) log("team set, power " .. math.floor(total)) end
	end)
end })
local L = Un:AddSection("Growth")
toggle(L, "AutoScrolls", "Auto XP scrolls", "Feeds the biggest scrolls to team units below their level cap", "scrolls")
toggle(L, "AutoAwaken", "Auto awaken", "Awakens any unit the game says is ready (costs gems)", "awaken")

-- Rewards
local Rw = Window:AddTab({ Title = "Rewards" })
local C = Rw:AddSection("Claims")
toggle(C, "AutoClaim", "Auto claim", "Daily, missions, achievements, index, bonus, offline (every 30 s)", "claim")
toggle(C, "OpenBags", "Open bags", "World boss and loot bags", "openBags")
C:AddInput("Code", { Title = "Redeem code", Placeholder = "CODE", Finished = true, Callback = function(text)
	if text == "" then return end
	run2(function()
		local res, msg = invoke("Code", text:upper():sub(1, 20))
		log(res and ("code ok: " .. text) or ("code: " .. tostring(msg)))
	end)
end })
C:AddButton({ Title = "Claim group reward", Description = "900 gems once; you must be in the game's Roblox group", Callback = function()
	run2(function()
		local res, msg = invoke("Claim", "group")
		log(res and "group reward claimed" or ("group: " .. tostring(msg)))
	end)
end })
local P = Rw:AddSection("Pets and side systems")
toggle(P, "AutoHatch", "Auto hatch eggs", "Pet eggs and beast eggs while the pet bag has room", "hatch")
toggle(P, "SellExtras", "Sell spare pets", "After hatching, sells extra copies for gems", "sellExtras")
toggle(P, "AutoTavern", "Auto tavern", "Collects finished expeditions and sends spare (non-team) units", "tavern")
toggle(P, "AutoRamen", "Auto ramen", "Cooks every meal it can and eats one when none is active", "ramen")

-- Settings
local St = Window:AddTab({ Title = "Settings" })
local G = St:AddSection("Game")
local maxSpeed = offThread(function() return Defs.MaxSpeed(data()) end) or 2
G:AddSlider("Speed", { Title = "Battle speed", Description = "Starts at the max your account allows", Min = 1, Max = maxSpeed, Rounding = 0, Default = maxSpeed,
	Callback = function(v) if v ~= data().speed then data().speed = v setting("speed", v) end end })
G:AddToggle("AutoSkills", { Title = "Auto ultimates", Description = "Game setting: units fire ultimates and gear on their own",
	Default = data().auto ~= false, Callback = function(v) if v ~= data().auto then data().auto = v setting("auto", v) end end })
G:AddToggle("HideSummon", { Title = "Hide summon animation", Default = (data().opts or {}).hideSummon == true,
	Callback = function(v) if v ~= ((data().opts or {}).hideSummon == true) then opt("hideSummon", v) end end })
local M = St:AddSection("Script")
M:AddToggle("AntiAfk", { Title = "Anti-AFK", Description = "Blocks the idle kick and the game's AFK rejoin (which would stop this script)",
	Default = true, Callback = function(v) cfg.antiAfk = v end })
M:AddButton({ Title = "Stop script", Description = "Disconnect everything and close the window", Callback = stop })

task.spawn(function()
	while state.running do
		if VaderUI.Unloaded then stop() break end -- window closed from VaderUI itself
		task.wait(1)
	end
end)

log("VaderHug loaded")
