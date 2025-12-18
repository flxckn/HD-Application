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

-- basic rules / tuning
local MAX_HIT_DISTANCE = 12
local LIGHT_COOLDOWN = 0.35
local HEAVY_COOLDOWN = 0.85
local HEAVY_CHAIN_COOLDOWN = 4

-- cooldown maps
local attackCooldowns: { [Player]: boolean } = {}
local heavyAttackCooldowns: { [Player]: boolean } = {}

-- block maps
local blockCooldowns: { [Player]: boolean } = {}
local blockThreads: { [Player]: thread? } = {}

-- vfx replication helper
local ReplicateVFX = ReplicatedStorage.RE:WaitForChild("ReplicateVFX")

-- weapon assets
local WeaponAssets = ReplicatedStorage.Assets:WaitForChild("Weapons")

-- speed helper for the parry stun
local WalkSpeedRE = ReplicatedStorage.RE:WaitForChild("WalkSpeed")

-- sprint state replicated to everyone (for vfx only)
local plrsSprinting: { [Player]: boolean } = {}

local function cleanupPlayer(player: Player)
	attackCooldowns[player] = nil
	heavyAttackCooldowns[player] = nil
	blockCooldowns[player] = nil
	plrsSprinting[player] = nil

	if blockThreads[player] then
		task.cancel(blockThreads[player])
		blockThreads[player] = nil
	end
end

-- converts a Model into something we can safely use (works for players + npcs)
local function resolveTarget(model)
	if not model or not model:IsA("Model") then
		return nil
	end

	local humanoid = model:FindFirstChildOfClass("Humanoid")
	local hrp = model:FindFirstChild("HumanoidRootPart")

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

local function getEquippedTool(character: Model)
	if not character then return nil end
	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") then
			return child
		end
	end
	return nil
end

local function playToolSound(player: Player, soundName: string, timePos: number?)
	local character = player.Character
	if not character then return end

	local tool = getEquippedTool(character)
	if not tool then return end

	local replicateFolder = tool:FindFirstChild("Replicate")
	if not replicateFolder then return end

	local s = replicateFolder:FindFirstChild(soundName)
	if s and s:IsA("Sound") then
		if timePos then
			s.TimePosition = timePos
		end
		s:Play()
	end
end

local function lockAttack(player: Player, duration: number)
	attackCooldowns[player] = true
	task.delay(duration, function()
		attackCooldowns[player] = nil
	end)
end

local function lockHeavy(player: Player, duration: number)
	heavyAttackCooldowns[player] = true
	task.delay(duration, function()
		heavyAttackCooldowns[player] = nil
	end)
end

function CombatSystem:PlayerRemoving(player: Player)
	cleanupPlayer(player)
end

-- gives the player a weapon tool and sets their Weapon attribute
function CombatSystem:GetWeapon(player: Player)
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

-- sprint vfx replication (client tells server, server tells everyone)
ReplicateVFX.OnServerEvent:Connect(function(player, vfxType, active)
	if not player.Character then
		return
	end

	if vfxType == "Sprint" then
		plrsSprinting[player] = active == true
		ReplicateVFX:FireAllClients("Sprint", player.Character, plrsSprinting[player])
	end
end)

-- client tells server they started / stopped holding block
CombatSystem.BlockHolding:Connect(function(player: Player, set: boolean)
	local character = player.Character
	if not character then return end

	if set == true then
		if blockCooldowns[player] then
			return
		end

		if character:GetAttribute("Stunned") or character:GetAttribute("Blocking") or character:GetAttribute("AttackCanceled") then
			character:SetAttribute("Blocking", nil)
			return
		end

		blockCooldowns[player] = true

		-- store the time they started holding block (server time)
		character:SetAttribute("Blocking", os.clock())
		character.Humanoid.WalkSpeed = 1

		CombatSystem.ReplicateBlockHolding:FireAll({
			weapon = player:GetAttribute("Weapon"),
			targets = { { Model = character } },
			attacker = player,
			enabled = true
		})
	else
		character:SetAttribute("Blocking", nil)

		if not character:GetAttribute("Stunned") then
			character.Humanoid.WalkSpeed = 12
		end

		CombatSystem.ReplicateBlockHolding:FireAll({
			weapon = player:GetAttribute("Weapon"),
			targets = { { Model = character } },
			attacker = player,
			enabled = false
		})

		-- small delay before they can instantly re-block again
		if blockThreads[player] then
			task.cancel(blockThreads[player])
		end

		blockThreads[player] = task.delay(0.75, function()
			blockCooldowns[player] = nil
			blockThreads[player] = nil
		end)
	end
end)

-- HEAVY ATTACK (bigger damage, block break, longer cooldown)
function CombatSystem:WeaponAttackHeavy(player: Player, targets: { Model })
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

	if character:GetAttribute("Hit") then
		return { status = "already_hit" }
	end

	if character:GetAttribute("AttackCanceled") then
		return { status = "attack_canceled" }
	end

	local attackerRoot = character:FindFirstChild("HumanoidRootPart")
	if not attackerRoot then
		return { status = "no_root" }
	end

	-- validate targets (alive + within range)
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

		if blockedAt then
			playToolSound(player, "BlockBreak")

			target.Model:SetAttribute("Blocking", nil)
			target.Model:SetAttribute("Stunned", true)

			self.ReplicateBlockHolding:FireAll({
				weapon = player:GetAttribute("Weapon"),
				targets = { target },
				attacker = player,
				enabled = false
			})

			self.ReplicateBlockBreak:FireAll({
				attacker = player,
				targets = { target },
				weapon = player:GetAttribute("Weapon"),
			})

			-- if the target is a player, force their local block to stop too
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
			target.Model:SetAttribute("Stunned", true)

			task.defer(function()
				while task.wait() do
					if not target.Model:GetAttribute("Stunned") then
						break
					end
					local h = target.Model:FindFirstChildOfClass("Humanoid")
					if h then
						h.WalkSpeed = 1
					else
						break
					end
				end
			end)

			task.delay(1.5, function()
				target.Model:SetAttribute("Stunned", nil)
			end)
		end
	end

	-- replicate heavy hit to everyone (for hit anims / vfx)
	self.ReplicateWeaponAttackHeavy:FireAll({
		attacker = player,
		targets = validTargets,
		weapon = player:GetAttribute("Weapon"),
	})

	return {
		status = "success",
		hits = #validTargets
	}
end

-- LIGHT ATTACK (fast hits, can be blocked/parried)
function CombatSystem:WeaponAttack(player: Player, targets: { Model })
	if attackCooldowns[player] then
		return { status = "cooldown" }
	end

	lockAttack(player, LIGHT_COOLDOWN)

	local character = player.Character
	if not character then
		return { status = "invalid_character" }
	end

	if character:GetAttribute("Hit") then
		return { status = "already_hit" }
	end

	if character:GetAttribute("AttackCanceled") then
		return { status = "attack_canceled" }
	end

	local attackerRoot = character:FindFirstChild("HumanoidRootPart")
	if not attackerRoot then
		return { status = "no_root" }
	end

	-- validate targets (alive + within range)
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
		local hits = (target.Model:GetAttribute("BlockHits") or 0) + 1
		local blockedAt = target.Model:GetAttribute("Blocking")

		-- perfect block/parry window check (uses server time stored in Blocking attribute)
		local perfectBlock = false
		if target.Model.Name == "Parry" then
			perfectBlock = true
		elseif blockedAt then
			local elapsed = time() - tonumber(blockedAt)
			if elapsed <= 0.8 and elapsed >= 0 then
				perfectBlock = true
			end
		end

		if perfectBlock then
			playToolSound(player, "Parry", 0.12)

			-- attacker gets canceled + stunned for a bit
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
		elseif blockedAt then
			-- normal block: stack hits and sometimes break guard
			target.Model:SetAttribute("BlockHits", hits > 15 and 1 or hits)

			local shouldBlockBreak = (
				(hits == 5 and math.random(1, 3))
					or (hits == 10 and math.random(1, 2))
					or (hits == 15 and 1)
			) == 1

			if shouldBlockBreak then
				playToolSound(player, "BlockBreak")

				target.Model:SetAttribute("Blocking", nil)
				target.Model:SetAttribute("Stunned", true)

				self.ReplicateBlockHolding:FireAll({
					weapon = player:GetAttribute("Weapon"),
					targets = { target },
					attacker = player,
					enabled = false
				})

				self.ReplicateBlockBreak:FireAll({
					attacker = player,
					targets = { target },
					weapon = player:GetAttribute("Weapon"),
				})

				if target.Player then
					CombatSystem.BlockHolding:Fire(target.Player, false)
				end

				task.delay(3, function()
					target.Model:SetAttribute("Stunned", nil)
				end)
			else
				playToolSound(player, "Shield")
			end
		else
			-- clean hit (not blocking)
			playToolSound(player, "Hit")

			target.Humanoid:TakeDamage(7)
			target.Model:SetAttribute("Hit", true)

			task.delay(0.75, function()
				target.Model:SetAttribute("Hit", false)
			end)

			self.ReplicateWeaponAttack:FireAll({
				attacker = player,
				targets = validTargets,
				weapon = player:GetAttribute("Weapon"),
			})
		end
	end

	return {
		status = "success",
		hits = #validTargets
	}
end

Players.PlayerRemoving:Connect(cleanupPlayer)

return CombatSystem
