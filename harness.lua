--[[
    Local Test Harness  ·  v1.0.0
    ------------------------------------------------------------------------
    A single-file panel for poking at YOUR OWN place while you test it:
    character tuning, a geometry overlay, and crosshair teleport. Built for
    Delta / Synapse-style executors, no external dependencies, one paste.

    Load: paste into the executor while a playtest is running.
    Unload: the "Unload" button restores every value the harness touched and
    drops every connection and instance it created.

    Adding a module
    ------------------------------------------------------------------------
    Harness:RegisterModule({
        id       = "ammo_debug",
        name     = "Ammo",
        summary  = "Shows reserve ammo on screen",   -- optional, one line
        controls = {
            { type = "toggle", id = "on",    label = "Show counter", default = false },
            { type = "slider", id = "size",  label = "Text size", min = 12, max = 48, step = 2, default = 18 },
            { type = "button", id = "reset", label = "Reset all" },
        },
        onStart  = function(ctx) end,   -- once, when the panel loads
        onChange = function(controlId, value, ctx) end,
        onStop   = function(ctx) end,   -- once, on unload
    })

    Control values are read with ctx:get(id) and written with ctx:set(id, value).
    Toggles intentionally never persist between runs; sliders do.
]]

--!nolint

local VERSION = "1.0.0"

--------------------------------------------------------------------------------
-- 1. Singletons
--------------------------------------------------------------------------------

local ENV = (getgenv and getgenv()) or _G

-- Reloading the script would otherwise leave an orphaned GUI and live connections.
if type(ENV.__LocalTestHarness) == "table" and type(ENV.__LocalTestHarness.Unload) == "function" then
    pcall(ENV.__LocalTestHarness.Unload, ENV.__LocalTestHarness)
end

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then
    warn("[Harness] no LocalPlayer; run this inside a playtest.")
    return
end

local taskWait = task and task.wait or wait
local taskSpawn = task and task.spawn or spawn
local taskDelay = task and task.delay or delay

--------------------------------------------------------------------------------
-- 2. Small helpers
--------------------------------------------------------------------------------

local Harness = {
    Version = VERSION,
    Modules = {},     -- ordered module states
    _entries = {},    -- [moduleId] = module state
    _unloaded = false,
}

local function clamp(value, low, high)
    if value < low then
        return low
    elseif value > high then
        return high
    end
    return value
end

local function quantize(value, lowest, highest, step)
    if step and step > 0 then
        value = lowest + math.floor((value - lowest) / step + 0.5) * step
    end
    return clamp(value, lowest, highest)
end

-- Trims trailing zeros so 12.000 reads as 12 and 7.25 stays 7.25.
local function formatNumber(value)
    local text = string.format("%.2f", value)
    text = text:gsub("0+$", ""):gsub("%.$", "")
    return text
end

local function make(className, parent, props)
    local instance = Instance.new(className)
    for key, value in pairs(props or {}) do
        instance[key] = value
    end
    if parent then
        instance.Parent = parent
    end
    return instance
end

local function roundCorners(instance, radius)
    local corner = make("UICorner", instance)
    corner.CornerRadius = UDim.new(0, radius or 6)
    return corner
end

local function pad(instance, top, right, bottom, left)
    local padding = make("UIPadding", instance)
    padding.PaddingTop = UDim.new(0, top)
    padding.PaddingRight = UDim.new(0, right)
    padding.PaddingBottom = UDim.new(0, bottom)
    padding.PaddingLeft = UDim.new(0, left)
    return padding
end

local function identifyExecutor()
    if type(identifyexecutor) ~= "function" then
        return "unknown executor"
    end
    local ok, name = pcall(identifyexecutor)
    if ok and type(name) == "string" and name ~= "" then
        return name
    end
    return "unknown executor"
end

local function guiParent()
    if gethui then
        local ok, hidden = pcall(gethui)
        if ok and hidden then
            return hidden
        end
    end
    local ok, coreGui = pcall(function()
        return game:GetService("CoreGui")
    end)
    if ok and coreGui then
        return coreGui
    end
    return LocalPlayer:WaitForChild("PlayerGui", 5) or LocalPlayer:FindFirstChildOfClass("PlayerGui")
end

--------------------------------------------------------------------------------
-- 3. Lifetime management
--    Every connection and instance the harness creates is owned by a bag that
--    gets emptied exactly once. Nothing is left holding a closure after unload.
--------------------------------------------------------------------------------

local ConnectionBag = {}
ConnectionBag.__index = ConnectionBag

function ConnectionBag.new()
    return setmetatable({ items = {} }, ConnectionBag)
end

function ConnectionBag:add(connection)
    if connection then
        self.items[#self.items + 1] = connection
    end
    return connection
end

-- Sugar for the common "connect and forget" case.
function ConnectionBag:connect(signal, handler)
    if not signal then
        return nil
    end
    return self:add(signal:Connect(handler))
end

function ConnectionBag:clear()
    for index = #self.items, 1, -1 do
        local connection = self.items[index]
        self.items[index] = nil
        pcall(function()
            connection:Disconnect()
        end)
    end
    self.items = {}
end

--------------------------------------------------------------------------------
-- 4. Logger
--    Bounded ring buffer + one optional UI sink. Formatting is protected so a
--    bad argument from a module cannot take the panel down.
--------------------------------------------------------------------------------

local MAX_LOG_ENTRIES = 120

local Logger = {
    entries = {},
    sink = nil,
}

local function coerce(value)
    local kind = type(value)
    if kind == "string" then
        return value
    elseif kind == "table" or kind == "userdata" then
        local ok, text = pcall(tostring, value)
        return ok and text or ("<" .. kind .. ">")
    end
    return tostring(value)
end

function Logger:write(level, message)
    local entry = { level = level, message = message, clock = os.clock() }
    local entries = self.entries
    entries[#entries + 1] = entry
    if #entries > MAX_LOG_ENTRIES then
        table.remove(entries, 1)
    end

    if self.sink then
        pcall(self.sink, entry)
    end
    pcall(print, string.format("[Harness:%s] %s", string.upper(level), message))
end

function Logger:info(format, ...)
    if select("#", ...) > 0 then
        local ok, message = pcall(string.format, format, ...)
        self:write("info", ok and message or coerce(format))
    else
        self:write("info", coerce(format))
    end
end

function Logger:warn(format, ...)
    if select("#", ...) > 0 then
        local ok, message = pcall(string.format, format, ...)
        self:write("warn", ok and message or coerce(format))
    else
        self:write("warn", coerce(format))
    end
end

function Logger:error(format, ...)
    if select("#", ...) > 0 then
        local ok, message = pcall(string.format, format, ...)
        self:write("error", ok and message or coerce(format))
    else
        self:write("error", coerce(format))
    end
end

Harness.Logger = Logger

--------------------------------------------------------------------------------
-- 5. Theme and UI kit
--------------------------------------------------------------------------------

local Palette = {
    backdrop = Color3.fromRGB(17, 18, 23),
    surface = Color3.fromRGB(24, 26, 33),
    surfaceAlt = Color3.fromRGB(31, 34, 43),
    line = Color3.fromRGB(47, 51, 63),
    text = Color3.fromRGB(233, 236, 243),
    muted = Color3.fromRGB(146, 152, 168),
    accent = Color3.fromRGB(88, 205, 160),
    accentPressed = Color3.fromRGB(70, 178, 137),
    danger = Color3.fromRGB(224, 108, 108),
    warn = Color3.fromRGB(226, 178, 92),
}

local FontRegular = Enum.Font.GothamMedium
local FontBold = Enum.Font.GothamBold

-- Respect the player's reduced-motion preference instead of guessing.
local tweenDuration = 0.13
do
    local ok, gameSettings = pcall(function()
        return UserSettings():GetService("UserGameSettings")
    end)
    if ok and gameSettings and gameSettings.ReducedMotionEnabled then
        tweenDuration = 0
    end
end

local function tween(instance, goals)
    local info = TweenInfo.new(tweenDuration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
    local animation = TweenService:Create(instance, info, goals)
    animation:Play()
    return animation
end

--------------------------------------------------------------------------------
-- 6. Settings persistence
--    Slider values only: a stale "noclip = true" from last session firing the
--    moment the panel loads is a footgun, not a convenience.
--------------------------------------------------------------------------------

local SETTINGS_FILE = "local_test_harness.settings.json"
local SETTINGS_VERSION = 1
local canPersist = type(writefile) == "function"
    and type(readfile) == "function"
    and type(isfile) == "function"
    and type(JSONEncode) == "function"
    and type(JSONDecode) == "function"

local function readSettings()
    if not canPersist then
        return nil
    end
    local ok, exists = pcall(isfile, SETTINGS_FILE)
    if not ok or not exists then
        return nil
    end
    local readOk, contents = pcall(readfile, SETTINGS_FILE)
    if not readOk or type(contents) ~= "string" or contents == "" then
        return nil
    end
    local decodeOk, decoded = pcall(JSONDecode, contents)
    if not decodeOk or type(decoded) ~= "table" then
        return nil
    end
    return decoded
end

local function writeSettings(payload)
    if not canPersist then
        return
    end
    local ok, encoded = pcall(JSONEncode, payload)
    if not ok or type(encoded) ~= "string" then
        return
    end
    pcall(writefile, SETTINGS_FILE, encoded)
end

--------------------------------------------------------------------------------
-- 7. Controls
--    buildControl returns a controller: { kind, value, set(value, fire) }
--------------------------------------------------------------------------------

local function buildToggle(parent, spec, onChange)
    local state = { value = spec.default == true }
    local row = make("Frame", parent, {
        Size = UDim2.new(1, 0, 0, 34),
        BackgroundTransparency = 1,
    })

    make("TextLabel", row, {
        Size = UDim2.new(1, -52, 1, 0),
        BackgroundTransparency = 1,
        Font = FontRegular,
        Text = spec.label,
        TextColor3 = Palette.text,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    })

    local switch = make("TextButton", row, {
        Size = UDim2.fromOffset(36, 20),
        AnchorPoint = Vector2.new(1, 0.5),
        Position = UDim2.new(1, 0, 0.5, 0),
        BackgroundColor3 = Palette.line,
        AutoButtonColor = false,
        Text = "",
    })
    roundCorners(switch, 10)

    local knob = make("Frame", switch, {
        Size = UDim2.fromOffset(14, 14),
        Position = UDim2.fromOffset(3, 3),
        BackgroundColor3 = Palette.text,
    })
    roundCorners(knob, 7)

    local function render()
        local on = state.value
        tween(switch, { BackgroundColor3 = on and Palette.accent or Palette.line })
        tween(knob, {
            Position = UDim2.fromOffset(on and 19 or 3, 3),
            BackgroundColor3 = on and Color3.fromRGB(18, 20, 24) or Palette.text,
        })
    end

    switch.Activated:Connect(function()
        state.value = not state.value
        render()
        pcall(onChange, spec.id, state.value)
    end)

    render()

    return {
        kind = "toggle",
        row = row,
        get = function()
            return state.value
        end,
        set = function(value, fire)
            state.value = value == true
            render()
            if fire then
                pcall(onChange, spec.id, state.value)
            end
        end,
    }
end

local function buildSlider(parent, spec, onChange, bag)
    local lowest = tonumber(spec.min) or 0
    local highest = tonumber(spec.max) or 100
    if highest < lowest then
        lowest, highest = highest, lowest
    end
    local step = tonumber(spec.step)
    local state = { value = quantize(tonumber(spec.default) or lowest, lowest, highest, step) }

    local row = make("Frame", parent, {
        Size = UDim2.new(1, 0, 0, 46),
        BackgroundTransparency = 1,
    })

    local label = make("TextLabel", row, {
        Size = UDim2.new(1, -50, 0, 18),
        BackgroundTransparency = 1,
        Font = FontRegular,
        Text = spec.label,
        TextColor3 = Palette.text,
        TextSize = 14,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextTruncate = Enum.TextTruncate.AtEnd,
    })

    local readout = make("TextLabel", row, {
        Size = UDim2.new(0, 44, 0, 18),
        Position = UDim2.new(1, -44, 0, 0),
        BackgroundTransparency = 1,
        Font = FontBold,
        Text = formatNumber(state.value),
        TextColor3 = Palette.accent,
        TextSize = 13,
        TextXAlignment = Enum.TextXAlignment.Right,
    })

    local track = make("Frame", row, {
        Size = UDim2.new(1, 0, 0, 4),
        Position = UDim2.new(0, 0, 0, 32),
        BackgroundColor3 = Palette.line,
        BorderSizePixel = 0,
    })
    roundCorners(track, 2)

    local fill = make("Frame", track, {
        Size = UDim2.new(0, 0, 1, 0),
        BackgroundColor3 = Palette.accent,
        BorderSizePixel = 0,
    })
    roundCorners(fill, 2)

    local knob = make("Frame", track, {
        Size = UDim2.fromOffset(12, 12),
        AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.new(0, 0, 0.5, 0),
        BackgroundColor3 = Palette.text,
        BorderSizePixel = 0,
        ZIndex = 2,
    })
    roundCorners(knob, 6)

    local hitArea = make("TextButton", track, {
        Size = UDim2.new(1, 0, 0, 22),
        Position = UDim2.new(0, 0, 0.5, 0),
        AnchorPoint = Vector2.new(0, 0.5),
        BackgroundTransparency = 1,
        Text = "",
    })

    local function fractionOf(inputX)
        local width = track.AbsoluteSize.X
        if width <= 0 then
            return 0
        end
        return clamp((inputX - track.AbsolutePosition.X) / width, 0, 1)
    end

    local function render()
        local span = highest - lowest
        local alpha = span > 0 and (state.value - lowest) / span or 0
        fill.Size = UDim2.new(alpha, 0, 1, 0)
        knob.Position = UDim2.new(alpha, 0, 0.5, 0)
        readout.Text = formatNumber(state.value)
    end

    local dragging = false

    local function commit(rawValue, fire)
        local nextValue = quantize(rawValue, lowest, highest, step)
        if nextValue == state.value and not fire then
            render()
            return
        end
        state.value = nextValue
        render()
        if fire then
            pcall(onChange, spec.id, nextValue)
        end
    end

    bag:connect(hitArea.InputBegan, function(input)
        if input.UserInputType ~= Enum.UserInputType.MouseButton1
            and input.UserInputType ~= Enum.UserInputType.Touch then
            return
        end
        dragging = true
        commit(lowest + fractionOf(input.Position.X) * (highest - lowest), true)
    end)

    bag:connect(UserInputService.InputChanged, function(input)
        if not dragging then
            return
        end
        if input.UserInputType ~= Enum.UserInputType.MouseMovement
            and input.UserInputType ~= Enum.UserInputType.Touch then
            return
        end
        commit(lowest + fractionOf(input.Position.X) * (highest - lowest), true)
    end)

    bag:connect(UserInputService.InputEnded, function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            dragging = false
        end
    end)

    -- A resize (window drag on small screens) invalidates the cached alpha.
    bag:connect(track:GetPropertyChangedSignal("AbsoluteSize"), render)
    bag:connect(label:GetPropertyChangedSignal("AbsoluteSize"), render)

    render()

    return {
        kind = "slider",
        row = row,
        get = function()
            return state.value
        end,
        set = function(value, fire)
            local numeric = tonumber(value)
            if numeric == nil then
                return
            end
            commit(numeric, fire == true)
        end,
    }
end

local function buildButton(parent, spec, onClick)
    local button = make("TextButton", parent, {
        Size = UDim2.new(1, 0, 0, 32),
        BackgroundColor3 = Palette.surfaceAlt,
        AutoButtonColor = false,
        Font = FontRegular,
        Text = spec.label,
        TextColor3 = Palette.text,
        TextSize = 14,
        BorderSizePixel = 0,
    })
    roundCorners(button, 5)

    button.MouseEnter:Connect(function()
        tween(button, { BackgroundColor3 = Palette.line })
    end)
    button.MouseLeave:Connect(function()
        tween(button, { BackgroundColor3 = Palette.surfaceAlt })
    end)
    button.Activated:Connect(function()
        pcall(onClick, spec.id)
    end)

    return {
        kind = "button",
        row = button,
        get = function()
            return nil
        end,
        set = function() end,
    }
end

--------------------------------------------------------------------------------
-- 8. Window
--------------------------------------------------------------------------------

local ROOT_WIDTH = 540
local ROOT_HEIGHT = 470
local HEADER_HEIGHT = 48
local TAB_STRIP_TOP = HEADER_HEIGHT + 12
local TAB_HEIGHT = 26
local CONTENT_TOP = TAB_STRIP_TOP + TAB_HEIGHT + 20
local FOOTER_HEIGHT = 32
local EDGE = 18

local function buildWindow()
    local gui = make("ScreenGui", nil, {
        Name = "LocalTestHarness",
        ResetOnSpawn = false,
        IgnoreGuiInset = true,
        DisplayOrder = 25,
        ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
    })

    -- Some executors cannot write to CoreGui; fall back to PlayerGui rather
    -- than failing the whole boot.
    local parent = guiParent()
    local attached = parent ~= nil and pcall(function()
        gui.Parent = parent
    end)
    if not attached or not gui.Parent then
        local playerGui = LocalPlayer:FindFirstChildOfClass("PlayerGui")
        local fallback = playerGui ~= nil and pcall(function()
            gui.Parent = playerGui
        end)
        if not fallback then
            gui:Destroy()
            error("no writable GUI parent (CoreGui and PlayerGui both refused)", 0)
        end
    end

    local bag = ConnectionBag.new()

    local root = make("Frame", gui, {
        Name = "Panel",
        Size = UDim2.fromOffset(ROOT_WIDTH, ROOT_HEIGHT),
        Position = UDim2.fromOffset(48, 64),
        BackgroundColor3 = Palette.surface,
        BorderSizePixel = 0,
        ClipsDescendants = true,
    })
    roundCorners(root, 9)

    local outline = make("UIStroke", root)
    outline.Color = Palette.line
    outline.Thickness = 1

    local header = make("Frame", root, {
        Size = UDim2.new(1, 0, 0, HEADER_HEIGHT),
        BackgroundColor3 = Palette.backdrop,
        BorderSizePixel = 0,
    })
    roundCorners(header, 9)

    -- Square off the bottom of the header so it meets the body flush.
    make("Frame", header, {
        Size = UDim2.new(1, 0, 0, 12),
        Position = UDim2.new(0, 0, 1, -12),
        BackgroundColor3 = Palette.backdrop,
        BorderSizePixel = 0,
        ZIndex = 2,
    })

    local mark = make("Frame", header, {
        Size = UDim2.fromOffset(3, 18),
        Position = UDim2.new(0, EDGE, 0.5, 0),
        AnchorPoint = Vector2.new(0, 0.5),
        BackgroundColor3 = Palette.accent,
        BorderSizePixel = 0,
        ZIndex = 3,
    })
    roundCorners(mark, 2)

    make("TextLabel", header, {
        Size = UDim2.new(1, -280, 1, 0),
        Position = UDim2.fromOffset(EDGE + 12, 0),
        BackgroundTransparency = 1,
        Font = FontBold,
        Text = "Local Test Harness",
        TextColor3 = Palette.text,
        TextSize = 15,
        TextTruncate = Enum.TextTruncate.AtEnd,
        TextXAlignment = Enum.TextXAlignment.Left,
        ZIndex = 3,
    })

    local versionChip = make("Frame", header, {
        Size = UDim2.fromOffset(48, 20),
        Position = UDim2.new(1, -160, 0.5, 0),
        AnchorPoint = Vector2.new(0, 0.5),
        BackgroundColor3 = Palette.surfaceAlt,
        BorderSizePixel = 0,
        ZIndex = 3,
    })
    roundCorners(versionChip, 4)
    make("TextLabel", versionChip, {
        Size = UDim2.fromScale(1, 1),
        BackgroundTransparency = 1,
        Font = FontRegular,
        Text = "v" .. VERSION,
        TextColor3 = Palette.muted,
        TextSize = 11,
    })

    local minimizeButton = make("TextButton", header, {
        Size = UDim2.fromOffset(22, 22),
        Position = UDim2.new(1, -104, 0.5, 0),
        AnchorPoint = Vector2.new(1, 0.5),
        BackgroundColor3 = Palette.surfaceAlt,
        AutoButtonColor = false,
        Font = FontBold,
        Text = "-",
        TextColor3 = Palette.muted,
        TextSize = 14,
        BorderSizePixel = 0,
        ZIndex = 3,
    })
    roundCorners(minimizeButton, 4)

    local closeButton = make("TextButton", header, {
        Size = UDim2.fromOffset(70, 22),
        Position = UDim2.new(1, -EDGE, 0.5, 0),
        AnchorPoint = Vector2.new(1, 0.5),
        BackgroundColor3 = Palette.surfaceAlt,
        AutoButtonColor = false,
        Font = FontRegular,
        Text = "Unload",
        TextColor3 = Palette.muted,
        TextSize = 12,
        BorderSizePixel = 0,
        ZIndex = 3,
    })
    roundCorners(closeButton, 4)
    closeButton.MouseEnter:Connect(function()
        tween(closeButton, { BackgroundColor3 = Palette.danger, TextColor3 = Palette.text })
    end)
    closeButton.MouseLeave:Connect(function()
        tween(closeButton, { BackgroundColor3 = Palette.surfaceAlt, TextColor3 = Palette.muted })
    end)
    closeButton.Activated:Connect(function()
        Harness:Unload()
    end)
    minimizeButton.MouseEnter:Connect(function()
        tween(minimizeButton, { TextColor3 = Palette.text })
    end)
    minimizeButton.MouseLeave:Connect(function()
        tween(minimizeButton, { TextColor3 = Palette.muted })
    end)

    local tabStrip = make("Frame", root, {
        Size = UDim2.new(1, -EDGE * 2, 0, TAB_HEIGHT),
        Position = UDim2.fromOffset(EDGE, TAB_STRIP_TOP),
        BackgroundTransparency = 1,
    })
    local tabLayout = make("UIListLayout", tabStrip)
    tabLayout.FillDirection = Enum.FillDirection.Horizontal
    tabLayout.Padding = UDim.new(0, 4)
    tabLayout.SortOrder = Enum.SortOrder.LayoutOrder

    local divider = make("Frame", root, {
        Size = UDim2.new(1, -EDGE * 2, 0, 1),
        Position = UDim2.fromOffset(EDGE, TAB_STRIP_TOP + TAB_HEIGHT + 10),
        BackgroundColor3 = Palette.line,
        BorderSizePixel = 0,
    })

    local content = make("Frame", root, {
        Size = UDim2.new(1, -EDGE * 2, 1, -(CONTENT_TOP + FOOTER_HEIGHT + 12)),
        Position = UDim2.fromOffset(EDGE, CONTENT_TOP),
        BackgroundTransparency = 1,
    })

    local footer = make("Frame", root, {
        Size = UDim2.new(1, 0, 0, FOOTER_HEIGHT),
        Position = UDim2.new(0, 0, 1, -FOOTER_HEIGHT),
        BackgroundTransparency = 1,
    })
    make("Frame", footer, {
        Size = UDim2.new(1, -EDGE * 2, 0, 1),
        Position = UDim2.fromOffset(EDGE, 0),
        BackgroundColor3 = Palette.line,
        BorderSizePixel = 0,
    })
    local statusLabel = make("TextLabel", footer, {
        Size = UDim2.new(1, -200, 1, 0),
        Position = UDim2.fromOffset(EDGE, 0),
        BackgroundTransparency = 1,
        Font = FontRegular,
        Text = "starting\u{2026}",
        TextColor3 = Palette.muted,
        TextSize = 11,
        TextTruncate = Enum.TextTruncate.AtEnd,
        TextXAlignment = Enum.TextXAlignment.Left,
    })
    make("TextLabel", footer, {
        Size = UDim2.fromOffset(170, 16),
        Position = UDim2.new(1, -EDGE, 1, -6),
        AnchorPoint = Vector2.new(1, 1),
        BackgroundTransparency = 1,
        Font = FontRegular,
        Text = "Unload restores the place",
        TextColor3 = Palette.muted,
        TextSize = 11,
        TextXAlignment = Enum.TextXAlignment.Right,
    })

    local window = {
        gui = gui,
        root = root,
        bag = bag,
        content = content,
        tabs = {},
        activeTab = nil,
    }

    function window:setStatus(text)
        statusLabel.Text = text
    end

    function window:addTab(name)
        local body = make("ScrollingFrame", content, {
            Size = UDim2.fromScale(1, 1),
            BackgroundTransparency = 1,
            BorderSizePixel = 0,
            ScrollBarThickness = 4,
            ScrollBarImageColor3 = Palette.line,
            CanvasSize = UDim2.new(),
            AutomaticCanvasSize = Enum.AutomaticSize.Y,
            Visible = false,
        })
        pad(body, 0, 8, 12, 0)

        local column = make("UIListLayout", body)
        column.Padding = UDim.new(0, 10)
        column.SortOrder = Enum.SortOrder.LayoutOrder

        local tabButton = make("TextButton", tabStrip, {
            Size = UDim2.fromOffset(10, TAB_HEIGHT),
            AutomaticSize = Enum.AutomaticSize.X,
            BackgroundColor3 = Palette.surfaceAlt,
            BackgroundTransparency = 1,
            AutoButtonColor = false,
            Font = FontRegular,
            Text = name,
            TextColor3 = Palette.muted,
            TextSize = 13,
            BorderSizePixel = 0,
        })
        roundCorners(tabButton, 4)
        pad(tabButton, 0, 12, 0, 12)

        local underline = make("Frame", tabButton, {
            Size = UDim2.new(1, 0, 0, 2),
            Position = UDim2.new(0, 0, 1, -2),
            BackgroundColor3 = Palette.accent,
            BorderSizePixel = 0,
            Visible = false,
            ZIndex = 2,
        })
        roundCorners(underline, 1)

        local tab = { name = name, button = tabButton, body = body, underline = underline, active = false }
        table.insert(window.tabs, tab)

        local function activate()
            window.activeTab = tab
            for _, other in ipairs(window.tabs) do
                local active = other == tab
                other.active = active
                other.body.Visible = active
                other.underline.Visible = active
                tween(other.button, {
                    TextColor3 = active and Palette.accent or Palette.muted,
                    BackgroundTransparency = active and 1 or (other.hovered and 0.75 or 1),
                })
            end
        end

        tabButton.MouseEnter:Connect(function()
            tab.hovered = true
            if not tab.active then
                tween(tabButton, { BackgroundTransparency = 0.75, TextColor3 = Palette.text })
            end
        end)
        tabButton.MouseLeave:Connect(function()
            tab.hovered = false
            if not tab.active then
                tween(tabButton, { BackgroundTransparency = 1, TextColor3 = Palette.muted })
            end
        end)
        tabButton.Activated:Connect(activate)
        if #window.tabs == 1 then
            activate()
        end

        return body
    end

    function window:destroy()
        bag:clear()
        pcall(function()
            gui:Destroy()
        end)
    end

    -- Dragging: pointer delta is resolved against the panel's parent so the
    -- window can never be parked off screen with no way back.
    local dragging = false
    local grabOffset = Vector2.new()
    bag:connect(header.InputBegan, function(input)
        if input.UserInputType ~= Enum.UserInputType.MouseButton1
            and input.UserInputType ~= Enum.UserInputType.Touch then
            return
        end
        dragging = true
        grabOffset = Vector2.new(input.Position.X, input.Position.Y) - root.AbsolutePosition
    end)
    bag:connect(UserInputService.InputChanged, function(input)
        if not dragging then
            return
        end
        if input.UserInputType ~= Enum.UserInputType.MouseMovement
            and input.UserInputType ~= Enum.UserInputType.Touch then
            return
        end
        local viewport = gui.AbsoluteSize
        local x = clamp(input.Position.X - grabOffset.X, 0, math.max(0, viewport.X - root.AbsoluteSize.X))
        local y = clamp(input.Position.Y - grabOffset.Y, 0, math.max(0, viewport.Y - root.AbsoluteSize.Y))
        root.Position = UDim2.fromOffset(x, y)
    end)
    bag:connect(UserInputService.InputEnded, function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            dragging = false
        end
    end)

    -- Fit the panel to the viewport: shrink on phones, never overflow off the
    -- bottom edge, and keep the header height when collapsed.
    local collapsed = false

    local function syncSize()
        local viewport = gui.AbsoluteSize
        local width = math.min(ROOT_WIDTH, math.max(320, viewport.X - 32))
        local maxHeight = math.max(HEADER_HEIGHT, viewport.Y - 32)
        local height = collapsed and HEADER_HEIGHT or math.min(ROOT_HEIGHT, maxHeight)
        root.Size = UDim2.fromOffset(width, height)
    end

    minimizeButton.Activated:Connect(function()
        collapsed = not collapsed
        tabStrip.Visible = not collapsed
        divider.Visible = not collapsed
        content.Visible = not collapsed
        footer.Visible = not collapsed
        minimizeButton.Text = collapsed and "+" or "-"
        syncSize()
    end)

    bag:connect(gui:GetPropertyChangedSignal("AbsoluteSize"), syncSize)

    syncSize()

    return window
end

--------------------------------------------------------------------------------
-- 9. Module registry
--------------------------------------------------------------------------------

local SUPPORTED_CONTROLS = { toggle = true, slider = true, button = true }

function Harness:RegisterModule(spec)
    assert(type(spec) == "table", "RegisterModule expects a table")
    assert(type(spec.id) == "string" and spec.id ~= "", "module needs a non-empty id")
    assert(type(spec.name) == "string" and spec.name ~= "", "module needs a name")
    assert(spec.onStart == nil or type(spec.onStart) == "function", "onStart must be a function")
    assert(spec.onStop == nil or type(spec.onStop) == "function", "onStop must be a function")
    assert(spec.onChange == nil or type(spec.onChange) == "function", "onChange must be a function")
    assert(self._entries[spec.id] == nil, "duplicate module id: " .. spec.id)

    local controls = spec.controls or {}
    assert(type(controls) == "table", "controls must be an array")
    for _, control in ipairs(controls) do
        assert(type(control) == "table", "control must be a table")
        assert(SUPPORTED_CONTROLS[control.type], "unknown control type: " .. tostring(control.type))
        assert(type(control.id) == "string" and control.id ~= "", "control needs an id")
        assert(control.type == "button" or type(control.label) == "string", "control needs a label")
        if control.type == "slider" then
            assert(tonumber(control.min) and tonumber(control.max), "slider needs numeric min and max")
        end
    end

    local entry = {
        spec = spec,
        values = {},
        controllers = {},
        bag = ConnectionBag.new(),
        active = false,
    }
    self._entries[spec.id] = entry
    self.Modules[#self.Modules + 1] = entry

    for _, control in ipairs(controls) do
        if control.type ~= "button" then
            entry.values[control.id] = control.default
        end
    end

    if self._window then
        self:_renderModule(entry)
        self:_activateModule(entry)
    end
    return entry
end

function Harness:_renderModule(entry)
    local spec = entry.spec
    local body = self._window:addTab(spec.name)

    local heading = make("TextLabel", body, {
        Size = UDim2.new(1, -8, 0, 18),
        BackgroundTransparency = 1,
        Font = FontBold,
        Text = spec.name,
        TextColor3 = Palette.text,
        TextSize = 15,
        TextXAlignment = Enum.TextXAlignment.Left,
    })
    heading.LayoutOrder = 1

    local order = 2
    if spec.summary then
        local summary = make("TextLabel", body, {
            Size = UDim2.new(1, -8, 0, 34),
            BackgroundTransparency = 1,
            Font = FontRegular,
            Text = spec.summary,
            TextColor3 = Palette.muted,
            TextSize = 12,
            TextWrapped = true,
            TextXAlignment = Enum.TextXAlignment.Left,
            TextYAlignment = Enum.TextYAlignment.Top,
        })
        summary.LayoutOrder = order
        order = order + 1
    end

    local onChange = function(controlId, value)
        entry.values[controlId] = value
        local handler = spec.onChange
        if handler then
            local ok, err = pcall(handler, controlId, value, entry.ctx)
            if not ok then
                Logger:error("%s.onChange failed: %s", spec.id, err)
            end
        end
        self:_scheduleSave()
    end

    for index, control in ipairs(spec.controls or {}) do
        local controller
        if control.type == "toggle" then
            controller = buildToggle(body, control, onChange)
        elseif control.type == "slider" then
            controller = buildSlider(body, control, onChange, entry.bag)
        else
            controller = buildButton(body, control, function(controlId)
                onChange(controlId, true)
            end)
        end

        controller.control = control
        controller.row.LayoutOrder = order + index - 1
        entry.controllers[control.id] = controller
        if control.type ~= "button" and entry.values[control.id] == nil then
            entry.values[control.id] = control.default
        end
    end
end

function Harness:_activateModule(entry)
    if entry.active then
        return
    end
    entry.ctx = {
        module = entry.spec,
        values = entry.values,
        log = function(_, format, ...)
            if select("#", ...) > 0 then
                Logger:info("[%s] " .. format, entry.spec.id, ...)
            else
                Logger:info("[%s] %s", entry.spec.id, tostring(format))
            end
        end,
        get = function(_, controlId)
            return entry.values[controlId]
        end,
        set = function(_, controlId, value)
            local controller = entry.controllers[controlId]
            if not controller then
                Logger:warn("%s has no control %q", entry.spec.id, tostring(controlId))
                return
            end
            entry.values[controlId] = value
            controller.set(value, true)
        end,
        connect = function(_, signal, handler)
            return entry.bag:connect(signal, handler)
        end,
    }

    if entry.spec.onStart then
        local ok, err = pcall(entry.spec.onStart, entry.ctx)
        if not ok then
            Logger:error("%s.onStart failed: %s", entry.spec.id, err)
        end
    end
    entry.active = true
end

--------------------------------------------------------------------------------
-- 10. Settings load/save
--------------------------------------------------------------------------------

function Harness:_applyStoredSettings(stored)
    if type(stored) ~= "table" then
        return 0
    end
    local applied = 0
    for moduleId, values in pairs(stored) do
        local entry = self._entries[moduleId]
        if entry and type(values) == "table" then
            for controlId, value in pairs(values) do
                local controller = entry.controllers[controlId]
                if controller and controller.kind == "slider" and type(value) == "number" then
                    -- Silent: no effect fires before the module has started.
                    controller.set(value, false)
                    entry.values[controlId] = controller.get()
                    applied = applied + 1
                end
            end
        end
    end
    return applied
end

function Harness:_collectSettings()
    local payload = { version = SETTINGS_VERSION, values = {} }
    for moduleId, entry in pairs(self._entries) do
        local values = {}
        local any = false
        for controlId, controller in pairs(entry.controllers) do
            if controller.kind == "slider" then
                values[controlId] = controller.get()
                any = true
            end
        end
        if any then
            payload.values[moduleId] = values
        end
    end
    return payload
end

function Harness:_scheduleSave()
    if not canPersist then
        return
    end
    if self._saveToken == nil then
        self._saveToken = {}
    end
    local token = {}
    self._saveToken = token
    taskDelay(0.6, function()
        if self._unloaded or self._saveToken ~= token then
            return
        end
        writeSettings(self:_collectSettings())
    end)
end

--------------------------------------------------------------------------------
-- 11. Lifecycle
--------------------------------------------------------------------------------

function Harness:_boot()
    self._window = buildWindow()
    self._gui = self._window.gui

    for _, entry in ipairs(self.Modules) do
        self:_renderModule(entry)
    end

    self:_renderLogTab()

    local stored = readSettings()
    if stored and stored.version == SETTINGS_VERSION then
        local applied = self:_applyStoredSettings(stored.values)
        if applied > 0 then
            Logger:info("restored %d slider value(s)", applied)
        end
    elseif stored then
        Logger:warn("settings file version mismatch, ignored")
    end

    for _, entry in ipairs(self.Modules) do
        self:_activateModule(entry)
    end

    if self._window.setStatus then
        self._window:setStatus(string.format("%d modules · %s", #self.Modules, identifyExecutor()))
    end

    Logger:info("ready · %d module(s) · %s", #self.Modules, identifyExecutor())
end

function Harness:_renderLogTab()
    local body = self._window:addTab("Log")
    local column = body:FindFirstChildOfClass("UIListLayout")

    local list = make("Frame", body, {
        Size = UDim2.new(1, -8, 0, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        BackgroundTransparency = 1,
    })
    if column then
        list.LayoutOrder = 1
    end

    local listLayout = make("UIListLayout", list)
    listLayout.Padding = UDim.new(0, 3)
    listLayout.SortOrder = Enum.SortOrder.LayoutOrder

    local lines = {}

    local colors = {
        info = Palette.muted,
        warn = Palette.warn,
        error = Palette.danger,
    }

    local function push(entry)
        local line = make("TextLabel", list, {
            Size = UDim2.new(1, 0, 0, 0),
            AutomaticSize = Enum.AutomaticSize.Y,
            BackgroundTransparency = 1,
            Font = FontRegular,
            Text = string.format("[%6.2f] %s", entry.clock % 1000, entry.message),
            TextColor3 = colors[entry.level] or Palette.text,
            TextSize = 12,
            TextWrapped = true,
            TextXAlignment = Enum.TextXAlignment.Left,
            RichText = false,
        })
        table.insert(lines, line)
        if #lines > 80 then
            local oldest = table.remove(lines, 1)
            pcall(function()
                oldest:Destroy()
            end)
        end
        body.CanvasPosition = Vector2.new(0, body.AbsoluteCanvasSize.Y)
    end

    for _, entry in ipairs(Logger.entries) do
        push(entry)
    end
    Logger.sink = push
end

function Harness:Unload()
    if self._unloaded then
        return
    end
    self._unloaded = true

    for index = #self.Modules, 1, -1 do
        local entry = self.Modules[index]
        if entry.active then
            if entry.spec.onStop then
                local ok, err = pcall(entry.spec.onStop, entry.ctx)
                if not ok then
                    Logger:error("%s.onStop failed: %s", entry.spec.id, err)
                end
            end
            entry.active = false
            entry.bag:clear()
        end
    end

    if canPersist then
        writeSettings(self:_collectSettings())
    end

    Logger.sink = nil
    if self._window then
        self._window:destroy()
        self._window = nil
    end
    self._gui = nil

    if ENV.__LocalTestHarness == self then
        ENV.__LocalTestHarness = nil
    end
    pcall(print, "[Harness] unloaded; character and world state restored")
end

--------------------------------------------------------------------------------
-- 12. Shared character helpers
--------------------------------------------------------------------------------

local function currentCharacter()
    local character = LocalPlayer.Character
    if not character or not character.Parent then
        return nil, nil
    end
    local humanoid = character:FindFirstChildOfClass("Humanoid")
    if not humanoid or humanoid.Health <= 0 then
        return character, nil
    end
    return character, humanoid
end

--------------------------------------------------------------------------------
-- 13. Module: character
--------------------------------------------------------------------------------

do
    local originals = setmetatable({}, { __mode = "k" })   -- humanoid -> saved values
    local collideState = setmetatable({}, { __mode = "k" }) -- part -> original CanCollide
    local desired = { walkSpeed = nil, jumpHeight = nil }
    local noclipEnabled = false
    local boxBag = ConnectionBag.new()

    local function remember(humanoid)
        if not humanoid or originals[humanoid] then
            return
        end
        originals[humanoid] = {
            walkSpeed = humanoid.WalkSpeed,
            usesJumpPower = humanoid.UseJumpPower,
            jumpPower = humanoid.JumpPower,
            jumpHeight = humanoid.JumpHeight,
        }
    end

    local function applyWalkSpeed(value)
        local _, humanoid = currentCharacter()
        if not humanoid then
            return
        end
        remember(humanoid)
        humanoid.WalkSpeed = value
    end

    local function applyJumpHeight(value)
        local _, humanoid = currentCharacter()
        if not humanoid then
            return
        end
        remember(humanoid)
        -- JumpHeight is ignored while UseJumpPower is on, so switch explicitly.
        humanoid.UseJumpPower = false
        humanoid.JumpHeight = value
    end

    local function applyNoclip(enabled)
        local character = currentCharacter()
        if not character then
            return
        end
        for _, descendant in ipairs(character:GetDescendants()) do
            if descendant:IsA("BasePart") then
                if enabled then
                    if collideState[descendant] == nil then
                        collideState[descendant] = descendant.CanCollide
                    end
                    descendant.CanCollide = false
                else
                    local original = collideState[descendant]
                    -- Parts we never touched keep their authored collision.
                    if original ~= nil then
                        descendant.CanCollide = original
                    end
                end
            end
        end
    end

    local function restore()
        noclipEnabled = false
        applyNoclip(false)
        local _, humanoid = currentCharacter()
        local saved = humanoid and originals[humanoid]
        if saved then
            pcall(function()
                humanoid.WalkSpeed = saved.walkSpeed
                humanoid.UseJumpPower = saved.usesJumpPower
                humanoid.JumpPower = saved.jumpPower
                humanoid.JumpHeight = saved.jumpHeight
            end)
        end
        originals = setmetatable({}, { __mode = "k" })
        collideState = setmetatable({}, { __mode = "k" })
        boxBag:clear()
    end

    Harness:RegisterModule({
        id = "character",
        name = "Character",
        summary = "Local movement tuning. Values apply to the current humanoid and "
            .. "are re-applied after a respawn; Unload restores the originals.",
        controls = {
            { type = "slider", id = "walkSpeed", label = "Walk speed", min = 0, max = 200, step = 1, default = 16 },
            { type = "slider", id = "jumpHeight", label = "Jump height (studs)", min = 0, max = 40, step = 0.5, default = 7.2 },
            { type = "toggle", id = "infiniteJump", label = "Infinite jump" },
            { type = "toggle", id = "noclip", label = "Noclip" },
            { type = "button", id = "reset", label = "Reset to defaults" },
        },
        onStart = function(ctx)
            -- Nothing is applied until a control is touched: loading the panel
            -- must not silently rewrite the place's movement.
            ctx:connect(LocalPlayer.CharacterAdded, function(character)
                local humanoid = character:WaitForChild("Humanoid", 5)
                if not humanoid then
                    return
                end
                -- WaitForChild can outlive the module; bail if it was unloaded.
                if Harness._unloaded then
                    return
                end
                remember(humanoid)
                if desired.walkSpeed then
                    humanoid.WalkSpeed = desired.walkSpeed
                end
                if desired.jumpHeight then
                    humanoid.UseJumpPower = false
                    humanoid.JumpHeight = desired.jumpHeight
                end
                if noclipEnabled then
                    applyNoclip(true)
                end
            end)

            ctx:connect(UserInputService.JumpRequest, function()
                if not ctx:get("infiniteJump") then
                    return
                end
                local _, humanoid = currentCharacter()
                if humanoid then
                    humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
                end
            end)

            -- Hat/tool accesses arrive after the toggle; keep them non-solid too.
            local function watchParts(character)
                boxBag:clear()
                if not character then
                    return
                end
                boxBag:connect(character.DescendantAdded, function(descendant)
                    if not noclipEnabled or not descendant:IsA("BasePart") then
                        return
                    end
                    if collideState[descendant] == nil then
                        collideState[descendant] = descendant.CanCollide
                    end
                    descendant.CanCollide = false
                end)
            end
            watchParts(LocalPlayer.Character)
            ctx:connect(LocalPlayer.CharacterAdded, function(character)
                character:WaitForChild("Humanoid", 5)
                watchParts(character)
            end)
        end,
        onChange = function(controlId, value, ctx)
            if controlId == "walkSpeed" then
                desired.walkSpeed = value
                applyWalkSpeed(value)
            elseif controlId == "jumpHeight" then
                desired.jumpHeight = value
                applyJumpHeight(value)
            elseif controlId == "noclip" then
                noclipEnabled = value
                applyNoclip(value)
                ctx:log(value and "noclip on" or "noclip off")
            elseif controlId == "reset" then
                ctx:set("walkSpeed", 16)
                ctx:set("jumpHeight", 7.2)
                ctx:set("noclip", false)
                ctx:set("infiniteJump", false)
                ctx:log("reset to defaults")
            end
        end,
        onStop = function()
            restore()
        end,
    })
end

--------------------------------------------------------------------------------
-- 14. Module: overlay
--------------------------------------------------------------------------------

do
    local MAX_ADORNMENTS = 600
    local OVERLAY_COLOR = Color3.fromRGB(88, 205, 160)
    local folder = nil

    local function clearOverlay()
        if folder then
            pcall(function()
                folder:Destroy()
            end)
            folder = nil
        end
    end

    local function buildOverlay(ctx)
        clearOverlay()
        local holder = make("Folder", workspace, { Name = "HarnessOverlay" })
        local candidates = workspace:GetDescendants()
        local count = 0

        for _, descendant in ipairs(candidates) do
            if count >= MAX_ADORNMENTS then
                break
            end
            if descendant:IsA("BasePart") and descendant ~= nil then
                local ok = pcall(function()
                    make("BoxHandleAdornment", holder, {
                        Adornee = descendant,
                        Size = descendant.Size + Vector3.new(0.1, 0.1, 0.1),
                        Color3 = OVERLAY_COLOR,
                        Transparency = 0.7,
                        AlwaysOnTop = true,
                        ZIndex = 4,
                        Name = "PartBox",
                    })
                end)
                if ok then
                    count = count + 1
                end
            end
        end

        folder = holder
        ctx:log("overlay: %d of %d parts", count, #candidates)
        if count >= MAX_ADORNMENTS then
            ctx:log("capped at %d parts to stay within frame budget", MAX_ADORNMENTS)
        end
    end

    Harness:RegisterModule({
        id = "overlay",
        name = "Geometry",
        summary = "Draws a wireframe box around parts so you can spot colliders, "
            .. "holes and unreachable ledges while building.",
        controls = {
            { type = "toggle", id = "enabled", label = "Show part boxes" },
            { type = "button", id = "refresh", label = "Rebuild" },
        },
        onChange = function(controlId, value, ctx)
            if controlId == "enabled" then
                if value then
                    buildOverlay(ctx)
                else
                    clearOverlay()
                end
            elseif controlId == "refresh" and ctx:get("enabled") then
                buildOverlay(ctx)
            end
        end,
        onStop = function()
            clearOverlay()
        end,
    })
end

--------------------------------------------------------------------------------
-- 15. Module: movement
--------------------------------------------------------------------------------

do
    local MAX_DISTANCE = 500
    local FLOOR_OFFSET = 3.5

    local function raycastFilter(character)
        local params = RaycastParams.new()
        params.FilterType = Enum.RaycastFilterType.Exclude or Enum.RaycastFilterType.Blacklist
        params.FilterDescendantsInstances = character and { character } or {}
        params.IgnoreWater = true
        return params
    end

    local function crosshairPosition(character)
        local camera = workspace.CurrentCamera
        if not camera then
            return nil
        end
        local viewport = camera.ViewportSize
        local ray = camera:ViewportPointToRay(viewport.X * 0.5, viewport.Y * 0.5)
        local result = workspace:Raycast(ray.Origin, ray.Direction * MAX_DISTANCE, raycastFilter(character))
        if not result then
            return nil
        end
        return result.Position + result.Normal * FLOOR_OFFSET
    end

    local function teleportTo(position)
        local character, humanoid = currentCharacter()
        if not character or not humanoid then
            return false, "no live character"
        end
        local root = character:FindFirstChild("HumanoidRootPart")
        if not root then
            return false, "character has no HumanoidRootPart"
        end
        character:PivotTo(CFrame.new(position) * (root.CFrame - root.CFrame.Position))
        return true
    end

    Harness:RegisterModule({
        id = "movement",
        name = "Movement",
        summary = "Jump to the surface under the crosshair, or back to spawn. "
            .. "The character keeps its facing direction.",
        controls = {
            { type = "button", id = "crosshair", label = "Teleport to crosshair" },
            { type = "button", id = "spawn", label = "Teleport to spawn" },
        },
        onChange = function(controlId, _, ctx)
            if controlId == "crosshair" then
                local character = currentCharacter()
                local position = crosshairPosition(character)
                if not position then
                    ctx:log("nothing solid within %d studs", MAX_DISTANCE)
                    return
                end
                local ok, reason = teleportTo(position)
                ctx:log(ok and string.format("moved to %.0f, %.0f, %.0f", position.X, position.Y, position.Z)
                    or ("teleport failed: " .. tostring(reason)))
            elseif controlId == "spawn" then
                local spawn = workspace:FindFirstChildWhichIsA("SpawnLocation", true)
                if not spawn then
                    ctx:log("no SpawnLocation in workspace")
                    return
                end
                local ok, reason = teleportTo(spawn.Position + Vector3.new(0, FLOOR_OFFSET, 0))
                ctx:log(ok and "moved to spawn" or ("teleport failed: " .. tostring(reason)))
            end
        end,
    })
end

--------------------------------------------------------------------------------
-- 16. Boot
--------------------------------------------------------------------------------

ENV.__LocalTestHarness = Harness

local bootOk, bootErr = pcall(function()
    Harness:_boot()
end)

if not bootOk then
    ENV.__LocalTestHarness = nil
    pcall(Harness.Unload, Harness)
    error("[Harness] failed to start: " .. tostring(bootErr), 0)
end
