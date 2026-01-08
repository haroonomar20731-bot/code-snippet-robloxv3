--Main services used
local PathfindingService = game:GetService("PathfindingService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- config
local AI_SETTINGS = {
	VISION_CONE = 75,
	HEARING_RANGE = 50,
	DECISION_RATE = 0.2,
	UTILITY_THRESHOLD = 0.6,
	MEMORY_DURATION = 10,
	GRID_SIZE = 50,
	MAX_STAMINA = 100,
	REGEN_RATE = 5
}

-- States
local AI_STATE = {
	IDLE = "IDLE",
	HUNTING = "HUNTING",
	PATROLLING = "PATROLLING",
	RESTING = "RESTING",
	FLEEING = "FLEEING",
	SEARCHING = "SEARCHING"
}

local Agent = {}
Agent.__index = Agent

-- INTERNAL UTILS: Vector Math & Debugging
local function GetHorizontalDistance(v1, v2)
	return Vector3.new(v1.X, 0, v1.Z) - Vector3.new(v2.X, 0, v2.Z).Magnitude
end

-- CONSTRUCTOR
function Agent.new(model)
	local self = setmetatable({}, Agent)
	self.Model = model
	self.Humanoid = model:WaitForChild("Humanoid")
	self.Root = model:WaitForChild("HumanoidRootPart")

	-- Core Attributes
	self.Hunger = 0
	self.Energy = 100
	self.Vigilance = 0
	self.Stamina = AI_SETTINGS.MAX_STAMINA
	self.Health = self.Humanoid.Health

	-- Advanced State Persistence
	self.CurrentState = AI_STATE.IDLE
	self.LastTargetPosition = nil
	self.MemoryClock = 0
	self.TargetLease = 0

	-- Object oriented memory
	self.Memory = {
		SeenPlayers = {},
		LastKnownLocations = {},
		ThreatLevel = 0
	}

	-- Module Connections
	self._connections = {}
	self.CurrentTarget = nil

	-- Initialize Components
	self:SetupEventHandlers()
	self:InitializeSensoryBuffers()

	return self
end

-- EVENT HANDLING: React to damage or environment
function Agent:SetupEventHandlers()
	local damageConn = self.Humanoid.HealthChanged:Connect(function(health)
		local delta = self.Health - health
		if delta > 0 then
			self.Vigilance = math.min(100, self.Vigilance + (delta * 2))
			self.Hunger = math.min(100, self.Hunger + 5)
		end
		self.Health = health
	end)
	table.insert(self._connections, damageConn)
end

function Agent:InitializeSensoryBuffers()
	self.PerceptionBuffer = {
		Obstacles = {},
		NearbyAllies = {},
		SoundEmitters = {}
	}
end

-- Forgets targeta over time
function Agent:UpdateMemory(dt)
	for id, timestamp in pairs(self.Memory.LastKnownLocations) do
		if tick() - timestamp > AI_SETTINGS.MEMORY_DURATION then
			self.Memory.LastKnownLocations[id] = nil
		end
	end
end

function Agent:Perceive()
	local potentialTargets = {}
	local currentPos = self.Root.Position

	for _, player in ipairs(Players:GetPlayers()) do
		local character = player.Character
		if character and character:FindFirstChild("HumanoidRootPart") then
			local targetRoot = character.HumanoidRootPart
			local targetPos = targetRoot.Position
			local distance = (currentPos - targetPos).Magnitude

			local speed = targetRoot.Velocity.Magnitude
			local noiseLevel = (speed / 16) * (distance / AI_SETTINGS.HEARING_RANGE)

			if distance < (AI_SETTINGS.HEARING_RANGE * (speed / 16)) then
				table.insert(potentialTargets, {part = targetRoot, dist = distance, score = 0.5, type = "auditory"})
				self.Memory.LastKnownLocations[player.UserId] = tick()
			end

			local directionToTarget = (targetPos - currentPos).Unit
			local lookDirection = self.Root.CFrame.LookVector
			local dotProduct = lookDirection:Dot(directionToTarget)
			local angle = math.acos(dotProduct)

			if math.deg(angle) < AI_SETTINGS.VISION_CONE and distance < 150 then
				local params = RaycastParams.new()
				params.FilterDescendantsInstances = {self.Model, character}
				params.FilterType = Enum.RaycastFilterType.Exclude

				local result = workspace:Raycast(currentPos, directionToTarget * 150, params)

				-- If no obstruction between AI and Player
				if not result then
					table.insert(potentialTargets, {part = targetRoot, dist = distance, score = 1.0, type = "visual"})
					self.LastTargetPosition = targetPos
				end
			end
		end
	end
	return potentialTargets
end

-- Utility scorer
function Agent:GetBestAction(perceptions)
	local scores = {
		HUNT = 0,
		PATROL = 0.15,
		REST = (100 - self.Energy) / 100,
		SEARCH = 0
	}

	if #perceptions > 0 then
		local bestPerception = perceptions[1]
		scores.HUNT = (self.Hunger / 100) + bestPerception.score
	end

	if #perceptions == 0 and self.LastTargetPosition then
		scores.SEARCH = 0.7
	end

	-- Normalize and select
	local bestAction = AI_STATE.PATROLLING
	local maxVal = -1

	for action, score in pairs(scores) do
		if score > maxVal then
			maxVal = score
			bestAction = action
		end
	end

	return bestAction, perceptions[1]
end

-- LOCOMOTION
function Agent:MoveTo(targetPos)
	local path = PathfindingService:CreatePath({
		AgentRadius = 3,
		AgentHeight = 6,
		AgentCanJump = true,
		Costs = { Water = 20, Neon = 10, Plastic = 1 }
	})

	local success, errorMessage = pcall(function()
		path:ComputeAsync(self.Root.Position, targetPos)
	end)

	if success and path.Status == Enum.PathStatus.Success then
		local waypoints = path:GetWaypoints()

		-- Reactivity
		for i = 2, math.min(#waypoints, 8) do
			if (self.Root.Position - targetPos).Magnitude < 4 then break end

			self.Humanoid:MoveTo(waypoints[i].Position)

			if waypoints[i].Action == Enum.PathWaypointAction.Jump then
				self.Humanoid.Jump = true
			end

			-- Fail-safe timeout for waypoints
			local reached = self.Humanoid.MoveToFinished:Wait(0.5)
			if not reached then
				-- Check if stuck
				if self.Root.Velocity.Magnitude < 0.1 then
					self.Humanoid.Jump = true
					break 
				end
			end
		end
	else
		self.Humanoid:MoveTo(targetPos)
	end
end

function Agent:ExecuteSearch()
	if self.LastTargetPosition then
		self:MoveTo(self.LastTargetPosition)
		if (self.Root.Position - self.LastTargetPosition).Magnitude < 5 then
			self.LastTargetPosition = nil -- Destination reached, memory cleared
		end
	end
end

-- MAIN BRAIN LOOP
function Agent:Run()
	task.spawn(function()
		while self.Model.Parent and self.Humanoid.Health > 0 do
			local dt = task.wait(AI_SETTINGS.DECISION_RATE)

			-- Update Internal Systems
			self:UpdateMemory(dt)

			local seenObjects = self:Perceive()
			local action, targetData = self:GetBestAction(seenObjects)

			-- State Machine Execution
			if action == "HUNT" and targetData then
				self.CurrentState = AI_STATE.HUNTING
				self.Hunger = math.max(0, self.Hunger - (5 * AI_SETTINGS.DECISION_RATE))
				self.Energy = math.max(0, self.Energy - (2 * AI_SETTINGS.DECISION_RATE))
				self:MoveTo(targetData.part.Position)

			elseif action == "SEARCH" then
				self.CurrentState = AI_STATE.SEARCHING
				self:ExecuteSearch()

			elseif action == "REST" then
				self.CurrentState = AI_STATE.RESTING
				self.Energy = math.min(100, self.Energy + (AI_SETTINGS.REGEN_RATE * AI_SETTINGS.DECISION_RATE))
				self.Humanoid:MoveTo(self.Root.Position) -- Stay put

			elseif action == "PATROL" then
				self.CurrentState = AI_STATE.PATROLLING
				local randomPos = self.Root.Position + Vector3.new(
					math.random(-60, 60), 
					0, 
					math.random(-60, 60)
				)
				self:MoveTo(randomPos)
				self.Hunger = math.min(100, self.Hunger + (1 * AI_SETTINGS.DECISION_RATE))
			end
		end
	end)
end

-- cleaning
function Agent:Destroy()
	for _, conn in ipairs(self._connections) do
		if conn then conn:Disconnect() end
	end
	if self.Model then self.Model:Destroy() end
end

local ActiveNPCs = {}

local function SpawnNPC(position)
	local template = game.ServerStorage:FindFirstChild("Enemy")
	if not template then 
		warn("AI Core: No 'Enemy' model found in ServerStorage.")
		return 
	end

	local clone = template:Clone()
	clone.Parent = workspace
	clone:SetPrimaryPartCFrame(CFrame.new(position + Vector3.new(0, 3, 0)))

	local newAgent = Agent.new(clone)
	table.insert(ActiveNPCs, newAgent)
	newAgent:Run()

	return newAgent
end

-- LIFECYCLE MONITORING
RunService.Heartbeat:Connect(function()
	for i = #ActiveNPCs, 1, -1 do
		local npc = ActiveNPCs[i]
		if not npc.Model.Parent or npc.Humanoid.Health <= 0 then
			npc:Destroy()
			table.remove(ActiveNPCs, i)
		end
	end
end)

for i = 1, 5 do
	local spawnPos = Vector3.new(i * 15, 10, math.random(-20, 20))
	SpawnNPC(spawnPos)
end

