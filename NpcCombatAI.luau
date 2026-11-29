-- Connected Discord-GitHub
--!strict

-- server-side combat AI for npcs tagged CombatNpc

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local CollectionService = game:GetService("CollectionService")
local PathfindingService = game:GetService("PathfindingService")
local PhysicsService = game:GetService("PhysicsService")
local Workspace = game:GetService("Workspace")

local NPC_TAG = "CombatNpc" -- CollectionService tag
local NPC_GROUP = "CombatNpcs" -- npcs don't collide with each other
local THINK_INTERVAL = 0.1 -- seconds between decisions per npc

local LOSE_SIGHT_TIME = 3 -- seconds before a lost target is dropped
local CHASE_RANGE_MULT = 1.5 -- range multiplier once already in combat
local FOV_COS = math.cos(math.rad(70)) -- 140 degree FOV, compared against a dot product
local HEARING_RANGE = 8 -- players this close are noticed from behind

local STUCK_SPEED = 1.5 -- studs/s, below this the npc counts as stuck
local STUCK_TIME = 0.8
local PATH_FOLLOW_TIME = 4 -- seconds before a computed path expires
local PATH_REPLAN_DISTANCE = 8 -- replan if the goal moved this far
local WAYPOINT_REACH = 2.5
local MAX_PATHS = 4 -- max concurrent ComputeAsync calls
local PATH_AGENT = { AgentRadius = 2.5, AgentCanJump = true }

local TURN_TIME = 5 -- seconds per attack turn
local CIRCLE_RADIUS = 11
local CIRCLE_SPEED = 0.6 -- rad/s
local CIRCLE_SPACING = math.rad(40) -- min angle between circling npcs

local COMMIT_SHARE = 0.45 -- fraction of the windup spent tracking the target
local AIM_LEAD = 0.5 -- target prediction factor
local CHAIN_CHANCE = 0.6
local HITBOX_WIDTH = 5
local HITBOX_HEIGHT = 6

local HIT_STUN = 0.45
local GUARD_HITS = 3 -- hits within GUARD_WINDOW before blocking
local GUARD_WINDOW = 2
local GUARD_TIME = 1.2
local PARRY_WINDOW = 0.3 -- seconds at the start of a block flagged as Parrying
local BLOCK_REFUND = 0.7 -- health refunded per hit taken while guarding
local SLOW_TIME = 0.5
local SLOW_SPEED = 6

local HOME_REACH = 3
local RESPAWN_TIME = 8

local TELL_COLOR = Color3.fromRGB(255, 140, 60) -- windup highlight
local GUARD_COLOR = Color3.fromRGB(90, 170, 255)

local LOCOMOTION: { [string]: boolean } = { Idle = true, Walk = true, Run = true }
-- optional, ids are read from <Name>Anim attributes
local ANIMATIONS = { "Idle", "Walk", "Run", "Attack1", "Attack2", "Attack3", "Block", "Hurt" }

-- default settings, each can be overridden by a PascalCase attribute
local DEFAULTS = {
	damage = 12,
	aggroRange = 60,
	leashRange = 120,
	attackRange = 6,
	walkSpeed = 10,
	runSpeed = 18,
	windup = 0.45,
	recovery = 0.35,
	cooldown = 1.2,
	comboLength = 3,
	guardChance = 0.5,
}
type Settings = typeof(DEFAULTS)

-- npc states
type State = "Idle" | "Chase" | "Circle" | "Windup" | "Recover" | "Guard" | "Stunned" | "Return"

type Npc = {
	model: Model,
	humanoid: Humanoid,
	root: BasePart,
	facing: Attachment,
	aligner: AlignOrientation, -- handles rotation since AutoRotate is off
	tell: Highlight,
	tellToken: number,
	tracks: { [string]: AnimationTrack },
	locomotion: string?,
	settings: Settings,
	template: Model, -- clean copy used for respawning
	parent: Instance,
	home: CFrame,
	state: State,
	target: Model?,
	lastSeenAt: number,
	lastSeenPosition: Vector3?,
	lastThink: number,
	nextThink: number,
	nextAttack: number,
	recoverUntil: number,
	commitAt: number,
	stunUntil: number,
	guardUntil: number,
	waitingSince: number, -- math.huge when not queued
	combo: number,
	swingId: number, -- incremented to cancel a pending hit
	orbitDirection: number,
	path: { PathWaypoint }?,
	pathIndex: number,
	pathUntil: number,
	pathGoal: Vector3,
	pathPending: boolean,
	stuckFor: number,
	lastPosition: Vector3,
	lastHealth: number, -- used to work out damage taken
	hitTimes: { number },
	connections: { RBXScriptConnection },
}

type Turn = { holder: Npc, endsAt: number } -- which npc may attack each player


local npcs: { [Model]: Npc } = {}
local turns: { [Model]: Turn } = {} -- keyed by character
local pathsRunning = 0

if not PhysicsService:IsCollisionGroupRegistered(NPC_GROUP) then
	PhysicsService:RegisterCollisionGroup(NPC_GROUP)
end
PhysicsService:CollisionGroupSetCollidable(NPC_GROUP, NPC_GROUP, false)

local sightParams = RaycastParams.new()
sightParams.FilterType = Enum.RaycastFilterType.Exclude
sightParams.CollisionGroup = NPC_GROUP -- ignore other npcs
sightParams.RespectCanCollide = true -- ignore non-collidable parts

local hitParams = OverlapParams.new()
hitParams.FilterType = Enum.RaycastFilterType.Include

local function flat(vector: Vector3): Vector3
	return Vector3.new(vector.X, 0, vector.Z)
end

local function readNumber(model: Model, name: string, fallback: number): number
	local value = model:GetAttribute(name)
	if typeof(value) ~= "number" then
		return fallback
	end
	return value
end

local function readSettings(model: Model): Settings
	local comboLength = readNumber(model, "ComboLength", DEFAULTS.comboLength)
	return {
		damage = readNumber(model, "Damage", DEFAULTS.damage),
		aggroRange = readNumber(model, "AggroRange", DEFAULTS.aggroRange),
		leashRange = readNumber(model, "LeashRange", DEFAULTS.leashRange),
		attackRange = readNumber(model, "AttackRange", DEFAULTS.attackRange),
		walkSpeed = readNumber(model, "WalkSpeed", DEFAULTS.walkSpeed),
		runSpeed = readNumber(model, "RunSpeed", DEFAULTS.runSpeed),
		windup = readNumber(model, "Windup", DEFAULTS.windup),
		recovery = readNumber(model, "Recovery", DEFAULTS.recovery),
		cooldown = readNumber(model, "Cooldown", DEFAULTS.cooldown),
		-- integer, at least 1
		comboLength = math.max(1, math.floor(comboLength)),
		guardChance = readNumber(model, "GuardChance", DEFAULTS.guardChance),
	}
end

local function partsOf(model: Model): (Humanoid?, BasePart?)
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	local root = model:FindFirstChild("HumanoidRootPart")
	if not (humanoid and humanoid:IsA("Humanoid") and root and root:IsA("BasePart")) then
		return nil, nil
	end
	return humanoid, root
end

local function livingParts(model: Model?): (Humanoid?, BasePart?)
	if not model or not model.Parent then
		return nil, nil
	end
	local humanoid, root = partsOf(model)
	if not (humanoid and root) or humanoid.Health <= 0 then
		return nil, nil
	end
	return humanoid, root
end

local function setState(npc: Npc, state: State): ()
	if npc.state == state then
		return
	end
	npc.state = state
	-- exposed for other scripts
	npc.model:SetAttribute("NpcState", state)
end

local function face(npc: Npc, point: Vector3): ()
	local direction = flat(point - npc.root.Position)
	-- avoid NaN from .Unit
	if direction.Magnitude < 0.05 then
		return
	end
	npc.aligner.CFrame = CFrame.lookAt(Vector3.zero, direction.Unit)
end

local function aimPoint(npc: Npc, targetRoot: BasePart): Vector3
	local lead = flat(targetRoot.AssemblyLinearVelocity) * npc.settings.windup * AIM_LEAD
	return targetRoot.Position + lead
end

local function stopMoving(npc: Npc): ()
	npc.humanoid:MoveTo(npc.root.Position)
end

local function reclaimPhysics(npc: Npc): ()
	-- another system may give a client ownership during knockback
	if npc.root.Anchored or npc.root:GetNetworkOwner() == nil then
		return
	end
	if npc.root:CanSetNetworkOwnership() then
		npc.root:SetNetworkOwner(nil)
	end
end

local function playTrack(npc: Npc, name: string): ()
	local track = npc.tracks[name]
	if not track then
		return
	end
	if LOCOMOTION[name] then
		if npc.locomotion == name then
			return
		end
		local previous = npc.locomotion and npc.tracks[npc.locomotion]
		if previous then
			previous:Stop(0.2)
		end
		npc.locomotion = name
	end
	track:Play(0.1)
end

local function animatorOf(humanoid: Humanoid): Animator
	local found = humanoid:FindFirstChildOfClass("Animator")
	if found and found:IsA("Animator") then
		return found
	end
	local animator = Instance.new("Animator")
	animator.Parent = humanoid
	return animator
end

local function loadTracks(npc: Npc): ()
	local animator = animatorOf(npc.humanoid)
	for _, name in ANIMATIONS do
		local id = npc.model:GetAttribute(name .. "Anim")
		if typeof(id) ~= "string" then
			continue
		end
		local animation = Instance.new("Animation")
		animation.AnimationId = id
		local track = animator:LoadAnimation(animation)
		-- attacks play over the movement anims
		track.Priority = if LOCOMOTION[name]
			then Enum.AnimationPriority.Movement
			else Enum.AnimationPriority.Action
		track.Looped = LOCOMOTION[name] == true
		npc.tracks[name] = track
	end
end

local function showTell(npc: Npc, color: Color3?, duration: number): ()
	-- one Highlight per rig, Roblox only renders 31 at once
	npc.tellToken += 1
	local token = npc.tellToken
	if not color then
		npc.tell.Enabled = false
		return
	end
	npc.tell.FillColor = color
	npc.tell.OutlineColor = color
	npc.tell.Enabled = true
	task.delay(duration, function()
		if npc.tellToken == token then
			npc.tell.Enabled = false
		end
	end)
end

local function hasLineOfSight(npc: Npc, character: Model, targetRoot: BasePart): boolean
	sightParams.FilterDescendantsInstances = { npc.model, character }
	local origin = npc.root.Position + Vector3.new(0, 1.5, 0) -- eye height
	return Workspace:Raycast(origin, targetRoot.Position - origin, sightParams) == nil
end

local function canSpot(npc: Npc, character: Model, targetRoot: BasePart, range: number): boolean
	local offset = targetRoot.Position - npc.root.Position
	local distance = offset.Magnitude
	if distance > range then
		return false
	end

	local ground = flat(offset)
	-- skip the FOV check when the offset is vertical
	if distance > HEARING_RANGE and ground.Magnitude > 0.05 then
		local facing = flat(npc.root.CFrame.LookVector).Unit
		if ground.Unit:Dot(facing) < FOV_COS then
			return false
		end
	end
	return hasLineOfSight(npc, character, targetRoot)
end

local function nearestTarget(npc: Npc): Model?
	local best: Model? = nil
	local bestDistance = math.huge
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local _, targetRoot = livingParts(character)
		if not (character and targetRoot) then
			continue
		end
		local distance = (targetRoot.Position - npc.root.Position).Magnitude
		local range = npc.settings.aggroRange
		if distance < bestDistance and canSpot(npc, character, targetRoot, range) then
			best, bestDistance = character, distance
		end
	end
	return best
end

local function creatorOf(npc: Npc): Model?
	-- classic tools tag the victim with a creator ObjectValue
	local tag = npc.humanoid:FindFirstChild("creator")
	if not (tag and tag:IsA("ObjectValue")) then
		return nil
	end
	local player = tag.Value
	if not (player and player:IsA("Player")) then
		return nil
	end
	return player.Character
end

local function releaseTurns(npc: Npc): ()
	for target, turn in turns do
		if turn.holder == npc then
			turns[target] = nil
		end
	end
end

local function setTarget(npc: Npc, target: Model?, now: number): ()
	if npc.target == target then
		return
	end
	releaseTurns(npc)
	npc.target = target
	npc.waitingSince = math.huge
	npc.lastSeenAt = now
	local _, targetRoot = livingParts(target)
	npc.lastSeenPosition = if targetRoot then targetRoot.Position else nil
end

local function holds(npc: Npc, target: Model): boolean
	return npcs[npc.model] == npc and npc.target == target and npc.humanoid.Health > 0
end

local function longestWaiter(target: Model, skip: Npc?): Npc?
	local best: Npc? = nil
	for _, other in npcs do
		local waitedLonger = not best or other.waitingSince < best.waitingSince
		if other ~= skip and holds(other, target) and waitedLonger then
			best = other
		end
	end
	return best
end

local function currentTurn(npc: Npc, target: Model, now: number): Turn
	local turn = turns[target]
	if turn and holds(turn.holder, target) then
		return turn
	end
	-- holder is gone, give the turn to the longest waiter
	local fresh: Turn = { holder = longestWaiter(target) or npc, endsAt = now + TURN_TIME }
	turns[target] = fresh
	return fresh
end

-- one attacker per target, the rest circle until their turn
local function hasTurn(npc: Npc, target: Model, now: number): boolean
	local turn = currentTurn(npc, target, now)
	if turn.holder ~= npc and now >= turn.endsAt and turn.holder.state ~= "Windup" then
		local nextUp = longestWaiter(target, turn.holder)
		if nextUp then
			turn.holder.waitingSince = now
			turn.holder = nextUp
		end
		turn.endsAt = now + TURN_TIME
	end
	if turn.holder == npc then
		npc.waitingSince = math.huge
		return true
	end
	if npc.waitingSince == math.huge then
		npc.waitingSince = now
	end
	return false
end

local function requestPath(npc: Npc, goal: Vector3): ()
	-- one request per npc plus a global cap
	if npc.pathPending or pathsRunning >= MAX_PATHS then
		return
	end
	npc.pathPending = true
	pathsRunning += 1

	-- ComputeAsync yields
	task.spawn(function()
		local path = PathfindingService:CreatePath(PATH_AGENT)
		local ok = pcall(path.ComputeAsync, path, npc.root.Position, goal)
		pathsRunning -= 1
		npc.pathPending = false
		if not ok or path.Status ~= Enum.PathStatus.Success or npcs[npc.model] ~= npc then
			return
		end
		npc.path = path:GetWaypoints()
		npc.pathIndex = 2 -- waypoint 1 is the start position
		npc.pathUntil = os.clock() + PATH_FOLLOW_TIME
		npc.pathGoal = goal
	end)
end

local function followPath(npc: Npc, now: number): boolean
	local path = npc.path
	if not path or now > npc.pathUntil then
		npc.path = nil
		return false
	end
	local waypoint = path[npc.pathIndex]
	if waypoint and flat(waypoint.Position - npc.root.Position).Magnitude < WAYPOINT_REACH then
		npc.pathIndex += 1
		waypoint = path[npc.pathIndex]
	end
	if not waypoint then
		npc.path = nil
		return false
	end
	if waypoint.Action == Enum.PathWaypointAction.Jump then
		npc.humanoid.Jump = true
	end
	npc.humanoid:MoveTo(waypoint.Position)
	face(npc, waypoint.Position)
	return true
end

-- move directly, fall back to pathfinding when stuck
local function walkTo(npc: Npc, goal: Vector3, speed: number, now: number, dt: number): ()
	npc.humanoid.WalkSpeed = speed
	playTrack(npc, if speed > npc.settings.walkSpeed then "Run" else "Walk")
	if npc.path and (goal - npc.pathGoal).Magnitude > PATH_REPLAN_DISTANCE then
		npc.path = nil
	end
	if not followPath(npc, now) then
		npc.humanoid:MoveTo(goal)
		face(npc, goal)
	end

	-- speed over the think interval
	local moved = flat(npc.root.Position - npc.lastPosition).Magnitude / math.max(dt, 1e-3)
	npc.lastPosition = npc.root.Position
	if moved >= STUCK_SPEED or npc.path then
		npc.stuckFor = 0
		return
	end
	npc.stuckFor += dt
	if npc.stuckFor >= STUCK_TIME then
		npc.stuckFor = 0
		requestPath(npc, goal)
	end
end

local function slowPlayer(humanoid: Humanoid): ()
	-- slow instead of knockback, the client owns its character physics
	if humanoid:GetAttribute("BaseWalkSpeed") == nil then
		humanoid:SetAttribute("BaseWalkSpeed", humanoid.WalkSpeed)
	end
	humanoid.WalkSpeed = SLOW_SPEED
	local stamp = os.clock()
	humanoid:SetAttribute("SlowedAt", stamp)
	task.delay(SLOW_TIME, function()
		if humanoid:GetAttribute("SlowedAt") ~= stamp then
			return
		end
		local base = humanoid:GetAttribute("BaseWalkSpeed")
		if typeof(base) == "number" then
			humanoid.WalkSpeed = base
		end
		humanoid:SetAttribute("BaseWalkSpeed", nil)
		humanoid:SetAttribute("SlowedAt", nil)
	end)
end

local function hitCharacter(npc: Npc, character: Model, humanoid: Humanoid): ()
	-- optional HitRelay lets another combat system apply the hit
	local relay = script:FindFirstChild("HitRelay")
	if relay and relay:IsA("BindableEvent") then
		relay:Fire(npc.model, character, npc.settings.damage, npc.combo)
		return
	end
	humanoid:TakeDamage(npc.settings.damage) -- TakeDamage respects ForceFields
	slowPlayer(humanoid)
end

local function playerCharacters(): { Instance }
	local characters: { Instance } = {}
	for _, player in Players:GetPlayers() do
		if player.Character then
			table.insert(characters, player.Character)
		end
	end
	return characters
end

local function landSwing(npc: Npc, now: number): ()
	local settings = npc.settings
	local boxCFrame = npc.root.CFrame * CFrame.new(0, 0, -settings.attackRange / 2)
	local boxSize = Vector3.new(HITBOX_WIDTH, HITBOX_HEIGHT, settings.attackRange)
	hitParams.FilterDescendantsInstances = playerCharacters()
	-- hitbox query at the hit frame
	local struck: { [Model]: boolean } = {}
	for _, part in Workspace:GetPartBoundsInBox(boxCFrame, boxSize, hitParams) do
		local character = part:FindFirstAncestorOfClass("Model")
		-- hit each character once
		if not (character and character:IsA("Model")) or struck[character] then
			continue
		end
		struck[character] = true
		local humanoid = livingParts(character)
		if humanoid then
			hitCharacter(npc, character, humanoid)
		end
	end

	setState(npc, "Recover")
	npc.recoverUntil = now + settings.recovery
	local chained = npc.combo < settings.comboLength and math.random() < CHAIN_CHANCE
	if not chained then
		npc.combo = 0
	end
	-- randomised cooldown
	local rest = if chained then 0 else settings.cooldown * (0.8 + math.random() * 0.4)
	npc.nextAttack = npc.recoverUntil + rest
end

local function startSwing(npc: Npc, targetRoot: BasePart, now: number): ()
	local settings = npc.settings
	npc.combo = npc.combo % settings.comboLength + 1
	npc.swingId += 1
	local swingId = npc.swingId
	setState(npc, "Windup")
	stopMoving(npc)
	playTrack(npc, "Idle")
	face(npc, aimPoint(npc, targetRoot))
	npc.commitAt = now + settings.windup * COMMIT_SHARE
	showTell(npc, TELL_COLOR, settings.windup)
	playTrack(npc, "Attack" .. npc.combo)
	task.delay(settings.windup, function()
		-- cancelled if interrupted or removed during the windup
		if npc.swingId ~= swingId or npc.state ~= "Windup" or npcs[npc.model] ~= npc then
			return
		end
		landSwing(npc, os.clock())
	end)
end

local function interrupt(npc: Npc, state: State): ()
	npc.swingId += 1
	npc.combo = 0
	npc.model:SetAttribute("Blocking", false)
	npc.model:SetAttribute("Parrying", false)
	showTell(npc, nil, 0)
	stopMoving(npc)
	playTrack(npc, "Idle")
	setState(npc, state)
end

local function raiseGuard(npc: Npc, now: number): ()
	interrupt(npc, "Guard")
	npc.guardUntil = now + GUARD_TIME
	-- read by external combat systems
	npc.model:SetAttribute("Blocking", true)
	npc.model:SetAttribute("Parrying", true)
	showTell(npc, GUARD_COLOR, GUARD_TIME)
	playTrack(npc, "Block")
	table.clear(npc.hitTimes)
end

local function countRecentHits(npc: Npc, now: number): number
	-- iterate backwards while removing
	for index = #npc.hitTimes, 1, -1 do
		if now - npc.hitTimes[index] > GUARD_WINDOW then
			table.remove(npc.hitTimes, index)
		end
	end
	return #npc.hitTimes
end

-- damage reactions: block refund, retarget, guard or flinch
local function onHealthChanged(npc: Npc): ()
	-- read Health directly, deferred events can batch changes
	local health = npc.humanoid.Health
	local lost = npc.lastHealth - health
	npc.lastHealth = health
	-- no reactions while returning home, the damage itself still applies
	if lost <= 0 or health <= 0 or npc.state == "Return" then
		return
	end

	local now = os.clock()
	if now < npc.guardUntil then
		-- the refund fires HealthChanged again as a gain
		npc.humanoid.Health = math.min(npc.humanoid.MaxHealth, health + lost * BLOCK_REFUND)
		npc.lastHealth = npc.humanoid.Health
		return
	end
	local attacker = creatorOf(npc)
	if attacker then
		setTarget(npc, attacker, now)
	end
	table.insert(npc.hitTimes, now)
	if countRecentHits(npc, now) >= GUARD_HITS and math.random() < npc.settings.guardChance then
		raiseGuard(npc, now)
		return
	end
	interrupt(npc, "Stunned")
	npc.stunUntil = now + HIT_STUN
	playTrack(npc, "Hurt")
end

-- orbit the target, spaced apart from other circling npcs
local function circle(npc: Npc, targetRoot: BasePart, dt: number): ()
	local center = targetRoot.Position
	local offset = flat(npc.root.Position - center)
	local angle = if offset.Magnitude > 0.1
		then math.atan2(offset.Z, offset.X)
		else math.random() * 2 * math.pi
	angle += npc.orbitDirection * CIRCLE_SPEED * dt

	for _, other in npcs do
		if other == npc or other.target ~= npc.target or other.state ~= "Circle" then
			continue
		end
		local theirs = flat(other.root.Position - center)
		-- signed angle difference in [-pi, pi]
		local gap = (angle - math.atan2(theirs.Z, theirs.X) + math.pi) % (2 * math.pi) - math.pi
		if math.abs(gap) < CIRCLE_SPACING then
			-- each npc corrects half of the overlap
			angle += (if gap >= 0 then 1 else -1) * (CIRCLE_SPACING - math.abs(gap)) * 0.5
		end
	end
	setState(npc, "Circle")
	npc.humanoid.WalkSpeed = npc.settings.walkSpeed
	npc.humanoid:MoveTo(center + Vector3.new(math.cos(angle), 0, math.sin(angle)) * CIRCLE_RADIUS)
	face(npc, center)
	playTrack(npc, "Walk")
end

local function keepTarget(npc: Npc, now: number): (Model?, BasePart?)
	local target = npc.target
	local _, targetRoot = livingParts(target)
	if not (target and targetRoot) then
		setTarget(npc, nil, now)
		return nil, nil
	end
	if canSpot(npc, target, targetRoot, npc.settings.aggroRange * CHASE_RANGE_MULT) then
		npc.lastSeenAt = now
		npc.lastSeenPosition = targetRoot.Position
	elseif now - npc.lastSeenAt > LOSE_SIGHT_TIME then
		setTarget(npc, nil, now)
		return nil, nil
	end
	return target, targetRoot
end

local function goHome(npc: Npc, now: number, dt: number): ()
	if flat(npc.root.Position - npc.home.Position).Magnitude > HOME_REACH then
		walkTo(npc, npc.home.Position, npc.settings.walkSpeed, now, dt)
		return
	end
	if npc.state == "Idle" then
		return
	end
	-- full heal after returning from a leash reset
	if npc.state == "Return" then
		npc.humanoid.Health = npc.humanoid.MaxHealth
		npc.lastHealth = npc.humanoid.Health
	end
	stopMoving(npc)
	npc.aligner.CFrame = npc.home.Rotation
	setState(npc, "Idle")
	playTrack(npc, "Idle")
end

local function fight(npc: Npc, target: Model, targetRoot: BasePart, now: number, dt: number): ()
	if not hasTurn(npc, target, now) then
		circle(npc, targetRoot, dt)
		return
	end

	setState(npc, "Chase")
	-- chase the last seen position when line of sight is lost
	local seen = now - npc.lastSeenAt < THINK_INTERVAL * 2
	local goal = if seen then targetRoot.Position else npc.lastSeenPosition or targetRoot.Position
	local distance = flat(targetRoot.Position - npc.root.Position).Magnitude
	if seen and distance <= npc.settings.attackRange then
		if now >= npc.nextAttack then
			startSwing(npc, targetRoot, now)
			return
		end
		stopMoving(npc)
		face(npc, targetRoot.Position)
		playTrack(npc, "Idle")
		return
	end
	walkTo(npc, goal, npc.settings.runSpeed, now, dt)
end

-- main decision function, runs every THINK_INTERVAL
local function think(npc: Npc, now: number, dt: number): ()
	-- external stun from another system
	if npc.model:GetAttribute("Stunned") == true then
		if npc.state ~= "Stunned" and npc.state ~= "Return" then
			interrupt(npc, "Stunned")
		end
		return
	end
	reclaimPhysics(npc)
	local state = npc.state
	if state == "Stunned" and now < npc.stunUntil then
		return
	end
	if state == "Guard" then
		if now < npc.guardUntil then
			npc.model:SetAttribute("Parrying", now < npc.guardUntil - GUARD_TIME + PARRY_WINDOW)
			local _, targetRoot = livingParts(npc.target)
			if targetRoot then
				face(npc, targetRoot.Position)
			end
			return
		end
		npc.model:SetAttribute("Blocking", false)
		npc.model:SetAttribute("Parrying", false)
		setState(npc, "Recover")
	end
	if state == "Windup" then
		local _, targetRoot = livingParts(npc.target)
		if targetRoot and now < npc.commitAt then
			face(npc, aimPoint(npc, targetRoot))
		end
		return
	end
	if state == "Recover" and now < npc.recoverUntil then
		return
	end
	-- ignore players until home
	if state == "Return" then
		goHome(npc, now, dt)
		return
	end

	if flat(npc.root.Position - npc.home.Position).Magnitude > npc.settings.leashRange then
		setTarget(npc, nil, now)
		setState(npc, "Return")
		return
	end
	local target, targetRoot = keepTarget(npc, now)
	if not target then
		setTarget(npc, nearestTarget(npc), now)
		target = npc.target
		local _, spottedRoot = livingParts(target)
		targetRoot = spottedRoot
	end
	if target and targetRoot then
		fight(npc, target, targetRoot, now, dt)
		return
	end
	goHome(npc, now, dt)
end

local function unregister(npc: Npc): ()
	-- called on death, untag and removal, only the first call runs
	if npcs[npc.model] ~= npc then
		return
	end
	npcs[npc.model] = nil
	for _, connection in npc.connections do
		connection:Disconnect()
	end
	npc.tell:Destroy()
	npc.aligner:Destroy()
	npc.facing:Destroy()
	releaseTurns(npc)
end

local function respawnLater(npc: Npc): ()
	unregister(npc)
	task.delay(RESPAWN_TIME, function()
		npc.model:Destroy()
		-- the clone keeps the tag, so it registers again when parented
		local fresh = npc.template:Clone()
		fresh.Parent = npc.parent
	end)
end

local function makeAligner(root: BasePart, rotation: CFrame): (Attachment, AlignOrientation)
	local attachment = Instance.new("Attachment")
	attachment.Name = "NpcFacing"
	attachment.Parent = root

	local aligner = Instance.new("AlignOrientation")
	aligner.Mode = Enum.OrientationAlignmentMode.OneAttachment
	aligner.Attachment0 = attachment
	aligner.MaxTorque = 1e6
	aligner.Responsiveness = 25
	aligner.CFrame = rotation
	aligner.Parent = root
	return attachment, aligner
end

local function makeTell(model: Model): Highlight
	local tell = Instance.new("Highlight")
	tell.Name = "NpcTell"
	tell.FillTransparency = 0.8
	tell.DepthMode = Enum.HighlightDepthMode.Occluded
	tell.Enabled = false
	tell.Parent = model
	return tell
end

local function register(instance: Instance): ()
	-- only rigs inside Workspace
	if not instance:IsA("Model") or npcs[instance] or not instance:IsDescendantOf(Workspace) then
		return
	end
	local humanoid, root = partsOf(instance)
	local parent = instance.Parent
	if not (humanoid and root and parent) then
		return
	end
	-- clone before modifying the rig
	local template = instance:Clone()
	for _, part in instance:GetDescendants() do
		if part:IsA("BasePart") then
			part.CollisionGroup = NPC_GROUP
		end
	end
	-- server owns npc physics
	if root:CanSetNetworkOwnership() then
		root:SetNetworkOwner(nil)
	end
	humanoid.AutoRotate = false
	local home = root.CFrame
	local facing, aligner = makeAligner(root, home.Rotation)
	local npc: Npc = {
		model = instance,
		humanoid = humanoid,
		root = root,
		facing = facing,
		aligner = aligner,
		tell = makeTell(instance),
		tellToken = 0,
		tracks = {},
		settings = readSettings(instance),
		template = template,
		parent = parent,
		home = home,
		state = "Idle",
		lastSeenAt = 0,
		lastThink = os.clock(),
		-- stagger the first think
		nextThink = os.clock() + math.random() * THINK_INTERVAL,
		nextAttack = 0,
		recoverUntil = 0,
		commitAt = 0,
		stunUntil = 0,
		guardUntil = 0,
		waitingSince = math.huge,
		combo = 0,
		swingId = 0,
		orbitDirection = if math.random() < 0.5 then -1 else 1,
		pathIndex = 0,
		pathUntil = 0,
		pathGoal = root.Position,
		pathPending = false,
		stuckFor = 0,
		lastPosition = root.Position,
		lastHealth = humanoid.Health,
		hitTimes = {},
		connections = {},
	}
	humanoid.WalkSpeed = npc.settings.walkSpeed
	instance:SetAttribute("NpcState", npc.state)
	loadTracks(npc)
	playTrack(npc, "Idle")

	-- covers any damage source
	table.insert(npc.connections, humanoid.HealthChanged:Connect(function()
		onHealthChanged(npc)
	end))
	table.insert(npc.connections, humanoid.Died:Connect(function()
		respawnLater(npc)
	end))
	table.insert(npc.connections, instance.AncestryChanged:Connect(function()
		if not instance:IsDescendantOf(Workspace) then
			unregister(npc)
		end
	end))
	npcs[instance] = npc
end

-- single Heartbeat loop for all npcs
RunService.Heartbeat:Connect(function()
	local now = os.clock()
	for _, npc in npcs do
		if now < npc.nextThink then
			continue
		end
		local dt = now - npc.lastThink
		npc.lastThink = now
		npc.nextThink = now + THINK_INTERVAL
		think(npc, now, dt)
	end
end)

local function watchPlayer(player: Player): ()
	player.CharacterRemoving:Connect(function(character: Model)
		turns[character] = nil
	end)
end

Players.PlayerAdded:Connect(watchPlayer)
for _, player in Players:GetPlayers() do
	watchPlayer(player)
end

CollectionService:GetInstanceAddedSignal(NPC_TAG):Connect(register)
CollectionService:GetInstanceRemovedSignal(NPC_TAG):Connect(function(instance: Instance)
	if not instance:IsA("Model") then
		return
	end
	local npc = npcs[instance]
	if npc then
		unregister(npc)
	end
end)
-- rigs that exist before this script runs
for _, instance in CollectionService:GetTagged(NPC_TAG) do
	task.spawn(register, instance)
end
