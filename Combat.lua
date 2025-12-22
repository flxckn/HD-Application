local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")

local Crypt = require(ReplicatedStorage.Cryptware.Crypt)
local StateHandler = require(ReplicatedStorage.Shared.StateHandler)

-- credits: 3j72

local CombatSystem = Crypt.Register({ Name = "Combat" }).Expose({
	RE = {
		"ReplicateWeaponAttack",
		"ReplicateWeaponAttackHeavy",
		"BlockHolding",
		"ReplicatePerfectBlock",
		"ReplicateBlockHolding",
		"ReplicateBlockBreak"
	},
	RF = { "GetWeapon", "WeaponAttack", "WeaponAttackHeavy" }
})

-- max distance allowed between attacker and target
-- prevents clients from faking hits far away
local MAX_HIT_DISTANCE = 12

-- cooldown tuning
local LIGHT_COOLDOWN = 0.35
local HEAVY_COOLDOWN = 0.85
local HEAVY_CHAIN_COOLDOWN = 4

-- attack cooldown state per player
-- boolean is enough since timing is handled with task.delay
local attackCooldowns = {}
local heavyAttackCooldowns = {}

-- block related state
-- blockCooldowns prevents instant re-block spam
-- blockThreads lets us cancel cooldown timers safely
local blockCooldowns = {}
local blockThreads = {}

-- sprint vfx tracking only, no gameplay logic tied to this
local plrsSprinting = {}

local ReplicateVFX = ReplicatedStorage.RE:WaitForChild("ReplicateVFX")
local WeaponAssets = ReplicatedStorage.Assets:WaitForChild("Weapons")
local WalkSpeedRE = ReplicatedStorage.RE:WaitForChild("WalkSpeed")

-- fully clears a player from all runtime tables
-- important so no cooldowns or threads leak after leave
local function cleanupPlayer(player)
	attackCooldowns[player] = nil
	heavyAttackCooldowns[player] = nil
	blockCooldowns[player] = nil
	plrsSprinting[player] = nil

	if blockThreads[player] then
		task.cancel(blockThreads[player])
		blockThreads[player] = nil
	end
end

-- validates and normalizes a potential target
-- ensures humanoid exists, alive, and has a root part
local function resolveTarget(model)
	if not model or not model:IsA("Model") then
		return nil
	end

	local humanoid = model:FindFirstChildOfClass("Humanoid")
	local hrp = model:FindFirstChild("HumanoidRootPart")

	-- reject invalid or dead targets early
	if not humanoid or humanoid.Health <= 0 or not hrp then
		return nil
	end

	return {
		Model = model,
		Humanoid = humanoid,
		Root = hrp,
		Player = Players:GetPlayerFromCharacter(model)
	}
end

-- finds the currently equipped tool without relying on attributes
-- safer since exploiters can spoof attributes
local function getEquippedTool(character)
	if not character then return nil end

	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") then
			return child
		end
	end

	return nil
end

-- plays a weapon sound safely
-- this avoids errors if tool or sound folder is missing
local function playToolSound(player, soundName, timePos)
	local character = player.Character
	if not character then return end

	local tool = getEquippedTool(character)
	if not tool then return end

	local replicateFolder = tool:FindFirstChild("Replicate")
	if not replicateFolder then return end

	local sound = replicateFolder:FindFirstChild(soundName)
	if sound and sound:IsA("Sound") then
		if timePos then
			sound.TimePosition = timePos
		end
		sound:Play()
	end
end

-- locks all attack requests for a duration
-- used for both light and heavy attacks
local function lockAttack(player, duration)
	attackCooldowns[player] = true
	task.delay(duration, function()
		attackCooldowns[player] = nil
	end)
end

-- separate lock for heavy attacks
-- prevents chaining heavy hits back to back
local function lockHeavy(player, duration)
	heavyAttackCooldowns[player] = true
	task.delay(duration, function()
		heavyAttackCooldowns[player] = nil
	end)
end

function CombatSystem:PlayerRemoving(player)
	cleanupPlayer(player)
end

-- gives player their weapon and enforces one-weapon rule
-- server owns this to prevent duping
function CombatSystem:GetWeapon(player)
	player:SetAttribute("Weapon", "Spear")

	for _, obj in ipairs(player.Backpack:GetChildren()) do
		if obj:IsA("Tool") then
			obj:Destroy()
		end
	end

	local spearTemplate = WeaponAssets:FindFirstChild("Spear")
	if spearTemplate then
		local spear = spearTemplate:Clone()
		spear:SetAttribute("Owner", player.UserId)
		spear.Parent = player.Backpack
	end

	return player:GetAttribute("Weapon")
end

-- sprint vfx replication
-- server rebroadcasts so everyone sees the same state
ReplicateVFX.OnServerEvent:Connect(function(player, vfxType, active)
	if not player.Character then return end

	if vfxType == "Sprint" then
		plrsSprinting[player] = active == true
		ReplicateVFX:FireAllClients("Sprint", player.Character, plrsSprinting[player])
	end
end)

-- block state handler
-- client only requests, server decides if allowed
CombatSystem.BlockHolding:Connect(function(player, set)
	local character = player.Character
	if not character then return end

	if set == true then
		-- prevents spam re-blocking
		if blockCooldowns[player] then return end

		-- blocking while stunned or canceled is not allowed
		if character:GetAttribute("Stunned")
			or character:GetAttribute("Blocking")
			or character:GetAttribute("AttackCanceled") then
			character:SetAttribute("Blocking", nil)
			return
		end

		blockCooldowns[player] = true

		-- store server timestamp for parry timing
		character:SetAttribute("Blocking", os.clock())
		character.Humanoid.WalkSpeed = 1

		CombatSystem.ReplicateBlockHolding:FireAll({
			weapon = player:GetAttribute("Weapon"),
			targets = { { Model = character } },
			attacker = player,
			enabled = true
		})
	else
		-- stopping block
		character:SetAttribute("Blocking", nil)

		-- restore speed unless stunned by something else
		if not character:GetAttribute("Stunned") then
			character.Humanoid.WalkSpeed = 12
		end

		CombatSystem.ReplicateBlockHolding:FireAll({
			weapon = player:GetAttribute("Weapon"),
			targets = { { Model = character } },
			attacker = player,
			enabled = false
		})

		-- cooldown window before blocking again
		if blockThreads[player] then
			task.cancel(blockThreads[player])
		end

		blockThreads[player] = task.delay(0.75, function()
			blockCooldowns[player] = nil
			blockThreads[player] = nil
		end)
	end
end)

-- HEAVY ATTACK
-- higher damage, guard break, longer recovery
function CombatSystem:WeaponAttackHeavy(player, targets)
	if attackCooldowns[player] then
		return { status = "cooldown" }
	end

	if heavyAttackCooldowns[player] then
		return { status = "heavy_cooldown" }
	end

	lockAttack(player, HEAVY_COOLDOWN)
	lockHeavy(player, HEAVY_CHAIN_COOLDOWN)

	local character = player.Character
	if not character then
		return { status = "invalid_character" }
	end

	-- prevents attacking while already interrupted
	if character:GetAttribute("Hit")
		or character:GetAttribute("AttackCanceled") then
		return { status = "invalid_state" }
	end

	local attackerRoot = character:FindFirstChild("HumanoidRootPart")
	if not attackerRoot then
		return { status = "no_root" }
	end

	local validTargets = {}

	-- server validates distance instead of trusting client
	for _, model in ipairs(targets or {}) do
		local target = resolveTarget(model)
		if target then
			local dist = (attackerRoot.Position - target.Root.Position).Magnitude
			if dist <= MAX_HIT_DISTANCE then
				table.insert(validTargets, target)
			end
		end
	end

	if #validTargets == 0 then
		return { status = "no_valid_targets" }
	end

	for _, target in ipairs(validTargets) do
		local blockedAt = target.Model:GetAttribute("Blocking")

		-- heavy attack always breaks block if blocking
		if blockedAt then
			playToolSound(player, "BlockBreak")

			target.Model:SetAttribute("Blocking", nil)
			target.Model:SetAttribute("Stunned", true)

			self.ReplicateBlockBreak:FireAll({
				attacker = player,
				targets = { target },
				weapon = player:GetAttribute("Weapon"),
			})

			if target.Player then
				CombatSystem.BlockHolding:Fire(target.Player, false)
			end

			target.Humanoid:TakeDamage(25)

			task.delay(3, function()
				target.Model:SetAttribute("Stunned", nil)
			end)
		else
			playToolSound(player, "Hit")
			target.Humanoid:TakeDamage(35)
		end
	end

	self.ReplicateWeaponAttackHeavy:FireAll({
		attacker = player,
		targets = validTargets,
		weapon = player:GetAttribute("Weapon"),
	})

	return { status = "success", hits = #validTargets }
end

-- LIGHT ATTACK
-- fast, chainable, can be blocked or parried
function CombatSystem:WeaponAttack(player, targets)
	if attackCooldowns[player] then
		return { status = "cooldown" }
	end

	lockAttack(player, LIGHT_COOLDOWN)

	local character = player.Character
	if not character then
		return { status = "invalid_character" }
	end

	if character:GetAttribute("Hit")
		or character:GetAttribute("AttackCanceled") then
		return { status = "invalid_state" }
	end

	local attackerRoot = character:FindFirstChild("HumanoidRootPart")
	if not attackerRoot then
		return { status = "no_root" }
	end

	local validTargets = {}

	for _, model in ipairs(targets or {}) do
		local target = resolveTarget(model)
		if target then
			local dist = (attackerRoot.Position - target.Root.Position).Magnitude
			if dist <= MAX_HIT_DISTANCE then
				table.insert(validTargets, target)
			end
		end
	end

	if #validTargets == 0 then
		return { status = "no_valid_targets" }
	end

	for _, target in ipairs(validTargets) do
		local blockedAt = target.Model:GetAttribute("Blocking")

		-- parry window uses server-side time only
		if blockedAt and time() - tonumber(blockedAt) <= 0.8 then
			playToolSound(player, "Parry", 0.12)

			-- attacker punished for bad timing
			character:SetAttribute("AttackCanceled", true)
			character:SetAttribute("Stunned", true)

			WalkSpeedRE:FireClient(player, 1)

			task.delay(3, function()
				WalkSpeedRE:FireClient(player, 12, true)
				character:SetAttribute("AttackCanceled", nil)
				character:SetAttribute("Stunned", nil)
			end)

			self.ReplicatePerfectBlock:FireAll({
				attacker = player,
				targets = { target },
				weapon = player:GetAttribute("Weapon"),
			})
		else
			-- clean hit
			playToolSound(player, "Hit")
			target.Humanoid:TakeDamage(7)

			self.ReplicateWeaponAttack:FireAll({
				attacker = player,
				targets = validTargets,
				weapon = player:GetAttribute("Weapon"),
			})
		end
	end

	return { status = "success", hits = #validTargets }
end

Players.PlayerRemoving:Connect(cleanupPlayer)

return CombatSystem
