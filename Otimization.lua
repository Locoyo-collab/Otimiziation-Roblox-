--!strict
local Players = game:GetService("Players")
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local Workspace = game:GetService("Workspace")

local TOTAL_LOADING_DURATION = 15.0
local STRIP_LOCAL_PLAYER_COSMETICS = false -- Deixe true apenas se quiser remover a skin do proprio personagem tambem

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

-- ============================================================================
-- 1. JANITOR
-- ============================================================================
type CleanupTask = RBXScriptConnection | Instance | thread | (() -> ()) | { Destroy: (any) -> () }

local Janitor = {}
Janitor.__index = Janitor

function Janitor.new()
	return setmetatable({ _tasks = {} :: { CleanupTask } }, Janitor)
end

function Janitor:Add<T>(taskItem: T): T
	table.insert(self._tasks, taskItem :: any)
	return taskItem
end

function Janitor:Cleanup()
	for i = #self._tasks, 1, -1 do
		local item = self._tasks[i]
		local t = typeof(item)
		if t == "RBXScriptConnection" then
			(item :: RBXScriptConnection):Disconnect()
		elseif t == "Instance" then
			pcall(function()
				(item :: Instance):Destroy()
			end)
		elseif t == "thread" then
			pcall(task.cancel, item :: thread)
		elseif t == "function" then
			pcall(item :: () -> ())
		elseif t == "table" and type((item :: any).Destroy) == "function" then
			pcall(function()
				(item :: any):Destroy()
			end)
		end
	end
	table.clear(self._tasks)
end

local rootJanitor = Janitor.new()

-- ============================================================================
-- 2. TASK SCHEDULER
-- ============================================================================
local TaskScheduler = {}
TaskScheduler.__index = TaskScheduler

function TaskScheduler.new(budgetMs: number)
	local self = setmetatable({
		_queue = {} :: { () -> () },
		_budget = math.clamp(budgetMs / 1000, 0.0005, 0.008),
		_conn = nil :: RBXScriptConnection?,
	}, TaskScheduler)

	self._conn = RunService.Heartbeat:Connect(function()
		local start = os.clock()
		local idx = 1
		while idx <= #self._queue do
			local job = self._queue[idx]
			idx += 1
			local ok, err = pcall(job)
			if not ok then
				warn("[TaskScheduler]", err)
			end
			if (os.clock() - start) >= self._budget then
				break
			end
		end
		if idx > 1 then
			local rest = {}
			for i = idx, #self._queue do
				table.insert(rest, self._queue[i])
			end
			self._queue = rest
		end
	end)

	return self
end

function TaskScheduler:Enqueue(job: () -> ())
	table.insert(self._queue, job)
end

function TaskScheduler:Destroy()
	if self._conn then
		self._conn:Disconnect()
		self._conn = nil
	end
	table.clear(self._queue)
end

local scheduler = rootJanitor:Add(TaskScheduler.new(2.0))

-- ============================================================================
-- 3. OBJECT POOL
-- ============================================================================
local ObjectPool = {}
ObjectPool.__index = ObjectPool

function ObjectPool.new(template: Instance, parent: Instance, initialSize: number, maxSize: number)
	local self = setmetatable({
		_template = template,
		_parent = parent,
		_inactive = {} :: { Instance },
		_maxSize = math.max(initialSize, maxSize),
	}, ObjectPool)

	for _ = 1, math.clamp(initialSize, 0, self._maxSize) do
		local clone = template:Clone()
		if clone:IsA("BasePart") then
			clone.Anchored = true
			clone.CanCollide = false
		end
		clone.Parent = nil
		table.insert(self._inactive, clone)
	end
	return self
end

function ObjectPool:Acquire(): Instance
	local obj = table.remove(self._inactive)
	if not obj then
		obj = self._template:Clone()
		if obj:IsA("BasePart") then
			obj.Anchored = true
			obj.CanCollide = false
		end
	end
	obj.Parent = self._parent
	return obj
end

function ObjectPool:Release(obj: Instance)
	if #self._inactive >= self._maxSize then
		obj:Destroy()
		return
	end
	obj.Parent = nil
	table.insert(self._inactive, obj)
end

function ObjectPool:Destroy()
	for _, obj in ipairs(self._inactive) do
		obj:Destroy()
	end
	table.clear(self._inactive)
end

local fxTemplate = Instance.new("Part")
fxTemplate.Name = "PooledFxMarker"
fxTemplate.Size = Vector3.new(0.5, 0.5, 0.5)
fxTemplate.Transparency = 1
fxTemplate.Anchored = true
fxTemplate.CanCollide = false
local fxPool = rootJanitor:Add(ObjectPool.new(fxTemplate, Workspace, 4, 32))
fxTemplate:Destroy()

-- ============================================================================
-- 4. REDUCAO VISUAL LOCAL + REMOVER SKINS DE PERSONAGENS (FPS)
-- ============================================================================
local function applyAggressiveClientFps()
	-- Iluminacao e pos-efeitos locais
	Lighting.GlobalShadows = false
	Lighting.ShadowSoftness = 0
	Lighting.EnvironmentSpecularScale = 0
	Lighting.EnvironmentDiffuseScale = 0

	for _, child in ipairs(Lighting:GetChildren()) do
		if child:IsA("PostEffect") then
			child.Enabled = false
		end
	end

	-- Decoracao de terreno (se existir)
	local terrain = Workspace:FindFirstChildOfClass("Terrain")
	if terrain then
		pcall(function()
			terrain.Decoration = false
		end)
	end

	workspace:SetAttribute("ParticleScale", 0.1)
	player:SetAttribute("GraphicsPreset", "Potato")
end

local function stripCharacterSkinLocal(character: Model)
	-- Remove acessorios, roupas e camadas pesadas apenas no cliente
	for _, desc in ipairs(character:GetDescendants()) do
		if desc:IsA("Accessory")
			or desc:IsA("Shirt")
			or desc:IsA("Pants")
			or desc:IsA("ShirtGraphic")
			or desc:IsA("SurfaceAppearance")
			or desc:IsA("CharacterMesh")
		then
			pcall(function()
				desc:Destroy()
			end)
		elseif desc:IsA("Decal") and desc.Name ~= "face" then
			desc.Transparency = 1
		elseif desc:IsA("BasePart") then
			desc.Material = Enum.Material.SmoothPlastic
			if desc:IsA("MeshPart") then
				desc.TextureID = ""
			end
		end
	end
end

local function hookPlayerSkins()
	local function watchPlayer(target: Player)
		if target == player and not STRIP_LOCAL_PLAYER_COSMETICS then
			return
		end

		if target.Character then
			scheduler:Enqueue(function()
				if target.Character then
					stripCharacterSkinLocal(target.Character)
				end
			end)
		end

		local conn = target.CharacterAdded:Connect(function(char: Model)
			task.defer(function()
				stripCharacterSkinLocal(char)
			end)
		end)
		rootJanitor:Add(conn)
	end

	for _, plr in ipairs(Players:GetPlayers()) do
		watchPlayer(plr)
	end
	rootJanitor:Add(Players.PlayerAdded:Connect(watchPlayer))
end

local cullAccum = 0
local cullConn = RunService.Heartbeat:Connect(function(dt: number)
	cullAccum += dt
	if cullAccum < 0.25 then
		return
	end
	cullAccum = 0

	local cam = Workspace.CurrentCamera
	if not cam then
		return
	end
	local camPos = cam.CFrame.Position
	local maxDistSq = 90 * 90

	for _, inst in ipairs(CollectionService:GetTagged("CullableEffect")) do
		if inst:IsA("ParticleEmitter") or inst:IsA("Beam") or inst:IsA("Trail") then
			local parent = inst.Parent
			local pos: Vector3? = nil
			if parent and parent:IsA("BasePart") then
				pos = parent.Position
			elseif parent and parent:IsA("Attachment") then
				pos = parent.WorldPosition
			end
			if pos then
				local d = pos - camPos
				inst.Enabled = (d.X * d.X + d.Y * d.Y + d.Z * d.Z) <= maxDistSq
			end
		end
	end
end)
rootJanitor:Add(cullConn)

-- ============================================================================
-- 5. NETWORK HYGIENE (Cliente)
-- ============================================================================
local lastSendTime = 0
local function sendActionSafe(kind: string, value: number)
	local now = workspace:GetServerTimeNow()
	if (now - lastSendTime) < 0.12 then
		return
	end
	lastSendTime = now

	local remotes = ReplicatedStorage:FindFirstChild("Remotes")
	local actionRemote = remotes and remotes:FindFirstChild("PlayerAction")
	if actionRemote and actionRemote:IsA("RemoteEvent") then
		actionRemote:FireServer(kind, math.clamp(value, -1000, 1000))
	end
end

task.spawn(function()
	local remotes = ReplicatedStorage:WaitForChild("Remotes", 3)
	local batchRemote = remotes and remotes:FindFirstChild("BatchEvents")
	if batchRemote and batchRemote:IsA("RemoteEvent") then
		rootJanitor:Add(batchRemote.OnClientEvent:Connect(function(batch: any)
			if typeof(batch) == "table" then
				scheduler:Enqueue(function()
					local marker = fxPool:Acquire()
					task.delay(0.1, function()
						fxPool:Release(marker)
					end)
				end)
			end
		end))
	end
end)

-- ============================================================================
-- 6. UI DE CARREGAMENTO ("OTIMIZAÇÃO ATIVADA" - 15s)
-- ============================================================================
local COLORS = {
	Background = Color3.fromRGB(0, 0, 0),
	Surface = Color3.fromRGB(10, 10, 10),
	PrimaryText = Color3.fromRGB(255, 255, 255),
	SecondaryText = Color3.fromRGB(179, 179, 179),
	Track = Color3.fromRGB(38, 38, 38),
	Fill = Color3.fromRGB(255, 255, 255),
}

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "OptimizationLoadingGui"
screenGui.IgnoreGuiInset = true
screenGui.ResetOnSpawn = false
screenGui.DisplayOrder = 1000
screenGui.Parent = playerGui

local rootFrame = Instance.new("Frame")
rootFrame.Size = UDim2.fromScale(1, 1)
rootFrame.BackgroundColor3 = COLORS.Background
rootFrame.BackgroundTransparency = 1
rootFrame.BorderSizePixel = 0
rootFrame.Parent = screenGui

local container = Instance.new("Frame")
container.AnchorPoint = Vector2.new(0.5, 0.5)
container.Position = UDim2.fromScale(0.5, 0.5)
container.Size = UDim2.fromScale(0.7, 0.32)
container.BackgroundColor3 = COLORS.Surface
container.BackgroundTransparency = 1
container.BorderSizePixel = 0
container.Parent = rootFrame

local aspect = Instance.new("UIAspectRatioConstraint")
aspect.AspectRatio = 2.4
aspect.DominantAxis = Enum.DominantAxis.Width
aspect.Parent = container

local sizeConstraint = Instance.new("UISizeConstraint")
sizeConstraint.MinSize = Vector2.new(260, 120)
sizeConstraint.MaxSize = Vector2.new(760, 340)
sizeConstraint.Parent = container

local titleLabel = Instance.new("TextLabel")
titleLabel.AnchorPoint = Vector2.new(0.5, 0)
titleLabel.Position = UDim2.fromScale(0.5, 0.14)
titleLabel.Size = UDim2.fromScale(0.95, 0.28)
titleLabel.BackgroundTransparency = 1
titleLabel.Text = "OTIMIZAÇÃO ATIVADA"
titleLabel.TextColor3 = COLORS.PrimaryText
titleLabel.TextTransparency = 1
titleLabel.Font = Enum.Font.GothamBold
titleLabel.TextScaled = true
titleLabel.Parent = container

local titleTextConstraint = Instance.new("UITextSizeConstraint")
titleTextConstraint.MinTextSize = 16
titleTextConstraint.MaxTextSize = 44
titleTextConstraint.Parent = titleLabel

local statusLabel = Instance.new("TextLabel")
statusLabel.AnchorPoint = Vector2.new(0.5, 0)
statusLabel.Position = UDim2.fromScale(0.5, 0.46)
statusLabel.Size = UDim2.fromScale(0.85, 0.14)
statusLabel.BackgroundTransparency = 1
statusLabel.Text = "Ajustando recursos..."
statusLabel.TextColor3 = COLORS.SecondaryText
statusLabel.TextTransparency = 1
statusLabel.Font = Enum.Font.BuilderSans
statusLabel.TextScaled = true
statusLabel.Parent = container

local statusTextConstraint = Instance.new("UITextSizeConstraint")
statusTextConstraint.MinTextSize = 11
statusTextConstraint.MaxTextSize = 20
statusTextConstraint.Parent = statusLabel

local barTrack = Instance.new("Frame")
barTrack.AnchorPoint = Vector2.new(0.5, 0)
barTrack.Position = UDim2.fromScale(0.5, 0.68)
barTrack.Size = UDim2.fromScale(0.76, 0.045)
barTrack.BackgroundColor3 = COLORS.Track
barTrack.BackgroundTransparency = 1
barTrack.BorderSizePixel = 0
barTrack.Parent = container

local trackCorner = Instance.new("UICorner")
trackCorner.CornerRadius = UDim.new(1, 0)
trackCorner.Parent = barTrack

local barFill = Instance.new("Frame")
barFill.Size = UDim2.fromScale(0, 1)
barFill.BackgroundColor3 = COLORS.Fill
barFill.BackgroundTransparency = 1
barFill.BorderSizePixel = 0
barFill.Parent = barTrack

local fillCorner = Instance.new("UICorner")
fillCorner.CornerRadius = UDim.new(1, 0)
fillCorner.Parent = barFill

local percentLabel = Instance.new("TextLabel")
percentLabel.AnchorPoint = Vector2.new(0.5, 0)
percentLabel.Position = UDim2.fromScale(0.5, 0.78)
percentLabel.Size = UDim2.fromScale(0.3, 0.14)
percentLabel.BackgroundTransparency = 1
percentLabel.Text = "0%"
percentLabel.TextColor3 = COLORS.SecondaryText
percentLabel.TextTransparency = 1
percentLabel.Font = Enum.Font.BuilderSansBold
percentLabel.TextScaled = true
percentLabel.Parent = container

local percentTextConstraint = Instance.new("UITextSizeConstraint")
percentTextConstraint.MinTextSize = 10
percentTextConstraint.MaxTextSize = 18
percentTextConstraint.Parent = percentLabel

local activeTweens: { Tween } = {}
local function playTween(inst: Instance, info: TweenInfo, goals: { [string]: any }): Tween
	local tw = TweenService:Create(inst, info, goals)
	table.insert(activeTweens, tw)
	tw:Play()
	return tw
end

local isClosing = false
local startClock = os.clock()
local deadlineClock = startClock + TOTAL_LOADING_DURATION
local pulseConn: RBXScriptConnection? = nil

local function finishAndDestroyUi()
	if isClosing then
		return
	end
	isClosing = true

	if pulseConn then
		pulseConn:Disconnect()
		pulseConn = nil
	end

	barFill.Size = UDim2.fromScale(1, 1)
	percentLabel.Text = "100%"
	statusLabel.Text = "Concluído"

	local fadeOut = TweenInfo.new(0.45, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
	playTween(titleLabel, fadeOut, { TextTransparency = 1 })
	playTween(statusLabel, fadeOut, { TextTransparency = 1 })
	playTween(barTrack, fadeOut, { BackgroundTransparency = 1 })
	playTween(barFill, fadeOut, { BackgroundTransparency = 1 })
	playTween(percentLabel, fadeOut, { TextTransparency = 1 })
	local outTw = playTween(rootFrame, fadeOut, { BackgroundTransparency = 1 })

	task.delay(0.55, function()
		for _, tw in ipairs(activeTweens) do
			pcall(function()
				tw:Cancel()
				tw:Destroy()
			end)
		end
		table.clear(activeTweens)
		if screenGui.Parent then
			screenGui:Destroy()
		end
	end)

	outTw.Completed:Wait()
	for _, tw in ipairs(activeTweens) do
		pcall(function()
			tw:Cancel()
			tw:Destroy()
		end)
	end
	table.clear(activeTweens)
	if screenGui.Parent then
		screenGui:Destroy()
	end
end

task.delay(TOTAL_LOADING_DURATION, function()
	finishAndDestroyUi()
end)

local fadeIn = TweenInfo.new(0.35, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
playTween(rootFrame, fadeIn, { BackgroundTransparency = 0 })
playTween(titleLabel, fadeIn, { TextTransparency = 0 })
playTween(statusLabel, fadeIn, { TextTransparency = 0 })
playTween(barTrack, fadeIn, { BackgroundTransparency = 0 })
playTween(barFill, fadeIn, { BackgroundTransparency = 0 })
playTween(percentLabel, fadeIn, { TextTransparency = 0 })

task.spawn(function()
	task.wait(0.25)
	if isClosing then return end
	applyAggressiveClientFps()
	hookPlayerSkins()
	task.wait(0.25)
	if isClosing then return end
	sendActionSafe("ClientReady", 1)
end)

local pulseClock = 0
pulseConn = RunService.RenderStepped:Connect(function(dt: number)
	if isClosing then
		return
	end

	local now = os.clock()
	if now >= deadlineClock then
		finishAndDestroyUi()
		return
	end

	local progress = math.clamp((now - startClock) / TOTAL_LOADING_DURATION, 0, 1)
	barFill.Size = UDim2.fromScale(progress, 1)
	percentLabel.Text = string.format("%d%%", math.floor(progress * 100 + 0.5))

	if progress < 0.30 then
		statusLabel.Text = "Reduzindo pós-efeitos e sombras..."
	elseif progress < 0.65 then
		statusLabel.Text = "Removendo skins locais..."
	elseif progress < 0.95 then
		statusLabel.Text = "Aplicando culling e pool..."
	else
		statusLabel.Text = "Concluído"
	end

	pulseClock += dt
	titleLabel.TextTransparency = 1 - (0.86 + 0.14 * math.sin(pulseClock * 3.2))
end)
