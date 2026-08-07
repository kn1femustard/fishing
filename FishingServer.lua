-- discord: kn1femustard | roblox: kn1fem4ster
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ServerStorage = game:GetService("ServerStorage")
local FishModels = ReplicatedStorage:WaitForChild("Assets"):WaitForChild("Fishes")

local CastEvent = ReplicatedStorage.Events.Cast
local BiteEvent = ReplicatedStorage.Events.Bite
local CatchEvent = ReplicatedStorage.Events.Catch

local Types = require(ReplicatedStorage.Modules.Shared.FishingTypes)
local Chance = require(ReplicatedStorage.Modules.Shared.Chance)
local RodData = require(ReplicatedStorage.Modules.Shared.RodData)
local FishData = require(ReplicatedStorage.Modules.Shared.FishData)
local Utils = require(ReplicatedStorage.Modules.Shared.Utils)

local FishingZones = workspace:WaitForChild("FishingZones")

type Session = {				-- stores an active fishing sessions for players. a session contains temporary states associated with cast during fishing.
	Rod: Tool,
	Zone: BasePart,
	Bobber: Part,
	Beam: Beam?,
	CastTime: number,

	HasBite: boolean,

	FishName: string?,
	FishStats: Types.FishStats?,
	FishWeight: number?,
	FishValue: number?,

	OriginalWalkSpeed: number?,
	OriginalJumpPower: number?,

	UnequipConnection: RBXScriptConnection?
}

local Sessions: {[Player]: Session} = {}

local function getBiteDelay(lureSpeed: number): number				-- calculate how long it is before you encounter a bite
	local progress = math.clamp((lureSpeed - 1) / 99, 0, 1)			-- lure speed stat from the player's rod is converted into a normalized value
	local curve = progress ^ 0.7									-- passing through the player's rod stat into an expontential curve so high tier rods catches fish faster but keeping the growth logical instead of just straight up op
	-- calculates the total delay based off the math above
	local minDelay = 6 + (0.5 - 6) * curve -- the fastest delay possible
	local maxDelay = 8 + (1 - 8) * curve  -- the longest delay possible

	return math.random() * (maxDelay - minDelay) + minDelay -- returns a random delay between the min and max delay
end

local function chooseFish(luck: number): (string?, Types.FishStats?)		-- chooses a fish using a weighted rarity system
	local weightedTable = {}
	local totalWeight = 0
	-- calculate the total rarity weight across all fishes and normalize each fish into a percentage
	for _, fishStats in FishData do
		totalWeight += fishStats.Rarity
	end

	if totalWeight <= 0 then
		return nil, nil
	end
	-- convert raw rarity values into weighted percentages
	for fishName, fishStats in FishData do
		weightedTable[fishName] = (fishStats.Rarity / totalWeight) * 100
	end
	-- utilizing the chance module to choose a fish based off the weighted percentages
	local picker = Chance.new(weightedTable)
	picker:SetLuck(luck)

	local fishName = picker:Run()

	if not fishName then
		return nil, nil
	end

	return fishName, FishData[fishName]
end
-- randomizing the fish weight based off the fish stats that contains min weight and max weight
local function generateWeight(fishStats: Types.FishStats): number
	return math.round((fishStats.MinWeight + math.random() * (fishStats.MaxWeight - fishStats.MinWeight	)) * 100) / 100
end
-- calculating the value of the fish based off the weight and the value per lbs
local function calculateValue(fishStats: Types.FishStats, weight: number): number
	return math.round(weight * fishStats.ValuePerLbs)
end
-- a function to check the player's currently equipped rod
local function getEquippedRod(player: Player): (Tool?, any?)
	local character = player.Character

	if not character then
		return nil, nil
	end

	for _, instance in character:GetChildren() do
		if not instance:IsA("Tool") then
			continue
		end

		local rodStats = RodData[instance.Name]

		if rodStats then
			return instance, rodStats
		end
	end

	return nil, nil
end
-- function to restrict the cast position, so you won't be able to fish outside of the fish zone
local function clampToZone(zone: BasePart, position: Vector3): Vector3
	local localPosition = zone.CFrame:PointToObjectSpace(position)
	local halfSize = zone.Size / 2

	return zone.CFrame:PointToWorldSpace(Vector3.new(math.clamp(localPosition.X, -halfSize.X, halfSize.X), 0, math.clamp(localPosition.Z, -halfSize.Z, halfSize.Z)))
end
-- creates a physical bobber during fishing
local function createBobber(position: Vector3): Part
	local bobber = Instance.new("Part")
	bobber.Name = "Bobber"
	bobber.Shape = Enum.PartType.Ball
	bobber.Size = Vector3.one
	bobber.Anchored = true
	bobber.CanCollide = false
	bobber.Position = position
	-- attachment for the fishing line
	local attachment = Instance.new("Attachment")
	attachment.Name = "LineAttachment"
	attachment.Parent = bobber

	bobber.Parent = workspace

	return bobber
end
-- creates the fishing line between the rod and the bobber
local function createLine(rod: Tool, bobber: BasePart): Beam?
	local handle = rod:FindFirstChild("Handle")	-- checking the rod's handle
	-- if the handle is not found, then the line cannot be created
	if not handle then
		return nil
	end
	
	local rodAttachment = handle:FindFirstChild("Point") -- the attachment point where the line will start
	local bobberAttachment = bobber:FindFirstChild("LineAttachment") -- the end point
	-- creating a fishing line between the rod and the bobber
	local beam = Instance.new("Beam")
	beam.Attachment0 = rodAttachment
	beam.Attachment1 = bobberAttachment
	beam.Width0 = 0.03
	beam.Width1 = 0.03
	beam.FaceCamera = true
	beam.Color = ColorSequence.new(Color3.new())
	beam.Parent = handle

	return beam
end

local function castBobber(rod: Tool, targetPosition: Vector3): (Part, Beam?)
	local handle = rod:FindFirstChild("Handle")
	local attachment = handle:FindFirstChild("Point")
	-- getting the start position of the bobber to replicate a casting effect
	local startPosition = attachment.WorldPosition
	-- creates the bobber and the line
	local bobber = createBobber(startPosition)
	local beam = createLine(rod, bobber)
	-- mid point acts as a curving point between the start and end position
	local midpoint = (startPosition + targetPosition) / 2 + Vector3.new(0, 8, 0)
	-- duration for the cast
	local duration = 0.4
	local startTime = tick()

	local connection
	-- using runservice so the motion updates every frame
	connection = RunService.Heartbeat:Connect(function()
		local alpha = math.clamp((tick() - startTime) / duration, 0, 1)
		-- creates an arc between the start and end position using the midpoint by utilizing a bezier curve. using the formula P(t) = (1-t)^2 A + 2(1-t)t B + t^2 C, where A is the rod tip, B is the midpoint, and C is the landing position
		bobber.Position = (1 - alpha)^2 * startPosition + 	2 * (1 - alpha) * alpha * midpoint + alpha^2 * targetPosition
		-- disconnects once the alpha is 1, meaning the bobber has reached the target position
		if alpha >= 1 then
			connection:Disconnect()
			bobber.Position = targetPosition + Vector3.new(0, 0.5, 0)	-- slightly above the water surface to keep it visible
		end
	end)

	return bobber, beam
end
-- function to clear the session if we want to cancel the fishing at some point
local function cleanupSession(player: Player)
	local session = Sessions[player]

	if not session then return	end

	local character = player.Character
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	humanoid.WalkSpeed = session.OriginalWalkSpeed or 16
	humanoid.JumpPower = session.OriginalJumpPower or 50
	-- checks for each connections. if it exists, then disconnect
	if session.UnequipConnection then
		session.UnequipConnection:Disconnect()
	end
	
	if session.Beam then
		session.Beam:Destroy()
	end
	
	if session.Bobber then
		session.Bobber:Destroy()
	end
	
	Sessions[player] = nil
end
-- detecting the remote event
CastEvent.OnServerEvent:Connect(function(player: Player, zone: BasePart?, hitPosition: Vector3)
	-- addedd security checks, so it wont fully trust client
	if typeof(zone) ~= "Instance" or not zone:IsA("BasePart") then
		return
	end

	if typeof(hitPosition) ~= "Vector3" then
		return
	end
	-- validate if zone is a part of fishingzones
	if not zone:IsDescendantOf(FishingZones) then
		return
	end
	
	local existingSession = Sessions[player]
	-- a safety check to make sure the player is already in a fishing session
	if existingSession then
		if existingSession.HasBite then
			return
		end

		cleanupSession(player)

		game.ReplicatedStorage.Events.Catch:FireClient(player, "Reeled")

		return
	end
	-- checks if the player is in the fishing area
	if not zone or not zone:IsDescendantOf(FishingZones) then
		return
	end
	--checks if there is a player, and if player is not dead
	local character = player.Character
	if not character then
		return
	end
	
	local rootPart = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	
	if not rootPart or not humanoid or humanoid.Health <= 0 then
		return
	end
	
	humanoid.WalkSpeed = 0
	humanoid.JumpPower = 0

	local rod, rodStats = getEquippedRod(player)
	
	-- verifying rod and rodstats and if player is holding a rod or not
	if not rod or not rodStats then
		return
	end
	
	local originalWalkSpeed = humanoid.WalkSpeed
	local originalJumpPower = humanoid.JumpPower
	
	local direction = hitPosition - rootPart.Position
	local distance = direction.Magnitude

	local targetPosition = hitPosition

	if distance > rodStats.CastDistance then
		targetPosition = rootPart.Position + direction.Unit * rodStats.CastDistance
	end

	targetPosition = clampToZone(zone, targetPosition)
	local bobber, beam = castBobber(rod, targetPosition)
	local zoneLuck = tonumber(zone:GetAttribute("LuckMultiplier")) or 1
	local finalLuck = rodStats.Luck * zoneLuck

	local fishName, fishStats = chooseFish(finalLuck)

	if not fishName or not fishStats then
		if bobber then
			bobber:Destroy()
		end
		
		if beam then
			beam:Destroy()
		end

		return
	end

	local fishWeight = generateWeight(fishStats)

	local fishValue = calculateValue(fishStats, fishWeight)

	local session: Session = {
		Rod = rod,
		Zone = zone,
		Bobber = bobber,
		Beam = beam,
		CastTime = tick(),

		HasBite = false,

		FishName = fishName,
		FishStats = fishStats,
		FishWeight = fishWeight,
		FishValue = fishValue,

		OriginalWalkSpeed = originalWalkSpeed,
		OriginalJumpPower = originalJumpPower,

		UnequipConnection = nil
	}

	Sessions[player] = session
	-- if the rod is unequipped, the fishing session is cancelled
	session.UnequipConnection = rod.AncestryChanged:Connect(function()
		local currentCharacter = player.Character

		if not currentCharacter then	
			cleanupSession(player)
			return
		end

		if not rod:IsDescendantOf(currentCharacter) then
			cleanupSession(player)
		end
	end)

	game.ReplicatedStorage.Events.Catch:FireClient(player, "Casted")

	task.delay(getBiteDelay(rodStats.LureSpeed), function()
		local currentSession = Sessions[player]
		-- checking for an active session
		if not currentSession then
			return
		end
		-- setting the HasBite value to true, which means the player is going to play the minigame after
		currentSession.HasBite = true

		Utils.CreateHighlight(character,.3)
		Utils.PlaySound(ReplicatedStorage.Assets.Sounds.Bite,rootPart)
		if bobber.Parent then
			local originalPosition = bobber.Position
			-- creates a bobber tug effect if the player manages to catch a fish
			for _ = 1, 2 do
				local downTween = TweenService:Create(bobber, TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {Position = originalPosition - Vector3.new(0, 0.5, 0)})

				local upTween = TweenService:Create(bobber, TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {Position = originalPosition})

				downTween:Play()
				downTween.Completed:Wait()

				upTween:Play()
				upTween.Completed:Wait()
			end
		end
		BiteEvent:FireClient(player, rodStats, currentSession.FishStats) -- this will be fired to a client, where it handles the hold minigame
	end)
end)
-- an event to detect if the player has successfully caught a fish
CatchEvent.OnServerEvent:Connect(function(player: Player, success: boolean)
	local session = Sessions[player]
	-- safety check to make sure the player just caught a fish or not, based off the code where we enable this on the session on top
	if not session or not session.HasBite then -- added stronger nil check
		return
	end
	-- if the minigame returns as a success, then the player catches the fish
	if success then
		Utils.CreateHighlight(player.Character,.5)
		Utils.PlaySound(ReplicatedStorage.Assets.Sounds.Catch,player.Character.HumanoidRootPart)
		-- fires a client to create a notification event
		CatchEvent:FireClient(player, "Catch", {FishName = session.FishName, FishWeight = session.FishWeight})
		-- a path to the fish's data template	
		local dataTemplate = ServerStorage:FindFirstChild("FishData")
		-- creating the fish tool
		local fish = Instance.new("Tool")
		fish.Name = session.FishName
		fish:SetAttribute("Item", "Fish")
		fish.RequiresHandle = true
		-- finding the fishmodel
		local fishModel = FishModels:FindFirstChild(session.FishName)

		if fishModel then
			local handle = fishModel:FindFirstChild("Handle")
			-- if handle is not found, will warn the player in the output
			if not handle then
				warn("Handle missing for fish:", session.FishName)
				fish:Destroy()
				return
			end
			-- cloning the handle
			handle = handle:Clone()
			-- setting the grip point to the gripattachment
			local gripAttachment = handle:FindFirstChild("GripAttachment")
			fish.Grip = gripAttachment.CFrame
			-- getting the stats of the captured fish
			local fishStats = session.FishStats
			local weight = session.FishWeight or 0

			if fishStats then
				local progress = math.clamp((weight - fishStats.MinWeight) / (fishStats.MaxWeight - fishStats.MinWeight), 0, 1)
				-- so this is used to scale the fish, basically i stored the fish's scale in an attribute, so when i made a system where it saves the player's fishes on leaving, it can grab the data from the attribute and re-scale the fish
				local scale = 0.8 + progress * 0.7

				handle.Size *= scale

				fish:SetAttribute("Scale", scale)
			end

			handle.Parent = fish
			-- cloning a fish data template to save the fish's infos
			local data = dataTemplate:Clone()
			data.Name = "Data"
			data.Parent = fish

			data.Value.Value = session.FishValue or 0
			data.Weight.Value = weight

			fish.Parent = player.Backpack
		else
			fish:Destroy()
			warn("Fish model not found:", session.FishName)
		end
		-- if the minigame returns as a failure, then the player doesn't catch the fish
	else
		Utils.PlaySound(ReplicatedStorage.Assets.Sounds.Fail,player.Character.HumanoidRootPart)
		CatchEvent:FireClient(player, "Failed")
	end

	cleanupSession(player)
end)
-- event connection for npc dialogues
game.ReplicatedStorage.Events.FishServer.OnServerEvent:Connect(function(player, action)
	-- validating if action is a string
	if typeof(action) ~= "string" then
		return
	end
	
	local char = player.Character
	local leaderstats = player:FindFirstChild("leaderstats")
	-- if the player triggered the dialogue based off these values
	if action == "Appraise" then
		for _, instance in char:GetChildren() do
			if not instance:IsA("Tool") or instance:GetAttribute("Item") ~= "Fish" then
				continue
			end
			-- getting the fish data that the player is currently holding
			local data = instance:FindFirstChild("Data")
			local value = data:FindFirstChild("Value")
			local weight = data:FindFirstChild("Weight")

			game.ReplicatedStorage.Events.FishServer:FireClient( player, "Appraise", {Name = instance.Name, Weight = weight.Value, Value = value.Value})
			break
		end

	elseif action == "SellHand" then
		local character = player.Character
		for _, instance in character:GetChildren() do
			-- last time i sent the application, i accidentally reused the same logic for appraise. so this time non-fish tools won't go through
			if not instance:IsA("Tool") and instance:GetAttribute("Item") ~= "Fish" then
				continue
			end
			-- selling the fish on the player's hand
			local data = instance:FindFirstChild("Data")
			local value = data:FindFirstChild("Value")

			instance:Destroy()
			leaderstats.Cash.Value += value.Value

			game.ReplicatedStorage.Events.FishServer:FireClient(player, "SellHand", {Name = instance.Name, Value = value.Value})
			break
		end
	elseif action == "SellAll" then
		local totalValue = 0
		local fishCount = 0

		local function sellContainer(container)
			for _, instance in ipairs(container:GetChildren()) do
				if instance:IsA("Tool") and instance:GetAttribute("Item") == "Fish" then
					local data = instance:FindFirstChild("Data")
					local value = data:FindFirstChild("Value")
					-- adding the value of the fish to the total value and increasing the fish count
					totalValue += value.Value
					fishCount += 1

					instance:Destroy()
				end
			end
		end

		sellContainer(player.Character)
		sellContainer(player.Backpack)

		leaderstats.Cash.Value += totalValue

		game.ReplicatedStorage.Events.FishServer:FireClient(player, "SellAll", {FishCount = fishCount, TotalValue = totalValue})
	end
end)
-- if the player leave during fishing, the session is cleaned up
Players.PlayerRemoving:Connect(function(player)
	cleanupSession(player)
end)
