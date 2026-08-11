-- discord: kn1femustard | roblox: kn1fem4ster
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerStorage = game:GetService("ServerStorage")
local TweenService = game:GetService("TweenService")

local Chance = require(ReplicatedStorage.Modules.Shared.Chance)
local FishData = require(ReplicatedStorage.Modules.Shared.FishData)
local FishingTypes = require(ReplicatedStorage.Modules.Shared.FishingTypes)
local RodData = require(ReplicatedStorage.Modules.Shared.RodData)
local Utils = require(ReplicatedStorage.Modules.Shared.Utils)

local Assets = ReplicatedStorage.Assets
local Events = ReplicatedStorage.Events

local FISH_MODELS = Assets.Fishes
local FISHING_ZONES = workspace.FishingZones
local FISH_DATA_TEMPLATE = ServerStorage.FishData

local CAST_EVENT = Events.Cast
local BITE_EVENT = Events.Bite
local CATCH_EVENT = Events.Catch
local FISH_SERVER_EVENT = Events.FishServer

--[[ a player can only have one active fishing session at a time.
	keeping the temporary state in one structure makes cancellation and
	cleanup predictable instead of scattering fishing state across multiple
	tables and connections.
]]

type Session = {
	Rod: Tool,
	Zone: BasePart,
	Bobber: Part,
	Beam: Beam?,
	CastTime: number,

	HasBite: boolean,

	FishName: string?,
	FishStats: FishingTypes.FishStats?,
	FishWeight: number?,
	FishValue: number?,

	OriginalWalkSpeed: number?,
	OriginalJumpPower: number?,

	UnequipConnection: RBXScriptConnection?
}

local Sessions: {[Player]: Session} = {}

--[[ the exponential curve makes improvements to LureSpeed more noticeable on stronger
	rods without making the minimum bite delay immediately reachable.
	this grants high-tier rods faster bites while preserving some random-ness.
]]

local function getBiteDelay(lureSpeed: number): number
	local progress = math.clamp((lureSpeed - 1) / 99, 0, 1)
	local curve = progress ^ 0.7

	local minDelay = 6 + (0.5 - 6) * curve
	local maxDelay = 8 + (1 - 8) * curve

	return math.random() * (maxDelay - minDelay) + minDelay
end

local function chooseFish(luck: number): (string?, FishingTypes.FishStats?)
	local weightedTable = {}
	local totalWeight = 0
	
	for _, fishStats in FishData do
		totalWeight += fishStats.Rarity
	end

	if totalWeight <= 0 then
		return nil, nil
	end
	
	--[[ convert the rarity values into normalized percentages for the chance module.
		keeping the raw rarity values in FishData means designers can
		rebalance fish without changing this selection logic.
	]]
	
	for fishName, fishStats in FishData do
		weightedTable[fishName] = (fishStats.Rarity / totalWeight) * 100
	end
	
	--[[ luck is applied by the picker rather than manually modifying each fish's
		rarity, keeping rod/zone bonuses separate from the base fish data.
	]]
	
	local picker = Chance.new(weightedTable)
	picker:SetLuck(luck)

	local fishName = picker:Run()

	if not fishName then
		return nil, nil
	end

	return fishName, FishData[fishName]
end

local function generateWeight(fishStats: FishingTypes.FishStats): number
	return math.round((fishStats.MinWeight + math.random() * (fishStats.MaxWeight - fishStats.MinWeight	)) * 100) / 100
end

local function calculateValue(fishStats: FishingTypes.FishStats, weight: number): number
	return math.round(weight * fishStats.ValuePerLbs)
end

local function getEquippedRod(player: Player): (Tool?, any?)
	local character = player.Character

	if not character then
		return nil, nil
	end

	for _, instance in character:GetChildren() do
		if not instance:IsA("Tool") then
			continue
		end
		
		--[[ rods are identified through roddata rather than relying on attributes
			stored on the tool. this keeps balance values centralized and prevents
			clients from modifying a tool attribute to change its stats.
		]]
		
		local rodStats = RodData[instance.Name]

		if rodStats then
			return instance, rodStats
		end
	end

	return nil, nil
end

local function clampToZone(zone: BasePart, position: Vector3): Vector3
	--[[ convert the requested world position into the zone's local space so the
		bounds can be checked correctly even when the fishing zone is rotated.
		the result is converted back into world space after clamping.
	]]
	local localPosition = zone.CFrame:PointToObjectSpace(position)
	local halfSize = zone.Size / 2

	return zone.CFrame:PointToWorldSpace(Vector3.new(math.clamp(localPosition.X, -halfSize.X, halfSize.X), 0, math.clamp(localPosition.Z, -halfSize.Z, halfSize.Z)))
end

local function createBobber(position: Vector3): Part
	--[[ the bobber is created at the specified position and then immediately anchored.
		its created in the server so its position and lifetime remains tied to the
		player's session, rather than trusting the client-created object.
	]]
	local bobber = Instance.new("Part")
	bobber.Name = "Bobber"
	bobber.Shape = Enum.PartType.Ball
	bobber.Size = Vector3.one
	bobber.Anchored = true
	bobber.CanCollide = false
	bobber.Position = position
	
	local attachment = Instance.new("Attachment")
	attachment.Name = "LineAttachment"
	attachment.Parent = bobber

	bobber.Parent = workspace

	return bobber
end

local function createLine(rod: Tool, bobber: BasePart): Beam?
	local handle = rod:FindFirstChild("Handle")

	if not handle or not handle:IsA("BasePart") then
		return nil
	end

	local rodAttachment = handle:FindFirstChild("Point")
	local bobberAttachment = bobber:FindFirstChild("LineAttachment")

	if not rodAttachment or not rodAttachment:IsA("Attachment") then
		return nil
	end

	if not bobberAttachment or not bobberAttachment:IsA("Attachment") then
		return nil
	end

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
	
	local startPosition = attachment.WorldPosition
	
	local bobber = createBobber(startPosition)
	local beam = createLine(rod, bobber)
	
	local midpoint = (startPosition + targetPosition) / 2 + Vector3.new(0, 8, 0)
	
	local duration = 0.4
	local startTime = time()

	local connection
	connection = RunService.Heartbeat:Connect(function()
		local alpha = math.clamp((tick() - startTime) / duration, 0, 1)
		
		--[[ creates an arc between the start and end position using the midpoint by utilizing a bezier curve. 
			using the formula P(t) = (1-t)^2 A + 2(1-t)t B + t^2 C,
			where A is the rod tip, B is the midpoint, and C is the landing position.
		]]
		
		bobber.Position = (1 - alpha)^2 * startPosition + 	2 * (1 - alpha) * alpha * midpoint + alpha^2 * targetPosition
		-- disconnects once the alpha is 1, meaning the bobber has reached the target position.
		if alpha >= 1 then
			connection:Disconnect()
			-- we place it slightly above the water surface to keep it visible.
			bobber.Position = targetPosition + Vector3.new(0, 0.5, 0)	
		end
	end)

	return bobber, beam
end

local function cleanupSession(player: Player)
	--[[ centralized cleanup for every way a fishing session can end:
		reeling, catching, failing, unequipping, dying, or leaving the game.
		keeping cleanup in one function prevents temporary objects, connections,
		and modified movement values from being left behind.
	]]
	local session = Sessions[player]

	if not session then return	end

	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")

	if humanoid then
		humanoid.WalkSpeed = session.OriginalWalkSpeed or 16
		humanoid.JumpPower = session.OriginalJumpPower or 50
	end
	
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

CAST_EVENT.OnServerEvent:Connect(function(player: Player, zone: BasePart?, hitPosition: Vector3)
	--[[ all cast parameters originate from the client, so validate their types
		before using them. remoteevent arguments cannot be trusted simply because
		the client normally sends the expected values.
	]]
	if typeof(zone) ~= "Instance" or not zone:IsA("BasePart") then
		return
	end

	if typeof(hitPosition) ~= "Vector3" then
		return
	end
	
	--[[ a valid part is not necessarily a valid fishing zone. restrict the
		reference to the server-owned fishing zones hierarchy so clients cannot
		supply random parts and gain access to unrelated zone attributes.
	]]
	
	if not zone:IsDescendantOf(FISHING_ZONES) then
		return
	end
	
	--[[ castomg again while waiting for a bite acts as a reel/cancel request.
		once a bite has happened, ignore additional casts so the client cannot
		interrupt or bypass the active catch state.
	]]
	
	local existingSession = Sessions[player]
	if existingSession then
		if existingSession.HasBite then
			return
		end

		cleanupSession(player)

		CATCH_EVENT:FireClient(player, "Reeled")

		return
	end
	
	local character = player.Character
	if not character then
		return
	end
	
	local rootPart = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	
	if not rootPart or not humanoid or humanoid.Health <= 0 then
		return
	end
	
	local rod, rodStats = getEquippedRod(player)

	if not rod or not rodStats then
		return
	end

	local originalWalkSpeed = humanoid.WalkSpeed
	local originalJumpPower = humanoid.JumpPower

	humanoid.WalkSpeed = 0
	humanoid.JumpPower = 0
	
	--[[ the client provides the intended target, but the server calculates the
	 	final cast position. This prevents modified clients from bypassing the
		rod's maximum cast distance.
	]]
	
	local direction = hitPosition - rootPart.Position
	local distance = direction.Magnitude

	local targetPosition = hitPosition

	if distance > rodStats.CastDistance then
		targetPosition = rootPart.Position + direction.Unit * rodStats.CastDistance
	end
	
	--[[  the clamp to zone function works as a boundary,
		so the bobber fits inside the fishing zone, while also
		respects the rod's range distance
	]]
	
	targetPosition = clampToZone(zone, targetPosition)
	local bobber, beam = castBobber(rod, targetPosition)
	
	--[[ rod luck and zone luck are multiplicative so both the player's equipment
		and the location can contribute to fish rarity without modifying either
		configuration at runtime.
	]]
	
	local zoneLuck = tonumber(zone:GetAttribute("LuckMultiplier")) or 1
	local finalLuck = rodStats.Luck * zoneLuck
	
	--[[ the fish, weight, and value are generated when the bite is created rather
		than after the minigame. the minigame determines whether the player
		catches the selected fish, not which fish they receive.
	]]
	
	local fishName, fishStats = chooseFish(finalLuck)

	if not fishName or not fishStats then
		bobber:Destroy()

		if beam then
			beam:Destroy()
		end

		humanoid.WalkSpeed = originalWalkSpeed
		humanoid.JumpPower = originalJumpPower

		return
	end

	local fishWeight = generateWeight(fishStats)

	local fishValue = calculateValue(fishStats, fishWeight)

	local session: Session = {
		Rod = rod,
		Zone = zone,
		Bobber = bobber,
		Beam = beam,
		CastTime = time(),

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
	-- if the rod is unequipped, the fishing session is cancelled.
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

	CATCH_EVENT:FireClient(player, "Casted")
	-- utilizing bite delay, while also taking note of the rod's lure speed
	task.delay(getBiteDelay(rodStats.LureSpeed), function()
		local currentSession = Sessions[player]
		if not currentSession then
			return
		end
		
		currentSession.HasBite = true

		Utils.CreateHighlight(character,.3)
		Utils.PlaySound(ReplicatedStorage.Assets.Sounds.Bite,rootPart)
		if bobber.Parent then
			local originalPosition = bobber.Position
			-- bobber tug effect if the player manages to catch a fish
			for _ = 1, 2 do
				local downTween = TweenService:Create(bobber, TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {Position = originalPosition - Vector3.new(0, 0.5, 0)})

				local upTween = TweenService:Create(bobber, TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {Position = originalPosition})

				downTween:Play()
				downTween.Completed:Wait()

				upTween:Play()
				upTween.Completed:Wait()
			end
		end
		-- this will be fired to a client, where it handles the hold minigame
		BITE_EVENT:FireClient(player, rodStats, currentSession.FishStats)
	end)
end)

CATCH_EVENT.OnServerEvent:Connect(function(player: Player, success: boolean)
	if typeof(success) ~= "boolean" then
		return
	end

	local session = Sessions[player]

	if not session or not session.HasBite then
		return
	end
	
	if success then
		Utils.CreateHighlight(player.Character,.5)
		Utils.PlaySound(ReplicatedStorage.Assets.Sounds.Catch,player.Character.HumanoidRootPart)
		
		CATCH_EVENT:FireClient(player, "Catch", {FishName = session.FishName, FishWeight = session.FishWeight})
		
		local dataTemplate = FISH_DATA_TEMPLATE
		
		--[[ fishes are represented as tools so they integrate with roblox's inventory
			system, while the item attribute allows other systems to identify them.
		]]
		
		local fish = Instance.new("Tool")
		fish.Name = session.FishName
		fish:SetAttribute("Item", "Fish")
		fish.RequiresHandle = true
		local fishModel = FISH_MODELS:FindFirstChild(session.FishName)

		if fishModel then
			local handle = fishModel:FindFirstChild("Handle")
			if not handle then
				warn("Handle missing for fish:", session.FishName)
				fish:Destroy()
				cleanupSession(player)
				return
			end
			
			handle = handle:Clone()
			
			local gripAttachment = handle:FindFirstChild("GripAttachment")
			if gripAttachment and gripAttachment:IsA("Attachment") then
				fish.Grip = gripAttachment.CFrame
			end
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
		CATCH_EVENT:FireClient(player, "Failed")
	end

	cleanupSession(player)
end)
FISH_SERVER_EVENT.OnServerEvent:Connect(function(player, action)
	if typeof(action) ~= "string" then
		return
	end
	
	local char = player.Character
	if not char then
		return
	end
	
	local leaderstats = player:FindFirstChild("leaderstats")
	if action == "Appraise" then
		for _, instance in char:GetChildren() do
			if not instance:IsA("Tool") or instance:GetAttribute("Item") ~= "Fish" then
				continue
			end
			-- getting the fish data that the player is currently holding
			local data = instance:FindFirstChild("Data")
			local value = data:FindFirstChild("Value")
			local weight = data:FindFirstChild("Weight")
			
			FISH_SERVER_EVENT:FireClient( player, "Appraise", {Name = instance.Name, Weight = weight.Value, Value = value.Value})
			break
		end

	elseif action == "SellHand" then
		local character = player.Character
		for _, instance in character:GetChildren() do
			if not instance:IsA("Tool") or instance:GetAttribute("Item") ~= "Fish" then
				continue
			end
			
			--[[ read the value before destroying the tool, because the tool's data folder
				contains the fish's stored value.
			]]
			local data = instance:FindFirstChild("Data")
			local value = data:FindFirstChild("Value")

			instance:Destroy()
			leaderstats.Cash.Value += value.Value
			
			FISH_SERVER_EVENT:FireClient(player, "SellHand", {Name = instance.Name, Value = value.Value})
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
		
		FISH_SERVER_EVENT:FireClient(player, "SellAll", {FishCount = fishCount, TotalValue = totalValue})
	end
end)
--[[ in case if players left or disconnected while fishing,
	this function handles the responsibility to clean up their
	fishing session. therefore, there are no fishing-related
	residual from the player that has left the server.
]]
Players.PlayerRemoving:Connect(function(player)
	cleanupSession(player)
end)
