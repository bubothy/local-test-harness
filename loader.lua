--[[
    Local Test Harness · loader
    Paste this into Delta (or any executor with HttpGet + loadstring) while a
    playtest is running. It downloads harness.lua from the repository and runs
    it. Re-running it unloads the previous panel first.

    Every step is reported: if the download, the compile or the boot fails, the
    reason is drawn on screen as well as printed, so a phone launch never fails
    silently.
]]

local REPOSITORY = "bubothy/local-test-harness"
local BRANCH = "main"

local SOURCE = string.format(
    "https://raw.githubusercontent.com/%s/%s/harness.lua",
    REPOSITORY,
    BRANCH
)

-- Cache-bust so a fresh push shows up immediately instead of after GitHub's
-- raw CDN window.
local url = SOURCE .. "?v=" .. tostring(os.time())

local waitFn = (task and task.wait) or wait

local function guiCandidates()
    local list = {}
    if gethui then
        local ok, hidden = pcall(gethui)
        if ok and hidden then
            table.insert(list, hidden)
        end
    end
    local ok, coreGui = pcall(function()
        return game:GetService("CoreGui")
    end)
    if ok and coreGui then
        table.insert(list, coreGui)
    end
    local okPlayers, players = pcall(function()
        return game:GetService("Players")
    end)
    local player = okPlayers and players and players.LocalPlayer
    local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
    if playerGui then
        table.insert(list, playerGui)
    end
    return list
end

local function forgetPreviousError()
    for _, parent in ipairs(guiCandidates()) do
        local existing = parent:FindFirstChild("LocalTestHarnessLoadError")
        if existing then
            pcall(function()
                existing:Destroy()
            end)
        end
    end
end

local function report(stage, detail)
    local message = string.format("[Harness] %s failed: %s", stage, tostring(detail))
    warn(message)
    pcall(print, message)

    local drawn = pcall(function()
        forgetPreviousError()

        local gui = Instance.new("ScreenGui")
        gui.Name = "LocalTestHarnessLoadError"
        gui.ResetOnSpawn = false
        gui.IgnoreGuiInset = true
        gui.DisplayOrder = 1000
        gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

        local attached = false
        for _, parent in ipairs(guiCandidates()) do
            local ok = pcall(function()
                gui.Parent = parent
            end)
            if ok and gui.Parent == parent then
                attached = true
                break
            end
        end
        if not attached then
            gui:Destroy()
            return
        end

        local camera = workspace.CurrentCamera
        local viewport = camera and camera.ViewportSize or Vector2.new(360, 240)
        local width = math.min(340, math.max(240, viewport.X - 24))

        local box = Instance.new("Frame")
        box.Size = UDim2.fromOffset(width, 0)
        box.AutomaticSize = Enum.AutomaticSize.Y
        box.Position = UDim2.fromOffset(12, 84)
        box.BackgroundColor3 = Color3.fromRGB(24, 26, 33)
        box.BorderSizePixel = 0
        box.Parent = gui

        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(0, 8)
        corner.Parent = box

        local padding = Instance.new("UIPadding")
        padding.PaddingTop = UDim.new(0, 12)
        padding.PaddingBottom = UDim.new(0, 12)
        padding.PaddingLeft = UDim.new(0, 12)
        padding.PaddingRight = UDim.new(0, 12)
        padding.Parent = box

        local label = Instance.new("TextLabel")
        label.Size = UDim2.new(1, 0, 0, 0)
        label.AutomaticSize = Enum.AutomaticSize.Y
        label.BackgroundTransparency = 1
        label.Font = Enum.Font.GothamMedium
        label.Text = string.format(
            "Local Test Harness couldn't load\n\n%s failed\n\n%s",
            stage,
            tostring(detail)
        )
        label.TextColor3 = Color3.fromRGB(233, 236, 243)
        label.TextSize = 13
        label.TextWrapped = true
        label.TextXAlignment = Enum.TextXAlignment.Left
        label.Parent = box
    end)

    if not drawn then
        pcall(print, "[Harness] could not draw the error panel either")
    end
end

local function download(target)
    if type(game.HttpGet) ~= "function" then
        return nil, "game:HttpGet is not available in this executor"
    end
    local ok, result = pcall(function()
        return game:HttpGet(target)
    end)
    if not ok then
        return nil, result
    end
    if type(result) ~= "string" or #result < 1000 then
        return nil, string.format("expected Lua source, got %d bytes", type(result) == "string" and #result or 0)
    end
    return result
end

local source, downloadError = download(url)
if not source then
    report("download", downloadError)
    return
end

if type(loadstring) ~= "function" then
    report("compile", "loadstring is not available in this executor")
    return
end

local chunk, compileError = loadstring(source)
if not chunk then
    report("compile", compileError)
    return
end

local ran, runError = pcall(chunk)
if not ran then
    report("startup", runError)
    return
end

-- The script can finish without error and still leave nothing usable on
-- screen, for example when every GUI container refuses the ScreenGui.
waitFn(0.15)

local visible = false
for _, parent in ipairs(guiCandidates()) do
    if parent:FindFirstChild("LocalTestHarness") then
        visible = true
        break
    end
end

if not visible then
    report(
        "render",
        "the harness ran without an error but no panel was found; this executor is not exposing a writable GUI container"
    )
end
