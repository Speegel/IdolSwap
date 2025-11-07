-- IdolSwap.lua 
-- Swaps idols for before casting specific spells, but ONLY when the spell is ready (no CD/GCD).
-- =====================
-- Locals / Aliases
-- =====================
local GetContainerNumSlots  = GetContainerNumSlots
local GetContainerItemLink  = GetContainerItemLink
local UseContainerItem      = UseContainerItem
local GetInventoryItemLink  = GetInventoryItemLink
local GetSpellName          = GetSpellName
local GetSpellCooldown      = GetSpellCooldown
local GetTime               = GetTime
local string_find           = string.find
local BOOKTYPE_SPELL        = BOOKTYPE_SPELL or "spell"
-- === Bag Index ===
local NameIndex   = {}  -- [itemName] = {bag=#, slot=#, link="|Hitem:..|h[Name]|h|r"}
local IdIndex     = {}  -- [itemID]   = {bag=#, slot=#, link=...}  (optional use later)
local reindexQueued = false

local IdolSwapEnabled = true
local lastEquippedIdol = nil
local lastSwapTime = 0
-- =====================
-- Config
-- =====================
-- Generic throttle for GCD spells
local SWAP_DELAY = 1.46

-- Map spells -> preferred idol name (bag/equipped link substring match)
local IdolMap = {
    ["moonfire"]     = "Idol of the Moon",
    ["Moonfire"]     = "Idol of the Moon",
    ["Insect Swarm"] = "Idol of Propagation",
    ["insect swarm"] = "Idol of Propagation",
    ["Starfire"]     = "Idol of Ebb and Flow",
    ["starfire"]     = "Idol of Ebb and Flow",
}

local WatchedNames = {}
for _, name in pairs(IdolMap) do
    WatchedNames[name] = true
end

-- Extract numeric itemID from an item link (1.12 safe)
local function ItemIDFromLink(link)
    if not link then return nil end
    local _, _, id = string_find(link, "item:(%d+)")
    return id and tonumber(id) or nil
end

local function BuildBagIndex()
    -- wipe current
    for k in pairs(NameIndex) do NameIndex[k] = nil end
    for k in pairs(IdIndex)   do IdIndex[k]   = nil end

    for bag = 0, 4 do
        local slots = GetContainerNumSlots(bag)
        if slots and slots > 0 then
            for slot = 1, slots do
                local link = GetContainerItemLink(bag, slot)
                if link then
                    -- Extract plain item name safely
                    local _, _, bracketName = string_find(link, "%[(.-)%]")
                    if bracketName and WatchedNames[bracketName] then
                        NameIndex[bracketName] = { bag = bag, slot = slot, link = link }
                        local id = ItemIDFromLink(link)
                        if id then
                            IdIndex[id] = { bag = bag, slot = slot, link = link }
                        end
                    end
                end
            end
        end
    end
end

local IdolSwapFrame = CreateFrame("Frame")
IdolSwapFrame:RegisterEvent("PLAYER_LOGIN")
IdolSwapFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
IdolSwapFrame:RegisterEvent("BAG_UPDATE")

IdolSwapFrame:SetScript("OnEvent", function(_, event)
    if event == "PLAYER_LOGIN" or event == "PLAYER_ENTERING_WORLD" then
        BuildBagIndex()
    elseif event == "BAG_UPDATE" then
        -- simple & safe: rebuild immediately (cost is tiny since we only watch idols)
        BuildBagIndex()
    end
end)

-- =====================
-- Rank-aware spell parsing
-- =====================
local function SplitNameAndRank(spellSpec)
    if not spellSpec then return nil, nil end
    -- string.find returns: start, finish, CAP1, CAP2, ...
    local _, _, base, rnum = string_find(spellSpec, "^(.-)%s*%(%s*[Rr][Aa][Nn][Kk]%s*(%d+)%s*%)%s*$")
    if base then
        return (string.gsub(base, "%s+$", "")), ("Rank " .. rnum)
    end
    return (string.gsub(spellSpec, "%s+$", "")), nil
end

-- =====================
-- Spell Readiness (1.12-safe, rank-aware)
-- =====================
-- Accepts: "Name" or "Name(Rank X)". If a rank is specified, require that exact rank.
-- Returns: ready:boolean, start:number, duration:number
local function IsSpellReady(spellSpec)
    local base, reqRank = SplitNameAndRank(spellSpec)
    for i = 1, 300 do
        local name, rank = GetSpellName(i, BOOKTYPE_SPELL)
        if not name then break end
        if name == base and (not reqRank or (rank and rank == reqRank)) then
            local start, duration, enabled = GetSpellCooldown(i, BOOKTYPE_SPELL)
            if not start or not duration then return false end
            if enabled == 0 then return false end
            if start == 0 or duration == 0 then return true, 0, 0 end
            local remaining = (start + duration) - GetTime()
            return remaining <= 0, start, duration
        end
    end
    return false
end

-- =====================
-- Helpers
-- =====================
-- Returns bag, slot or nil
local function HasItemInBags(itemName)
    -- 1) Try cached slot first
    local ref = NameIndex[itemName]
    if ref then
        local current = GetContainerItemLink(ref.bag, ref.slot)
        if current and string_find(current, itemName, 1, true) then
            return ref.bag, ref.slot
        end
        -- It moved; rebuild and try again
        BuildBagIndex()
        ref = NameIndex[itemName]
        if ref then
            local verify = GetContainerItemLink(ref.bag, ref.slot)
            if verify and string_find(verify, itemName, 1, true) then
                return ref.bag, ref.slot
            end
        end
        return nil
    end
    -- 2) Slow path (first time seeing this name in-session)
    --    We keep it for resiliency; BuildBagIndex will capture it for next time.
    for bag = 0, 4 do
        local slots = GetContainerNumSlots(bag)
        if slots and slots > 0 then
            for slot = 1, slots do
                local link = GetContainerItemLink(bag, slot)
                if link and string.find(link, itemName, 1, true) then
                    -- Update cache so future lookups are O(1)
                    NameIndex[itemName] = { bag = bag, slot = slot, link = link }
                    local id = ItemIDFromLink(link)
                    if id then IdIndex[id] = { bag = bag, slot = slot, link = link } end
                    return bag, slot
                end
            end
        end
    end
    return nil
end

-- Core equip with throttle policy
local function EquipIdolForSpell(spellName, itemName)
    -- Already equipped?
    local equipped = GetInventoryItemLink("player", 18)
    if equipped and string_find(equipped, itemName, 1, true) then
        lastEquippedIdol = itemName
        return false
    end
    -- Applying throttle 
    local now = GetTime()
    if (now - lastSwapTime) < SWAP_DELAY then
        return false
    end
    local bag, slot = HasItemInBags(itemName)
    if bag and slot then
        UseContainerItem(bag, slot)
        lastEquippedIdol = itemName
        lastSwapTime = now
        -- Reduce spam if desired by commenting this out
        DEFAULT_CHAT_FRAME:AddMessage("|cFFAAAAFF[IdolSwap]: Equipped|r " .. itemName .. " |cFF888888(" .. spellName .. ")|r")
        return true
    end
    return false
end

local function ResolveIdolForSpell(spellName)
    local idol = IdolMap[spellName]
    if not idol then
        return nil
    end
    return idol
end

-- =====================
-- Hook CastSpellByName
-- =====================
local Original_CastSpellByName = CastSpellByName
function CastSpellByName(spellName, bookType)
    if IdolSwapEnabled then
        
        local base = SplitNameAndRank(spellName)
        -- message(spellName)
        local idol = ResolveIdolForSpell(base)
        -- message(idol)
        if idol and IsSpellReady(spellName) then  -- rank-aware readiness
            EquipIdolForSpell(base, idol)
        end
    end
    return Original_CastSpellByName(spellName, bookType)
end

-- =====================
-- Slash Command
-- =====================
SLASH_LIBRAMSWAP1 = "/idolswap"
SlashCmdList["LIBRAMSWAP"] = function()
    IdolSwapEnabled = not IdolSwapEnabled
    if IdolSwapEnabled then
        DEFAULT_CHAT_FRAME:AddMessage("IdolSwap ENABLED", 0, 1, 0)
    else
        DEFAULT_CHAT_FRAME:AddMessage("IdolSwap DISABLED", 1, 0, 0)
    end
end