--[[
    Local Test Harness · loader
    Paste this into Delta (or any executor with HttpGet + loadstring) while a
    playtest is running. It downloads harness.lua from the repository and runs
    it. Re-running it unloads the previous panel first.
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

local ok, source = pcall(function()
    return game:HttpGet(url)
end)

if not ok or type(source) ~= "string" or source == "" then
    error("[Harness] download failed: " .. tostring(source), 0)
end

local chunk, compileError = loadstring(source)
if not chunk then
    error("[Harness] harness.lua did not compile: " .. tostring(compileError), 0)
end

chunk()
