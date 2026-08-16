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

	if not handle or not handle:IsA("BasePart") then
		return createBobber(targetPosition), nil
	end

	local attachment = handle:FindFirstChild("Point")

	if not attachment or not attachment:IsA("Attachment") then
		return createBobber(targetPosition), nil
	end

	local startPosition = attachment.WorldPosition
	local bobber = createBobber(startPosition)
	local beam = createLine(rod, bobber)

	--[[ the midpoint acts as the control point for the bezier curve.
		raising its Y position makes the bobber travel upwards before
		falling towards the target, giving the cast a more natural arc.
	]]

	local midpoint = (startPosition + targetPosition) / 2 + Vector3.new(0, 8, 0)

	local duration = 0.4
	local startTime = time()

	local connection
	connection = RunService.Heartbeat:Connect(function()
		local elapsed = time() - startTime
		local alpha = math.clamp(elapsed / duration, 0, 1)

		--[[ the inverse represents how much influence the starting point
			still has over the bobber's position. as alpha approaches 1,
			the target position becomes more influential.
		]]

		local inverse = 1 - alpha

		--[[ quadratic bezier interpolation is used here to smoothly move
			the bobber from the rod to the target. the midpoint controls
			the height of the arc without requiring physics or a projectile.
		]]

		local position = (inverse * inverse) * startPosition + (2 * inverse * alpha) * midpoint + (alpha * alpha) * targetPosition

		bobber.Position = position

		--[[ once the animation reaches its final point, the heartbeat
			connection is no longer needed and can be disconnected.
			the small Y offset keeps the bobber slightly above the water.
		]]

		if alpha >= 1 then
			connection:Disconnect()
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

--[[ creates the fish tool upon successful catch. it works by checking the fish caught from
	the current session and made it act as a handle for roblox's default tool system. it also
	stores the fish value and weight in values inside FishData for selling and appraisal.
	fishweight is stored inside attribute for data saving purposes. upon rejoining, it will
	rescale the handle based off the fish's weight.
]]

local function createFish(player: Player, session: Session): Tool?
	local fishName = session.FishName
	local fishModel = fishName and FISH_MODELS:FindFirstChild(fishName)

	if not fishModel then
		warn("Fish model not found:", fishName)
		return nil
	end

	local handle = fishModel:FindFirstChild("Handle")

	if not handle or not handle:IsA("BasePart") then
		warn("Handle missing for fish:", fishName)
		return nil
	end

	local fish = Instance.new("Tool")
	fish.Name = fishName
	fish.RequiresHandle = true
	fish:SetAttribute("Item", "Fish")

	local clonedHandle = handle:Clone()
	local fishStats = session.FishStats
	local weight = session.FishWeight or 0

	if fishStats then
		local weightRange = fishStats.MaxWeight - fishStats.MinWeight
		local progress = math.clamp((weight - fishStats.MinWeight) / weightRange, 0, 1)

		local scale = 0.8 + progress * 0.7

		clonedHandle.Size *= scale
		fish:SetAttribute("Scale", scale)
	end

	local gripAttachment = clonedHandle:FindFirstChild("GripAttachment")

	if gripAttachment and gripAttachment:IsA("Attachment") then
		fish.Grip = gripAttachment.CFrame
	end

	clonedHandle.Parent = fish
	
	local data = FISH_DATA_TEMPLATE:Clone()
	data.Name = "Data"
	data.Parent = fish

	data.Value.Value = session.FishValue or 0
	data.Weight.Value = weight

	return fish
end

--[[ appraises the fish currently equipped by the player. the server reads the fish's data
	folder rather than trusting the client to provide the fish's weight or value. since both affect the player's economy.
	therefore it must remain server-authoritative.
]]

local function appraiseFish(player: Player)
	local character = player.Character
	if not character then
		return
	end

	for _, instance in character:GetChildren() do
		if not instance:IsA("Tool") then
			continue
		end

		if instance:GetAttribute("Item") ~= "Fish" then
			continue
		end

		local data = instance:FindFirstChild("Data")
		if not data then
			return
		end

		local value = data:FindFirstChild("Value")
		local weight = data:FindFirstChild("Weight")

		if not value or not weight then
			return
		end

		FISH_SERVER_EVENT:FireClient(player, "Appraise", {Name = instance.Name, Weight = weight.Value, Value = value.Value})
		return
	end
end

--[[ sells the fish currently held by the player. the fish's stored value is read before the tool is destroyed.
	this prevents the inventory item from being removed before its economic value has been transferred to the 
	player's cash balance.
]]

local function sellHeldFish(player: Player)
	local character = player.Character
	if not character then
		return
	end

	local leaderstats = player:FindFirstChild("leaderstats")
	local cash = leaderstats and leaderstats:FindFirstChild("Cash")

	if not cash then
		return
	end

	for _, instance in character:GetChildren() do
		if not instance:IsA("Tool") then
			continue
		end

		if instance:GetAttribute("Item") ~= "Fish" then
			continue
		end

		local data = instance:FindFirstChild("Data")
		local value = data and data:FindFirstChild("Value")

		if not value then
			return
		end

		local fishName = instance.Name
		local fishValue = value.Value

		instance:Destroy()
		cash.Value += fishValue

		FISH_SERVER_EVENT:FireClient(player, "SellHand", {Name = fishName, Value = fishValue})
		return
	end
end

--[[ sells every fish owned by the player .the player's character and backpack are processed separately because
	an equipped tool exists under the character while an unequipped tool exists under the backpack. instead of modifying cash
	once for every fish, the values are accumulated first and applied as a single transaction.
]]

local function sellAllFish(player: Player)
	local leaderstats = player:FindFirstChild("leaderstats")
	local cash = leaderstats and leaderstats:FindFirstChild("Cash")

	if not cash then
		return
	end

	local totalValue = 0
	local fishCount = 0

	local function processContainer(container: Instance)
		for _, instance in container:GetChildren() do
			if not instance:IsA("Tool") then
				continue
			end

			if instance:GetAttribute("Item") ~= "Fish" then
				continue
			end

			local data = instance:FindFirstChild("Data")
			local value = data and data:FindFirstChild("Value")

			if not value then
				continue
			end

			totalValue += value.Value
			fishCount += 1

			instance:Destroy()
		end
	end

	local character = player.Character

	if character then
		processContainer(character)
	end

	processContainer(player.Backpack)

	cash.Value += totalValue

	FISH_SERVER_EVENT:FireClient(player, "SellAll", {FishCount = fishCount, TotalValue = totalValue})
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
	
	--[[ the clamp to zone function works as a boundary,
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
	
	if not success then
		Utils.PlaySound(Assets.Sounds.Fail, player.Character.PrimaryPart)
		CATCH_EVENT:FireClient(player, "Failed")
		cleanupSession(player)
		return
	end

	local fish = createFish(player, session)
	
	if not fish then
		cleanupSession(player)
		return
	end

	fish.Parent = player.Backpack

	CATCH_EVENT:FireClient(player, "Catch", {FishName = session.FishName, FishWeight = session.FishWeight})

	cleanupSession(player)
end)

--[[ this event acts as the networking entry point for inventory actions related to fishing.
	the client only sends an action name. it never supplies the fish, weight, value, or cash amount. 
	each operation retrieves its data from server-owned instances before performing the requested action.
]]

FISH_SERVER_EVENT.OnServerEvent:Connect(function(player: Player, action: string)
	if typeof(action) ~= "string" then
		return
	end

	if action == "Appraise" then
		appraiseFish(player)
		return
	end

	if action == "SellHand" then
		sellHeldFish(player)
		return
	end

	if action == "SellAll" then
		sellAllFish(player)
	end
end)

Players.PlayerRemoving:Connect(function(player)
	cleanupSession(player)
end)
