-- More Used Vehicles (FS25)
-- More machines in the shop's used sales list, listed for longer.
--
-- How it works:
--   * Raises the game's own limits on VehicleSaleSystem (max generated offers,
--     hourly chance, minimum machine value, multiplayer sold-vehicle limits).
--   * Once per in-game hour, on the server, rolls a few extra chances to add an
--     offer while the list is below the cap, using the game's own
--     generateRandomVehicle(), so offers look exactly like normal ones.
--   * New generated offers get a longer listing time (minHours..maxHours).
--   * Shortly after the save loads, the list is topped up to startOffers.
--
-- Dedicated server notes:
--   * All logic runs on the server only. Clients get new offers through the
--     game's own sale events, so the mod adds no network traffic of its own.
--   * No per-frame update; work happens once per in-game hour.
--
-- Settings (created with defaults on first start, read once at start):
--   <profile>/modSettings/FS25_MoreUsedVehicles.xml

MoreUsedVehicles = {}
MoreUsedVehicles.MOD_NAME = g_currentModName
MoreUsedVehicles.MOD_DIR = g_currentModDirectory
MoreUsedVehicles.SETTINGS_FILE = "FS25_MoreUsedVehicles.xml"
MoreUsedVehicles.MAX_IDS = 250 -- sale ids are 1..255 in the game; keep a margin

-- Defaults (overridden by the settings file)
MoreUsedVehicles.settings = {
    maxOffers = 25,          -- generated (dealer) offers at once      (game 5)
    hourlyChance = 0.35,     -- chance per roll that an offer appears   (game 0.15)
    extraRollsPerHour = 3,   -- extra rolls per hour on top of the game's one
    minHours = 48,           -- listing time for new generated offers   (game ~20)
    maxHours = 96,           --                                          (game ~40)
    minItemValue = 5000,     -- cheapest machine that can be offered    (game 10000)
    startOffers = 10,        -- top up to this many soon after loading (0 = off)
    soldListChance = 0.8,    -- MP: chance a sold machine gets listed   (game 0.8)
    maxSoldOffers = 40,      -- MP: player-sold offers at once          (game 20)
    logOffers = false,       -- log every offer the mod adds
}

-- Game constants we change: settings key -> VehicleSaleSystem field
MoreUsedVehicles.CONSTANTS = {
    { field = "MAX_GENERATED_ITEMS",       key = "maxOffers" },
    { field = "GENERATED_HOURLY_CHANCE",   key = "hourlyChance" },
    { field = "MINIMUM_ITEM_VALUE",        key = "minItemValue" },
    { field = "MULTIPLAYER_ACCEPT_CHANCE", key = "soldListChance" },
    { field = "MAX_MULTIPLAYER_ITEMS",     key = "maxSoldOffers" },
}

MoreUsedVehicles.original = {}       -- field -> game value before we changed it
MoreUsedVehicles.isActive = false
MoreUsedVehicles.canGenerate = false
MoreUsedVehicles.loadingDepth = 0    -- > 0 while the game loads offers from the save
MoreUsedVehicles.startFillDone = false
MoreUsedVehicles.generateErrorLogged = false
MoreUsedVehicles.stats = { added = 0, failed = 0, extended = 0 }

local function log(fmt, ...)
    print(string.format("[MoreUsedVehicles] " .. fmt, ...))
end

local function warn(fmt, ...)
    Logging.warning("[MoreUsedVehicles] " .. fmt, ...)
end

local function clamp(v, lo, hi)
    return math.max(lo, math.min(hi, v))
end

local function isServer()
    return g_currentMission ~= nil and g_currentMission:getIsServer()
end

local function getSaleSystem()
    return g_currentMission ~= nil and g_currentMission.vehicleSaleSystem or nil
end

----------------------------------------------------------------------------
-- Settings
----------------------------------------------------------------------------

local ROOT = "moreUsedVehicles"

local FIELDS = {
    { key = "maxOffers",         kind = "int",   note = "Dealer offers in the list at once (game 5)" },
    { key = "hourlyChance",      kind = "float", note = "Chance per roll that a new offer appears, 0-1 (game 0.15)" },
    { key = "extraRollsPerHour", kind = "int",   note = "Extra rolls each in-game hour on top of the game's own one" },
    { key = "minHours",          kind = "int",   note = "Shortest listing time for new offers, in-game hours" },
    { key = "maxHours",          kind = "int",   note = "Longest listing time for new offers, in-game hours" },
    { key = "minItemValue",      kind = "int",   note = "Cheapest machine (new price) that can be offered (game 10000)" },
    { key = "startOffers",       kind = "int",   note = "Top the list up to this many offers in the first hour after loading (0 = off)" },
    { key = "soldListChance",    kind = "float", note = "Multiplayer: chance a machine a player sells is listed, 0-1 (game 0.8)" },
    { key = "maxSoldOffers",     kind = "int",   note = "Multiplayer: player-sold offers in the list at once (game 20)" },
    { key = "logOffers",         kind = "bool",  note = "Write a log line for every offer the mod adds" },
}

function MoreUsedVehicles.getSettingsPath()
    return getUserProfileAppPath() .. "modSettings/" .. MoreUsedVehicles.SETTINGS_FILE
end

function MoreUsedVehicles.writeDefaultSettings(path)
    createFolder(getUserProfileAppPath() .. "modSettings/")

    local xmlFile = XMLFile.create("moreUsedVehiclesSettings", path, ROOT)
    if xmlFile == nil then
        return
    end

    local s = MoreUsedVehicles.settings
    for i, f in ipairs(FIELDS) do
        local key = string.format("%s.setting(%d)", ROOT, i - 1)
        xmlFile:setString(key .. "#name", f.key)
        xmlFile:setString(key .. "#value", tostring(s[f.key]))
        xmlFile:setString(key .. "#note", f.note)
    end

    xmlFile:save()
    xmlFile:delete()
    log("Created default settings file: %s", path)
end

local function parseValue(kind, raw, default)
    if raw == nil then
        return default
    end
    if kind == "bool" then
        raw = string.lower(raw)
        if raw == "true" or raw == "1" or raw == "yes" then
            return true
        elseif raw == "false" or raw == "0" or raw == "no" then
            return false
        end
        return default
    end
    local n = tonumber(raw)
    if n == nil then
        return default
    end
    if kind == "int" then
        n = math.floor(n + 0.5)
    end
    return n
end

function MoreUsedVehicles.loadSettings()
    local path = MoreUsedVehicles.getSettingsPath()
    local s = MoreUsedVehicles.settings

    local ok, err = pcall(function()
        if not fileExists(path) then
            MoreUsedVehicles.writeDefaultSettings(path)
            return
        end

        local xmlFile = XMLFile.loadIfExists("moreUsedVehiclesSettings", path)
        if xmlFile == nil then
            return
        end

        local kinds = {}
        for _, f in ipairs(FIELDS) do
            kinds[f.key] = f.kind
        end

        xmlFile:iterate(ROOT .. ".setting", function(_, key)
            local name = xmlFile:getString(key .. "#name")
            if name ~= nil and kinds[name] ~= nil then
                s[name] = parseValue(kinds[name], xmlFile:getString(key .. "#value"), s[name])
            elseif name ~= nil then
                warn("Unknown setting '%s' ignored", name)
            end
        end)

        xmlFile:delete()
    end)

    if not ok then
        warn("Could not read settings file, using defaults: %s", tostring(err))
    end

    -- Accept 35 as well as 0.35
    if s.hourlyChance > 1 then s.hourlyChance = s.hourlyChance / 100 end
    if s.soldListChance > 1 then s.soldListChance = s.soldListChance / 100 end

    s.hourlyChance = clamp(s.hourlyChance, 0, 1)
    s.soldListChance = clamp(s.soldListChance, 0, 1)
    s.maxOffers = clamp(s.maxOffers, 0, MoreUsedVehicles.MAX_IDS)
    s.maxSoldOffers = clamp(s.maxSoldOffers, 0, MoreUsedVehicles.MAX_IDS - s.maxOffers)
    s.extraRollsPerHour = clamp(s.extraRollsPerHour, 0, 20)
    s.minHours = clamp(s.minHours, 1, 2000)
    s.maxHours = clamp(s.maxHours, s.minHours, 2000)
    s.minItemValue = math.max(0, s.minItemValue)
    s.startOffers = clamp(s.startOffers, 0, s.maxOffers)
end

----------------------------------------------------------------------------
-- Game constants
----------------------------------------------------------------------------

function MoreUsedVehicles.applyConstants()
    local s = MoreUsedVehicles.settings
    local vss = getSaleSystem()
    local changes = {}

    for _, c in ipairs(MoreUsedVehicles.CONSTANTS) do
        local current = VehicleSaleSystem[c.field]
        if current == nil then
            warn("VehicleSaleSystem.%s not found (game update?), '%s' not applied", c.field, c.key)
        else
            if MoreUsedVehicles.original[c.field] == nil then
                MoreUsedVehicles.original[c.field] = current
            end
            VehicleSaleSystem[c.field] = s[c.key]
            -- Some systems keep their own copy on the instance
            if vss ~= nil and rawget(vss, c.field) ~= nil then
                rawset(vss, c.field, s[c.key])
            end
            table.insert(changes, string.format("%s %s->%s", c.field,
                tostring(MoreUsedVehicles.original[c.field]), tostring(s[c.key])))
        end
    end

    if #changes > 0 then
        log("Game limits: %s", table.concat(changes, ", "))
    end
end

----------------------------------------------------------------------------
-- Offers
----------------------------------------------------------------------------

local function countGenerated(vss)
    local n = 0
    for _, item in ipairs(vss.items or {}) do
        if item.isGenerated then
            n = n + 1
        end
    end
    return n
end

-- Adds one generated offer through the game's own generator. true if added.
function MoreUsedVehicles.generateOne(vss)
    if #(vss.items or {}) >= MoreUsedVehicles.MAX_IDS then
        return false
    end

    for _ = 1, 3 do
        local before = #vss.items
        local ok, result = pcall(vss.generateRandomVehicle, vss)
        if not ok then
            if not MoreUsedVehicles.generateErrorLogged then
                MoreUsedVehicles.generateErrorLogged = true
                warn("generateRandomVehicle failed, extra offers paused until restart: %s", tostring(result))
            end
            MoreUsedVehicles.canGenerate = false
            return false
        end

        if #vss.items > before then
            MoreUsedVehicles.stats.added = MoreUsedVehicles.stats.added + 1
            if MoreUsedVehicles.settings.logOffers then
                local item = vss.items[#vss.items]
                log("Added offer %s (%s h)", tostring(item ~= nil and item.xmlFilename or "?"),
                    tostring(item ~= nil and item.timeLeft or "?"))
            end
            return true
        end

        -- In case the generator returns the offer instead of adding it
        if type(result) == "table" and result.xmlFilename ~= nil then
            vss:addSale(result)
            if #vss.items > before then
                MoreUsedVehicles.stats.added = MoreUsedVehicles.stats.added + 1
                return true
            end
        end
        -- Nothing suitable rolled this time; try again
    end

    MoreUsedVehicles.stats.failed = MoreUsedVehicles.stats.failed + 1
    return false
end

-- Tops the generated offers up to `target`. Returns how many were added.
function MoreUsedVehicles.fillTo(vss, target)
    target = math.min(target, MoreUsedVehicles.settings.maxOffers)
    local added = 0
    local count = countGenerated(vss)
    local attempts = 0
    while count < target and attempts < target * 2 and MoreUsedVehicles.canGenerate do
        attempts = attempts + 1
        if MoreUsedVehicles.generateOne(vss) then
            added = added + 1
            count = countGenerated(vss)
        end
    end
    return added
end

function MoreUsedVehicles:onHourChanged()
    if not MoreUsedVehicles.isActive or not MoreUsedVehicles.canGenerate or not isServer() then
        return
    end

    local vss = getSaleSystem()
    if vss == nil or vss.items == nil then
        return
    end

    local s = MoreUsedVehicles.settings

    if not MoreUsedVehicles.startFillDone then
        MoreUsedVehicles.startFillDone = true
        if s.startOffers > 0 then
            local added = MoreUsedVehicles.fillTo(vss, s.startOffers)
            if added > 0 then
                log("Topped up used sales with %d offers (%d dealer offers listed)", added, countGenerated(vss))
            end
        end
    end

    for _ = 1, s.extraRollsPerHour do
        if countGenerated(vss) >= s.maxOffers then
            break
        end
        if math.random() < s.hourlyChance then
            MoreUsedVehicles.generateOne(vss)
        end
    end
end

----------------------------------------------------------------------------
-- Hooks
----------------------------------------------------------------------------

-- Longer listing time for new generated offers (not for offers loaded from the save)
function MoreUsedVehicles.addSale(vss, superFunc, entry, ...)
    if MoreUsedVehicles.isActive and MoreUsedVehicles.loadingDepth == 0 and type(entry) == "table"
        and entry.isGenerated and isServer() then
        local s = MoreUsedVehicles.settings
        local hours = math.random(s.minHours, s.maxHours)
        if entry.timeLeft == nil or entry.timeLeft < hours then
            entry.timeLeft = hours
            MoreUsedVehicles.stats.extended = MoreUsedVehicles.stats.extended + 1
        end
    end
    return superFunc(vss, entry, ...)
end

function MoreUsedVehicles.loadFromXMLFile(vss, superFunc, ...)
    MoreUsedVehicles.loadingDepth = MoreUsedVehicles.loadingDepth + 1
    local results = { pcall(superFunc, vss, ...) }
    MoreUsedVehicles.loadingDepth = MoreUsedVehicles.loadingDepth - 1
    if not results[1] then
        error(results[2], 0)
    end
    return unpack(results, 2)
end

function MoreUsedVehicles.onLoadMapFinished()
    if not isServer() then
        return
    end

    local ok, err = pcall(function()
        MoreUsedVehicles.loadSettings()
        MoreUsedVehicles.applyConstants()

        MoreUsedVehicles.canGenerate = VehicleSaleSystem.generateRandomVehicle ~= nil
        if not MoreUsedVehicles.canGenerate then
            warn("VehicleSaleSystem.generateRandomVehicle not found (game update?); only game limits changed")
        end

        g_messageCenter:subscribe(MessageType.HOUR_CHANGED, MoreUsedVehicles.onHourChanged, MoreUsedVehicles)
        MoreUsedVehicles.isActive = true

        local s = MoreUsedVehicles.settings
        log("Active. Max %d dealer offers, %d%% x %d extra rolls per hour, listed %d-%d h, from %d",
            s.maxOffers, math.floor(s.hourlyChance * 100 + 0.5), s.extraRollsPerHour,
            s.minHours, s.maxHours, s.minItemValue)
    end)

    if not ok then
        MoreUsedVehicles.isActive = false
        warn("Failed to start, mod inactive: %s", tostring(err))
    end
end

function MoreUsedVehicles.onMissionDelete()
    if g_messageCenter ~= nil then
        g_messageCenter:unsubscribeAll(MoreUsedVehicles)
    end
    -- Put the game's values back so a later save without the mod is unaffected
    for field, value in pairs(MoreUsedVehicles.original) do
        VehicleSaleSystem[field] = value
    end
    MoreUsedVehicles.original = {}
    MoreUsedVehicles.isActive = false
    MoreUsedVehicles.startFillDone = false
    MoreUsedVehicles.loadingDepth = 0
end

----------------------------------------------------------------------------
-- Console
----------------------------------------------------------------------------

function MoreUsedVehicles:consoleStatus()
    local vss = getSaleSystem()
    local total = vss ~= nil and vss.items ~= nil and #vss.items or 0
    local generated = vss ~= nil and vss.items ~= nil and countGenerated(vss) or 0
    return string.format("MoreUsedVehicles: active=%s offers=%d (dealer %d of max %d, sold by players %d) added by mod=%d failed rolls=%d longer listings=%d",
        tostring(MoreUsedVehicles.isActive), total, generated, MoreUsedVehicles.settings.maxOffers,
        total - generated, MoreUsedVehicles.stats.added, MoreUsedVehicles.stats.failed, MoreUsedVehicles.stats.extended)
end

function MoreUsedVehicles:consoleFill()
    if not isServer() then
        return "MoreUsedVehicles: run this on the server / host"
    end
    local vss = getSaleSystem()
    if vss == nil or not MoreUsedVehicles.isActive or not MoreUsedVehicles.canGenerate then
        return "MoreUsedVehicles: not active"
    end
    local added = MoreUsedVehicles.fillTo(vss, MoreUsedVehicles.settings.maxOffers)
    return string.format("MoreUsedVehicles: added %d offers (%d dealer offers listed)", added, countGenerated(vss))
end

----------------------------------------------------------------------------
-- Install
----------------------------------------------------------------------------

if VehicleSaleSystem ~= nil then
    if VehicleSaleSystem.addSale ~= nil then
        VehicleSaleSystem.addSale = Utils.overwrittenFunction(VehicleSaleSystem.addSale, MoreUsedVehicles.addSale)
    end
    if VehicleSaleSystem.loadFromXMLFile ~= nil then
        VehicleSaleSystem.loadFromXMLFile = Utils.overwrittenFunction(VehicleSaleSystem.loadFromXMLFile, MoreUsedVehicles.loadFromXMLFile)
    end

    FSBaseMission.loadMapFinished = Utils.appendedFunction(FSBaseMission.loadMapFinished, MoreUsedVehicles.onLoadMapFinished)
    FSBaseMission.delete = Utils.prependedFunction(FSBaseMission.delete, MoreUsedVehicles.onMissionDelete)

    addConsoleCommand("muvStatus", "More Used Vehicles: show used sale counts", "consoleStatus", MoreUsedVehicles)
    addConsoleCommand("muvFill", "More Used Vehicles: fill the used sales list to the maximum now", "consoleFill", MoreUsedVehicles)
else
    Logging.warning("[MoreUsedVehicles] VehicleSaleSystem not found (game update?); mod inactive")
end
