--[[
    Functions System

    This populates information and properties for all systems to use or make available to other
    systems. 
]]

local _, Addon = ...
local L = Addon:GetLocale()
local DEBUG_CHANNEL = "functions"
local function debugp(...) Addon:Debug(DEBUG_CHANNEL, ...) end

local INITIAL_EQUIPMENT_SET_RETRY_DELAY = 1
local MAX_EQUIPMENT_SET_RETRY_DELAY = 30
local MAX_EQUIPMENT_SET_RETRY_DURATION = 120

-- Feature Def
local Functions = {}

function Functions:GetDependencies()
    return { "status" }
end

-- Profession functions

local PROFESSION_MAP = {
    ALCHEMY = 171,
    BLACKSMITHING = 164,
    ENCHANTING = 333,
    ENGINEERING = 202,
    HERBALISM = 182,
    INSCRIPTION = 773,
    JEWELCRAFTING = 755,
    LEATHERWORKING = 165,
    MINING = 186,
    SKINNING = 393,
    TAILORING = 197,
}

local prof1Id = nil
local prof2Id = nil

local function updateProfessionIds()
    local prof1, prof2 = GetProfessions()
    local changed = false

    -- First prof may not be learned
    if prof1 then
        profInfo1 = {GetProfessionInfo(prof1)}

        -- in most cases it will be the same profession.
        if prof1Id ~= profInfo1[7] then
            prof1Id = profInfo1[7]
            changed = true
        end
    else
        -- Check if we unlearned the prof
        if prof1Id then
            prof1Id = nil
            changed = true
        end
    end

    -- Second prof may not be learned
    if prof2 then
        profInfo2 = {GetProfessionInfo(prof2)}
        if prof2Id ~= profInfo2[7] then
            prof2Id = profInfo2[7]
            changed = true
        end
    else
        -- Check if we unlearned the prof
        if prof2Id then
            prof2Id = nil
            changed = true
        end
    end

    if changed then
        -- If changed rebuild the item result cache since any profession rules need re-evaluation.
        debugp("Professions changed, clearing the cache.")
        Addon:ClearItemResultCache("Professions Changed")
    end
end

-- These may be nil if the character hasn't learned a profession yet or dropped one.
function Functions:GetProfessionIds()
    return prof1Id, prof2Id
end

local function macCrashCheck(equipmentSetId)
    if not IsMacClient() then return false end

    -- Mac clients can crash if equipment set has invalid items
    -- and we request location.
    for _, id in pairs(C_EquipmentSet.GetItemIDs(equipmentSetId)) do
        if not C_Item.GetItemInfoInstant(id) then
            -- Invalid item in this set, we cannot process the set.
            -- Warn the user that they have a crash-causing Equipment Set
            local name = C_EquipmentSet.GetEquipmentSetInfo(equipmentSetId)
            Addon:Output(Addon.Systems.Chat.MessageType.Console, L["MAC_CLIENT_CRASH_WARNING"], name);
            return true
        end
    end

    return false
end

local equipmentSetGUIDs = {}
function Functions:GetEquipmentSetsForGUID(itemGUID)
    return equipmentSetGUIDs[itemGUID]
end

-- Bag update is called on login when the bags are ready.
-- If we call GetItemLocations before this happens, we will get empty results
local firstScanCompleted = false
local firstBagUpdateSeen = false
local equipmentSetRetryActive = false
local equipmentSetRetryToken = 0

-- Get all item guids and to which equipment set they belong.
-- TODO: add bank check, this hsould be safe to update more frequently, as long as it isn't constant.
-- if soemthing goes into inventory from bank, we need to update this list
local function updateEquipmentSetGUIDs(finalAttempt)
    debugp("Updating EquipmentSet GUIDs")
    local itemSets = C_EquipmentSet.GetEquipmentSetIDs()
    local updatedGUIDs = {}
    local hasEquipmentSets = #itemSets > 0
    local pending = not hasEquipmentSets

    for _, setId in ipairs(itemSets) do

        if macCrashCheck(setId) then
            -- macCrashCheck will warn the user that equipment sets will not be checked.
            -- Let them fix the bad data which will prevent other addons from crashing them.
            equipmentSetGUIDs = {}
            firstScanCompleted = true
            Addon:ClearItemResultCache()
            return true, hasEquipmentSets
        end

        local locations = C_EquipmentSet.GetItemLocations(setId)
        if not locations or not next(locations) then
            pending = true
            locations = locations or {}
        end

        for _, eLocation in pairs(locations) do
            if eLocation > 1 then
                -- Blizzard has changed this API signature three times. This should work if/when Blizzard back-ports GetLocationData.
                -- Midnight uses EquipmentManager_GetLocationData
                local player, bank, bags, slot, bag
                if EquipmentManager_GetLocationData then
                    local data = EquipmentManager_GetLocationData(eLocation)
                    player, bank, bags, slot, bag = data.isPlayer, data.isBank, data.isBags, data.slot, data.bag
                elseif Addon.Systems.Info.IsClassicCurrent then
                    -- No Void Storage on classic, uses UnpackLocation.
                    player, bank, bags, slot, bag = EquipmentManager_UnpackLocation(eLocation)
                else
                    -- Void Storage exists and is 4th argument, uses UnpackLocation.
                    player, bank, bags, _, slot, bag = EquipmentManager_UnpackLocation(eLocation)
                end

                local itemLocation = nil
                if player and bags then
                    -- In a bag
                    itemLocation = ItemLocation:CreateFromBagAndSlot(bag, slot)
                elseif player and slot then
                    -- Equipped
                    itemLocation = ItemLocation:CreateFromEquipmentSlot(slot)
                end

                if itemLocation then
                    local guid = C_Item.GetItemGUID(itemLocation)
                    if guid and guid ~= "" then
                        if not updatedGUIDs[guid] then
                            updatedGUIDs[guid] = {}
                        end
                        table.insert(updatedGUIDs[guid], setId)
                    else
                        pending = true
                    end
                end
            end
        end
    end

    if Addon.IsDebug then
        for k, v in pairs(updatedGUIDs) do
            debugp("GUID = "..tostring(k).."  in "..tostring(#v).." sets")
        end
    end

    if pending and not finalAttempt then
        debugp("Equipment set data is still loading")
        return false
    end

    equipmentSetGUIDs = updatedGUIDs
    firstScanCompleted = not pending
    if pending then
        debugp("Equipment set retry limit reached; applying available data")
    end
    debugp("Equipment set changed, clearing cache")
    Addon:ClearItemResultCache()
    return not pending, hasEquipmentSets
end

local delayLoadEquipmentSetInfo
local startEquipmentSetRetry

local function stopEquipmentSetRetry()
    equipmentSetRetryActive = false
    equipmentSetRetryToken = equipmentSetRetryToken + 1
end

delayLoadEquipmentSetInfo = function(delay, elapsed, retryToken)
    C_Timer.After(delay, function()
        if retryToken ~= equipmentSetRetryToken then return end
        if firstScanCompleted then
            stopEquipmentSetRetry()
            return
        end

        elapsed = elapsed + delay
        local finalAttempt = elapsed >= MAX_EQUIPMENT_SET_RETRY_DURATION
        debugp("Equipment set data is not ready; retrying after %d seconds", elapsed)
        local complete, hasEquipmentSets = updateEquipmentSetGUIDs(finalAttempt)

        if complete then
            stopEquipmentSetRetry()
        elseif finalAttempt then
            stopEquipmentSetRetry()
            debugp("Equipment set data did not finish loading before the retry limit")
            if hasEquipmentSets then
                Addon:Output(
                    Addon.Systems.Chat.MessageType.Console,
                    L["EQUIPMENT_SET_DATA_WARNING"])
            end
        else
            delayLoadEquipmentSetInfo(
                math.min(delay * 2, MAX_EQUIPMENT_SET_RETRY_DELAY, MAX_EQUIPMENT_SET_RETRY_DURATION - elapsed),
                elapsed,
                retryToken)
        end
    end)
end

startEquipmentSetRetry = function()
    if equipmentSetRetryActive then return end
    equipmentSetRetryActive = true
    equipmentSetRetryToken = equipmentSetRetryToken + 1
    delayLoadEquipmentSetInfo(INITIAL_EQUIPMENT_SET_RETRY_DELAY, 0, equipmentSetRetryToken)
end

local function refreshEquipmentSetGUIDs()
    firstScanCompleted = false
    if updateEquipmentSetGUIDs() then
        stopEquipmentSetRetry()
    else
        startEquipmentSetRetry()
    end
end

local function firstEquipmentSetUpdate()
    if firstScanCompleted or firstBagUpdateSeen then return end
    firstBagUpdateSeen = true
    refreshEquipmentSetGUIDs()
end


-- Date functions
-- These use the realm (server) date, which is what the in-game calendar and holiday events follow.

local function getRealmDate()
    if C_DateAndTime and C_DateAndTime.GetCurrentCalendarTime then
        local t = C_DateAndTime.GetCurrentCalendarTime()
        if t then
            return { year = t.year, month = t.month, day = t.monthDay, weekday = t.weekday }
        end
    end

    if CalendarGetDate then
        local weekday, month, day, year = CalendarGetDate()
        return { year = year, month = month, day = day, weekday = weekday }
    end

    -- Last resort. This is the server's time zone offset applied to the epoch.
    local t = date("*t", GetServerTime and GetServerTime() or time())
    return { year = t.year, month = t.month, day = t.day, weekday = t.wday }
end

local function checkDatePart(value, name, min, max)
    if type(value) ~= "number" or value < min or value > max or value ~= math.floor(value) then
        error(string.format("%s must be a whole number from %d to %d", name, min, max))
    end
    return value
end

-- Bag space functions
-- Only general purpose bags are counted (bag family 0). Special bags such as herb or gem bags, and the
-- reagent bag, can't hold arbitrary items so they would give a false idea of how much room there is.

local function getNumFreeSlots(bag)
    if C_Container and C_Container.GetContainerNumFreeSlots then
        return C_Container.GetContainerNumFreeSlots(bag)
    end
    return GetContainerNumFreeSlots(bag)
end

local function countBagSlots()
    local free, total = 0, 0
    for bag = 0, Addon:GetNumTotalEquippedBagSlots() do
        local numFree, bagFamily = getNumFreeSlots(bag)
        if numFree and (bagFamily or 0) == 0 then
            free = free + numFree
            total = total + (Addon:GetContainerNumSlots(bag) or 0)
        end
    end
    return free, total
end

local functionDefinitions =
{
    {
        Name = "IsInEquipmentSet",
        Documentation = L["HELP_ISINEQUIPMENTSET_TEXT"],
        Supported={ Retail=true, Classic=false, RetailNext=true, ClassicCurrent=true },
        Function = function(...)
            local setsToCheck = {...}
            local inSets = Functions:GetEquipmentSetsForGUID(GUID)
            if not inSets then return false end
            if #setsToCheck == 0 and inSets then return true end

            for _, name in ipairs(setsToCheck) do
                local setId = C_EquipmentSet.GetEquipmentSetID(name)
                for _, set in ipairs(inSets) do
                    if set == setId then
                        return true
                    end
                end
            end

            return false
        end,
    },

    {
        Name = "CurrentYear",
        Documentation = "CurrentYear()\n\nReturns the current year according to the realm (server) date.",
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function() return getRealmDate().year end,
    },

    {
        Name = "CurrentMonth",
        Documentation = "CurrentMonth()\n\nReturns the current month (1-12) according to the realm (server) date.\n\n## Examples:\n> CurrentMonth() == 12",
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function() return getRealmDate().month end,
    },

    {
        Name = "CurrentDay",
        Documentation = "CurrentDay()\n\nReturns the current day of the month (1-31) according to the realm (server) date.",
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function() return getRealmDate().day end,
    },

    {
        Name = "CurrentWeekday",
        Documentation = "CurrentWeekday()\n\nReturns the current day of the week according to the realm (server) date, where 1 is Sunday and 7 is Saturday.\n\n## Examples:\n> CurrentWeekday() == 3  -- Tuesday",
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function() return getRealmDate().weekday end,
    },

    {
        Name = "IsDateBetween",
        Documentation =
[[
IsDateBetween( startMonth, startDay, endMonth, endDay )

Returns true if the current realm (server) date falls between the start and end dates, inclusive. The year is ignored, so this repeats every year. Ranges that cross New Year are supported, for example 12/15 to 1/2.

This is useful for seasonal events, since the in-game holiday events run on the realm date.

## Examples:
> IsDateBetween(12, 15, 1, 2)
> IsDateBetween(10, 18, 11, 1) and IsInList("keep")

]],
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function(startMonth, startDay, endMonth, endDay)
            checkDatePart(startMonth, "startMonth", 1, 12)
            checkDatePart(startDay, "startDay", 1, 31)
            checkDatePart(endMonth, "endMonth", 1, 12)
            checkDatePart(endDay, "endDay", 1, 31)

            local now = getRealmDate()
            local today = now.month * 100 + now.day
            local first = startMonth * 100 + startDay
            local last = endMonth * 100 + endDay

            if first <= last then
                return today >= first and today <= last
            end

            -- The range crosses New Year.
            return today >= first or today <= last
        end,
    },

    {
        Name = "HasProfession",
        Documentation = L["HELP_HASPROFESSION"],
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function(...)
            local profsToCheck = {...}
            local prof1Id, prof2Id = Functions:GetProfessionIds()
            for _, id in pairs(profsToCheck) do
                if type(id) == "string" then
                    id = PROFESSION_MAP[string.upper(id)]
                end

                if id == prof1Id or id == prof2Id then
                    return true
                end
            end

            return false
        end,
    },
    {
        Name = "FreeBagSlots",
        Documentation =
[[
FreeBagSlots()

Returns the number of empty slots in your general purpose bags. Special bags (herb bags, gem bags and so on) and the reagent bag are not counted.

This is useful to only act when your bags are getting full.

## Examples:
> FreeBagSlots() < 5
> FreeBagSlots() < 10 and IsInList("sell")

]],
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function()
            local free = countBagSlots()
            return free
        end,
    },

    {
        Name = "TotalBagSlots",
        Documentation =
[[
TotalBagSlots()

Returns the total number of slots, full or empty, in your general purpose bags. Special bags (herb bags, gem bags and so on) and the reagent bag are not counted.

Combine it with FreeBagSlots() to work with a percentage.

## Examples:
> FreeBagSlots() / TotalBagSlots() < 0.1

]],
        Supported={ Retail=true, Classic=true, RetailNext=true, ClassicCurrent=true },
        Function = function()
            local _, total = countBagSlots()
            return total
        end,
    },
}

function Functions:OnInitialize()
    if Addon.IsDebug then
        Addon:RegisterDebugChannel(DEBUG_CHANNEL)
    end

    -- Register our functions first.
    Addon.Systems.Rules:RegisterFunctions(functionDefinitions)

    -- There is no event for when you respec and gain a profession
    -- However, anytime you learn a new profession, you get a new recipe
    Addon:RegisterEvent("NEW_RECIPE_LEARNED", updateProfessionIds)
    Addon:RegisterEvent("PLAYER_TALENT_UPDATE", updateProfessionIds)
    updateProfessionIds()

    -- Equipment sets do not exist on classic.
    if not Addon.Systems.Info.IsClassic then
        -- We only need to get equipment set data whenever a set changes.
        Addon:RegisterEvent("EQUIPMENT_SETS_CHANGED", refreshEquipmentSetGUIDs)

        -- Equipment set items may be in the bank, so anytime we close the
        -- bank we need to regenerate the equipment set mappings.
        Addon:RegisterEvent("BANKFRAME_CLOSED", refreshEquipmentSetGUIDs)

        -- Initial population of the equipment set data must happen on bag update
        Addon:RegisterEvent("BAG_UPDATE", firstEquipmentSetUpdate)


        -- Try to do an initial update and retry while the saved data is unavailable.
        refreshEquipmentSetGUIDs()
    end
end

function Functions:Shutdown()
end

Addon.Features.Functions = Functions