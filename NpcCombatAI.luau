-- Connected Discord-GitHub
--!strict

-- server side npc combat: tagged rigs duel players one at a time, then walk home when dragged off

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local CollectionService = game:GetService("CollectionService")
local PathfindingService = game:GetService("PathfindingService")
local PhysicsService = game:GetService("PhysicsService")
local Workspace = game:GetService("Workspace")

local NPC_TAG = "CombatNpc" -- a level designer opts a rig in with this tag, no hardcoded folders
local NPC_GROUP = "CombatNpcs" -- own collision group, a pack walks through itself, no jamming
local THINK_INTERVAL = 0.1 -- 10 decisions a second still reads as instant and keeps big camps cheap

local LOSE_SIGHT_TIME = 3 -- seconds it keeps hunting the last spot it saw you before giving up
local CHASE_RANGE_MULT = 1.5 -- sight range once fighting, stepping 1 stud out won't shake it
local FOV_COS = math.cos(math.rad(70)) -- 140 degree view cone, as a cosine to compare against a dot
local HEARING_RANGE = 8 -- closer than this it notices you even from behind

local STUCK_SPEED = 1.5 -- studs/s, walking slower than this means it's pushing into a wall
local STUCK_TIME = 0.8
local PATH_FOLLOW_TIME = 4 -- paths go stale quickly, the target doesn't stand still
local PATH_REPLAN_DISTANCE = 8 -- the goal moved this far since the path was made: drop it
local WAYPOINT_REACH = 2.5
local MAX_PATHS = 4 -- ComputeAsync is the expensive call, cap how many run at once
local PATH_AGENT = { AgentRadius = 2.5, AgentCanJump = true } -- wider than R6, corners won't snag

local TURN_TIME = 5 -- seconds one npc keeps the turn before the longest waiter takes over
local CIRCLE_RADIUS = 11
local CIRCLE_SPEED = 0.6 -- radians per second
local CIRCLE_SPACING = math.rad(40) -- smallest gap two waiters keep on the circle

local COMMIT_SHARE = 0.45 -- tracks you for the first 45% of a windup, after that sidesteps work
local AIM_LEAD = 0.5 -- aims at half of the distance you'll cover before the hit lands
local CHAIN_CHANCE = 0.6
local HITBOX_WIDTH = 5
local HITBOX_HEIGHT = 6 -- tall enough to still catch someone mid jump

local HIT_STUN = 0.45
local GUARD_HITS = 3 -- hits inside GUARD_WINDOW before it may raise a block
local GUARD_WINDOW = 2
local GUARD_TIME = 1.2
local PARRY_WINDOW = 0.3 -- the opening part of a block other systems can treat as a parry
local BLOCK_REFUND = 0.7 -- standalone mode only: share of a blocked hit it gets back
local SLOW_TIME = 0.5
local SLOW_SPEED = 6

local HOME_REACH = 3
local RESPAWN_TIME = 8

local TELL_COLOR = Color3.fromRGB(255, 140, 60) -- windup outline, the player's cue to dodge
local GUARD_COLOR = Color3.fromRGB(90, 170, 255)

local LOCOMOTION: { [string]: boolean } = { Idle = true, Walk = true, Run = true }
-- all optional, the id lives in a <Name>Anim attribute on the rig (Attack1Anim and so on)
local ANIMATIONS = { "Idle", "Walk", "Run", "Attack1", "Attack2", "Attack3", "Block", "Hurt" }

-- per rig tuning, any of these can be overridden by an attribute of the same name in PascalCase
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

-- typo'd state names fail the type check instead of quietly never matching
type State = "Idle" | "Chase" | "Circle" | "Windup" | "Recover" | "Guard" | "Stunned" | "Return"

type Npc = {
	model: Model,
	humanoid: Humanoid,
	root: BasePart,
	facing: Attachment,
	aligner: AlignOrientation, -- turns it with AutoRotate off, so it can strafe and still face you
	tell: Highlight,
	tellToken: number,
	tracks: { [string]: AnimationTrack },
	locomotion: string?,
	settings: Settings,
	template: Model, -- untouched copy that respawns are cloned from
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
	waitingSince: number, -- math.huge while it isn't queued for a turn
	combo: number,
	swingId: number, -- bump it to cancel the hit startSwing has queued
	orbitDirection: number,
	path: { PathWaypoint }?,
	pathIndex: number,
	pathUntil: number,
	pathGoal: Vector3,
	pathPending: boolean,
	stuckFor: number,
	lastPosition: Vector3,
	lastHealth: number, -- HealthChanged gives no old value, the difference is worked out from this
	hitTimes: { number },
	connections: { RBXScriptConnection },
}

type Turn = { holder: Npc, endsAt: number } -- one per player being fought, only the holder swings


local npcs: { [Model]: Npc } = {}
local turns: { [Model]: Turn } = {} -- keyed by the player's character
local pathsRunning = 0

-- RegisterCollisionGroup throws if the name is already taken
if not PhysicsService:IsCollisionGroupRegistered(NPC_GROUP) then
	PhysicsService:RegisterCollisionGroup(NPC_GROUP)
end
PhysicsService:CollisionGroupSetCollidable(NPC_GROUP, NPC_GROUP, false)

-- one shared params object, hasLineOfSight only swaps its filter list per check
local sightParams = RaycastParams.new()
sightParams.FilterType = Enum.RaycastFilterType.Exclude
sightParams.CollisionGroup = NPC_GROUP -- the ray acts like an npc body and passes through the pack
sightParams.RespectCanCollide = true -- effects and other non solid parts never hide a player

local hitParams = OverlapParams.new()
-- only characters get listed, map parts are never checked
hitParams.FilterType = Enum.RaycastFilterType.Include

local function flat(vector: Vector3): Vector3
	-- ranges and facing are measured on the ground plane, slopes and jumps would skew them
	return Vector3.new(vector.X, 0, vector.Z)
end

local function readNumber(model: Model, name: string, fallback: number): number
	local value = model:GetAttribute(name)
	-- a missing or mistyped attribute falls back to the default instead of breaking the rig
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
		-- whole and at least 1, startSwing cycles the combo with a modulo of it
		comboLength = math.max(1, math.floor(comboLength)),
		guardChance = readNumber(model, "GuardChance", DEFAULTS.guardChance),
	}
end

local function partsOf(model: Model): (Humanoid?, BasePart?)
	local humanoid = model:FindFirstChildOfClass("Humanoid")
	local root = model:FindFirstChild("HumanoidRootPart")
	-- needs both: the Humanoid walks it, the root carries the aligner and the physics owner
	if not (humanoid and humanoid:IsA("Humanoid") and root and root:IsA("BasePart")) then
		return nil, nil
	end
	return humanoid, root
end

local function livingParts(model: Model?): (Humanoid?, BasePart?)
	-- a removed character keeps its lua reference but loses its parent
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
	-- other scripts (effects, ui, a combat bridge) can listen to this instead of polling
	npc.model:SetAttribute("NpcState", state)
end

local function face(npc: Npc, point: Vector3): ()
	local direction = flat(point - npc.root.Position)
	-- right on top of the point there's no direction, and .Unit of a zero vector is NaN
	if direction.Magnitude < 0.05 then
		return
	end
	npc.aligner.CFrame = CFrame.lookAt(Vector3.zero, direction.Unit)
end

local function aimPoint(npc: Npc, targetRoot: BasePart): Vector3
	-- leads a running target, keeping a straight line won't dodge every swing
	local lead = flat(targetRoot.AssemblyLinearVelocity) * npc.settings.windup * AIM_LEAD
	return targetRoot.Position + lead
end

local function stopMoving(npc: Npc): ()
	-- MoveTo its own spot ends the walk without touching velocity
	npc.humanoid:MoveTo(npc.root.Position)
end

local function reclaimPhysics(npc: Npc): ()
	-- knockback from another system can hand the body to a client, the server takes it back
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
		-- idle/walk/run swap with each other and never restart while already playing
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
	-- tracks played through a server side Animator replicate to every client
	local found = humanoid:FindFirstChildOfClass("Animator")
	if found and found:IsA("Animator") then
		return found
	end
	local animator = Instance.new("Animator") -- hand built rigs often come without one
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
		-- loaded once here, loading on every swing would pile up tracks
		local track = animator:LoadAnimation(animation)
		-- Action beats Movement, a swing plays over the walk cycle instead of fighting it
		track.Priority = if LOCOMOTION[name]
			then Enum.AnimationPriority.Movement
			else Enum.AnimationPriority.Action
		track.Looped = LOCOMOTION[name] == true
		npc.tracks[name] = track
	end
end

local function showTell(npc: Npc, color: Color3?, duration: number): ()
	-- one Highlight per rig that gets toggled, roblox only draws 31 of them at once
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
		-- a newer tell owns the highlight now, leave it alone
		if npc.tellToken == token then
			npc.tell.Enabled = false
		end
	end)
end

local function hasLineOfSight(npc: Npc, character: Model, targetRoot: BasePart): boolean
	sightParams.FilterDescendantsInstances = { npc.model, character }
	local origin = npc.root.Position + Vector3.new(0, 1.5, 0) -- eye level, low cover can't hide you
	return Workspace:Raycast(origin, targetRoot.Position - origin, sightParams) == nil
end

local function canSpot(npc: Npc, character: Model, targetRoot: BasePart, range: number): boolean
	local offset = targetRoot.Position - npc.root.Position
	local distance = offset.Magnitude
	-- distance first, it's much cheaper than the raycast
	if distance > range then
		return false
	end

	local ground = flat(offset)
	-- straight above it the ground offset is zero, that case counts as in view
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
		local _, targetRoot = livingParts(character) -- skips anyone loading in or dead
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
	-- classic tools tag the humanoid they hit with a "creator" ObjectValue pointing at the player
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
	-- a turn stuck on a dead or distracted npc would leave every waiter circling forever
	for target, turn in turns do
		if turn.holder == npc then
			turns[target] = nil -- luau allows clearing keys mid iteration
		end
	end
end

local function setTarget(npc: Npc, target: Model?, now: number): ()
	if npc.target == target then
		return
	end
	-- whatever queue it stood in was for the old target, its place there means nothing now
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
	-- the holder died, switched target or despawned: queue first, the asking npc if it's alone
	local fresh: Turn = { holder = longestWaiter(target) or npc, endsAt = now + TURN_TIME }
	turns[target] = fresh
	return fresh
end

-- the holder swings, the rest circle, after TURN_TIME the longest waiter takes over
local function hasTurn(npc: Npc, target: Model, now: number): boolean
	local turn = currentTurn(npc, target, now)
	if turn.holder ~= npc and now >= turn.endsAt and turn.holder.state ~= "Windup" then
		local nextUp = longestWaiter(target, turn.holder)
		if nextUp then
			turn.holder.waitingSince = now -- back of the line
			turn.holder = nextUp
		end
		turn.endsAt = now + TURN_TIME
	end
	if turn.holder == npc then
		npc.waitingSince = math.huge
		return true
	end
	-- stamped once, re-stamping every think would reset its place in the queue
	if npc.waitingSince == math.huge then
		npc.waitingSince = now
	end
	return false
end

local function requestPath(npc: Npc, goal: Vector3): ()
	-- one request per npc and a shared cap, a pack stuck behind one wall can't flood the pathfinder
	if npc.pathPending or pathsRunning >= MAX_PATHS then
		return
	end
	npc.pathPending = true
	pathsRunning += 1

	-- ComputeAsync yields, its own thread keeps the heartbeat loop from waiting on it
	task.spawn(function()
		local path = PathfindingService:CreatePath(PATH_AGENT)
		-- navmesh edge cases can throw, it just keeps walking straight then
		local ok = pcall(path.ComputeAsync, path, npc.root.Position, goal)
		pathsRunning -= 1
		npc.pathPending = false
		if not ok or path.Status ~= Enum.PathStatus.Success or npcs[npc.model] ~= npc then
			return
		end
		npc.path = path:GetWaypoints()
		npc.pathIndex = 2 -- waypoint 1 is where it already stands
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
	-- close enough to this one, move the index to the next
	if waypoint and flat(waypoint.Position - npc.root.Position).Magnitude < WAYPOINT_REACH then
		npc.pathIndex += 1
		waypoint = path[npc.pathIndex]
	end
	if not waypoint then
		npc.path = nil
		return false
	end
	-- the pathfinder flags ledges it planned to jump
	if waypoint.Action == Enum.PathWaypointAction.Jump then
		npc.humanoid.Jump = true
	end
	npc.humanoid:MoveTo(waypoint.Position)
	face(npc, waypoint.Position)
	return true
end

-- straight line by default, a computed path only once it has been stuck for STUCK_TIME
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

	-- measured over the whole think gap, one frame of movement is far too noisy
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
	-- clients own their character physics, a server shove barely registers but WalkSpeed does
	if humanoid:GetAttribute("BaseWalkSpeed") == nil then
		humanoid:SetAttribute("BaseWalkSpeed", humanoid.WalkSpeed)
	end
	humanoid.WalkSpeed = SLOW_SPEED
	local stamp = os.clock()
	humanoid:SetAttribute("SlowedAt", stamp)
	task.delay(SLOW_TIME, function()
		-- a later hit restarted the slow, that one restores the speed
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
	-- a game with its own combat system takes the hit over, blocks and hit reactions included
	local relay = script:FindFirstChild("HitRelay")
	if relay and relay:IsA("BindableEvent") then
		relay:Fire(npc.model, character, npc.settings.damage, npc.combo)
		return
	end
	humanoid:TakeDamage(npc.settings.damage) -- unlike setting Health, this respects ForceFields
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
	-- the box starts at the chest and reaches attackRange in front of it
	local boxCFrame = npc.root.CFrame * CFrame.new(0, 0, -settings.attackRange / 2)
	local boxSize = Vector3.new(HITBOX_WIDTH, HITBOX_HEIGHT, settings.attackRange)
	hitParams.FilterDescendantsInstances = playerCharacters() -- rebuilt each swing, people respawn
	-- one box query at the hit frame instead of Touched, which misses fast or overlapping limbs
	local struck: { [Model]: boolean } = {}
	for _, part in Workspace:GetPartBoundsInBox(boxCFrame, boxSize, hitParams) do
		local character = part:FindFirstAncestorOfClass("Model")
		-- several limbs of one body land in the box, each body is hit once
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
	npc.recoverUntil = now + settings.recovery -- the opening players get to hit back
	local chained = npc.combo < settings.comboLength and math.random() < CHAIN_CHANCE
	if not chained then
		npc.combo = 0
	end
	-- 80 to 120% of the cooldown, a fixed rhythm would be easy to time
	local rest = if chained then 0 else settings.cooldown * (0.8 + math.random() * 0.4)
	npc.nextAttack = npc.recoverUntil + rest
end

local function startSwing(npc: Npc, targetRoot: BasePart, now: number): ()
	local settings = npc.settings
	npc.combo = npc.combo % settings.comboLength + 1 -- 1, 2, 3, then back to 1
	npc.swingId += 1
	local swingId = npc.swingId
	setState(npc, "Windup")
	stopMoving(npc)
	playTrack(npc, "Idle") -- legs stop walking under the swing
	face(npc, aimPoint(npc, targetRoot))
	npc.commitAt = now + settings.windup * COMMIT_SHARE
	showTell(npc, TELL_COLOR, settings.windup)
	playTrack(npc, "Attack" .. npc.combo)
	task.delay(settings.windup, function()
		-- a flinch, a block, death or despawn during the windup cancels the hit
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
	-- a combat system can read these to block or parry its own hits
	npc.model:SetAttribute("Blocking", true)
	npc.model:SetAttribute("Parrying", true)
	showTell(npc, GUARD_COLOR, GUARD_TIME)
	playTrack(npc, "Block")
	table.clear(npc.hitTimes) -- the count restarts, one block can't lead straight into another
end

local function countRecentHits(npc: Npc, now: number): number
	-- backwards, table.remove shifts everything after the removed index
	for index = #npc.hitTimes, 1, -1 do
		if now - npc.hitTimes[index] > GUARD_WINDOW then
			table.remove(npc.hitTimes, index)
		end
	end
	return #npc.hitTimes
end

-- every reaction to damage starts here: block refund, retargeting, guarding or a flinch
local function onHealthChanged(npc: Npc): ()
	-- the current value, not the event's: deferred events can deliver two hits in one batch
	local health = npc.humanoid.Health
	local lost = npc.lastHealth - health
	npc.lastHealth = health
	-- walking home it shrugs hits off, else kiting it at the leash edge would keep it out forever
	if lost <= 0 or health <= 0 or npc.state == "Return" then
		return
	end

	local now = os.clock()
	if now < npc.guardUntil then
		-- setting Health fires this again as a gain, which returns above
		npc.humanoid.Health = math.min(npc.humanoid.MaxHealth, health + lost * BLOCK_REFUND)
		npc.lastHealth = npc.humanoid.Health
		return
	end
	local attacker = creatorOf(npc)
	if attacker then
		setTarget(npc, attacker, now)
	end
	table.insert(npc.hitTimes, now)
	-- the random chance keeps the block from being a guaranteed counter
	if countRecentHits(npc, now) >= GUARD_HITS and math.random() < npc.settings.guardChance then
		raiseGuard(npc, now)
		return
	end
	interrupt(npc, "Stunned")
	npc.stunUntil = now + HIT_STUN
	playTrack(npc, "Hurt")
end

-- waiting npcs orbit the target and spread out so they don't stack on one side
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
		-- signed difference of the two angles, wrapped to -pi..pi
		local gap = (angle - math.atan2(theirs.Z, theirs.X) + math.pi) % (2 * math.pi) - math.pi
		if math.abs(gap) < CIRCLE_SPACING then
			-- half the overlap each, the other one moves the other half on its own think
			angle += (if gap >= 0 then 1 else -1) * (CIRCLE_SPACING - math.abs(gap)) * 0.5
		end
	end
	setState(npc, "Circle")
	npc.humanoid.WalkSpeed = npc.settings.walkSpeed
	npc.humanoid:MoveTo(center + Vector3.new(math.cos(angle), 0, math.sin(angle)) * CIRCLE_RADIUS)
	face(npc, center) -- strafes sideways but keeps looking at you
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
		setTarget(npc, nil, now) -- lost them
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
	-- back from a leash reset: full heal, dragging it out and back shouldn't be free damage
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
	-- out of sight it heads for the last place it saw you, not straight through the wall
	local seen = now - npc.lastSeenAt < THINK_INTERVAL * 2
	local goal = if seen then targetRoot.Position else npc.lastSeenPosition or targetRoot.Position
	local distance = flat(targetRoot.Position - npc.root.Position).Magnitude
	if seen and distance <= npc.settings.attackRange then
		if now >= npc.nextAttack then
			startSwing(npc, targetRoot, now)
			return
		end
		-- in range but resting, it squares up instead of walking into you
		stopMoving(npc)
		face(npc, targetRoot.Position)
		playTrack(npc, "Idle")
		return
	end
	walkTo(npc, goal, npc.settings.runSpeed, now, dt)
end

-- order matters: outside stuns, timed states, leash, target upkeep, then fight or go home
local function think(npc: Npc, now: number, dt: number): ()
	-- the game's own stuns and ragdolls pause it and cancel whatever it was doing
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
				face(npc, targetRoot.Position) -- the block stays pointed at whoever is hitting it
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
	-- deaf to players on the way back, else it could be pulled out again halfway home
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
	-- death, untagging and despawning can all land here, only the first call cleans up
	if npcs[npc.model] ~= npc then
		return
	end
	npcs[npc.model] = nil
	for _, connection in npc.connections do
		connection:Disconnect()
	end
	-- destroyed too, re-tagging the same rig later would otherwise stack a second set
	npc.tell:Destroy()
	npc.aligner:Destroy()
	npc.facing:Destroy()
	releaseTurns(npc)
end

local function respawnLater(npc: Npc): ()
	unregister(npc)
	task.delay(RESPAWN_TIME, function()
		npc.model:Destroy()
		-- the clone keeps the tag, parenting it fires the added signal and it registers itself
		local fresh = npc.template:Clone()
		fresh.Parent = npc.parent
	end)
end

local function makeAligner(root: BasePart, rotation: CFrame): (Attachment, AlignOrientation)
	local attachment = Instance.new("Attachment")
	attachment.Name = "NpcFacing"
	attachment.Parent = root

	local aligner = Instance.new("AlignOrientation")
	aligner.Mode = Enum.OrientationAlignmentMode.OneAttachment -- aims at its own CFrame property
	aligner.Attachment0 = attachment
	-- enough torque to turn the whole rig, Responsiveness 25 eases it round instead of snapping
	aligner.MaxTorque = 1e6
	aligner.Responsiveness = 25
	aligner.CFrame = rotation
	aligner.Parent = root
	return attachment, aligner
end

local function makeTell(model: Model): Highlight
	local tell = Instance.new("Highlight")
	tell.Name = "NpcTell"
	tell.FillTransparency = 0.8 -- light fill, the animation underneath stays readable
	tell.DepthMode = Enum.HighlightDepthMode.Occluded -- no seeing a windup through walls
	tell.Enabled = false
	tell.Parent = model
	return tell
end

local function register(instance: Instance): ()
	-- templates in storage can carry the tag too, only rigs in the world get registered
	if not instance:IsA("Model") or npcs[instance] or not instance:IsDescendantOf(Workspace) then
		return
	end
	local humanoid, root = partsOf(instance)
	local parent = instance.Parent
	if not (humanoid and root and parent) then
		return
	end
	-- cloned before anything below changes the rig, respawns start from the original
	local template = instance:Clone()
	for _, part in instance:GetDescendants() do
		if part:IsA("BasePart") then
			part.CollisionGroup = NPC_GROUP
		end
	end
	-- server owned physics, otherwise the nearest player's client would be simulating it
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
		-- random offset, a whole camp shouldn't decide on the exact same frame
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

	-- HealthChanged catches every damage source: tools, scripts, explosions, other systems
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
	npcs[instance] = npc -- from here the heartbeat loop starts thinking for it
end

-- one Heartbeat connection for every npc, each thinks when its own interval comes up
RunService.Heartbeat:Connect(function()
	local now = os.clock()
	for _, npc in npcs do
		if now < npc.nextThink then
			continue
		end
		local dt = now - npc.lastThink -- real time since its last think, frames can arrive late
		npc.lastThink = now
		npc.nextThink = now + THINK_INTERVAL
		think(npc, now, dt)
	end
end)

local function watchPlayer(player: Player): ()
	-- a character that's gone can't keep a queue of npcs waiting on it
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
-- rigs already tagged when the server starts
for _, instance in CollectionService:GetTagged(NPC_TAG) do
	task.spawn(register, instance) -- own thread each, one broken rig can't stop the rest loading
end
