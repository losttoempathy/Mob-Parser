--[[
mobparser -- self_buffs.lua  (2026-12-05)

Tags YOUR rows (your own actions, and mob actions on you) with the food
and combat buffs you had up at that moment, so job > mob numbers can be
split by them and the combat-sim export carries them. Read-only: reads
your status icons (GetStatusIcons) and your own item use from client memory / packets
mobparser already parses. Sends nothing to the server.

Two fields are added to a row, and only when there is something to say:
  food  = 'Sole Sushi'        the food item, or 'Food' when the name isn't
                              known (eaten before mobparser was loaded and
                              no remembered name)
  buffs = 'Berserk,Haste'     the buffs from the tag list that were up,
                              in TAG LIST order (so the same set always
                              gives the same string -- safe to group by)

## Food name
The Food status icon (status 251 -- confirmed in the 2026-11-25 audit,
Snatch Morsel) does not say which food. The name is caught when you use
an item: a category-5 action by you, cmd_arg = item id (Lift's item_use
rows: 4181 Instant Warp, 28540 Warp Ring ...). An item only counts as
your food if the Food status was NOT up just before you used it and IS
up within PENDING_SECONDS after -- so a warp scroll or a ring can never
be taken for food. One chat line confirms each food caught.
The name is remembered in settings (lastFood) so it survives a reload;
it is dropped once the Food status has been gone for FOOD_GONE_SECONDS.

## Buff list
settings.data.buffTagList, a comma-separated list of status names,
matched case-insensitively against the client's own names
(buffs.names, via action_names.statusName). Edit with
/mobparser buffs add|remove <name>, or by hand in the settings file.
/mobparser buffs prints what you have up right now and which of it is
tagged -- use it to get the exact name of a custom AscensionXI buff.

## Unverified until seen in game
- GetStatusIcons() (statustimers' read) -- replaced GetBuffs(), which
  tagged nothing in game. /mobparser buffs prints the raw read.
- That the food status is set within PENDING_SECONDS of the item-use
  packet (should be the same moment).
]]

local self_buffs = {};

local FOOD_STATUS_ID     = 251;
local PENDING_SECONDS    = 10;   -- item use -> Food icon must appear within this
local PENDING_POLL       = 0.25; -- how often to look while an item use is pending
local IDLE_POLL          = 1.0;  -- how often to look otherwise (32 small reads)
local TAG_CACHE_SECONDS  = 0.25; -- rows in the same burst share one read
local FOOD_GONE_SECONDS  = 5;    -- food icon gone this long -> forget the name
local ZONE_GRACE_SECONDS = 20;   -- don't forget the food while zoning
local JUST_UP_SECONDS    = 2;    -- icon seen this recently still counts as "after" the item use

-- Default tag list: buffs that change hit rate, damage, swing speed or
-- damage taken. Names that the client doesn't use simply never match.
self_buffs.DEFAULT_LIST = table.concat({
    -- party / spells / songs / rolls
    'Haste', 'Protect', 'Shell', 'Phalanx', 'Stoneskin', 'Blink', 'Copy Image',
    'Regain', 'Minuet', 'Madrigal', 'March',
    "Fighter's Roll", 'Samurai Roll', 'Chaos Roll', "Hunter's Roll", "Rogue's Roll",
    'Enfire', 'Enblizzard', 'Enaero', 'Enstone', 'Enthunder', 'Enwater',
    -- WAR / MNK / SAM / DRG / THF / DNC / PLD / RDM / DRK
    'Berserk', 'Warcry', 'Aggressor', 'Defender', 'Retaliation', 'Mighty Strikes',
    'Focus', 'Dodge', 'Counterstance', 'Boost', 'Hundred Fists',
    'Hasso', 'Seigan', 'Third Eye', 'Sekkanoki', 'Meikyo Shisui',
    'Ancient Circle',
    'Sneak Attack', 'Trick Attack',
    'Saber Dance', 'Fan Dance', 'Building Flourish', 'Haste Samba', 'Drain Samba', 'Aspir Samba',
    'Sentinel', 'Rampart',
    'Last Resort', 'Souleater',
    -- AscensionXI custom (only match if the client has a name for them)
    'Resonance', 'Transference', 'Perfect Execution', "Duelist's Focus", 'Palisade',
}, ',');

local settings = nil;     -- mobparser_settings, set by init
local printLine = print;  -- replaced by init with a chat-formatted printer

local S = {
    enabled = true,
    want = {},            -- lowercased name -> position in the list
    wantOrder = {},       -- original-case names in list order
    foodUp = false,       -- Food icon up at the last read
    foodUpSince = nil,    -- os.clock() when it was first seen up
    foodName = nil,       -- known food name (nil = unknown / no food)
    foodGoneSince = nil,  -- os.clock() when the icon was first seen missing
    zoneGraceUntil = 0,
    pending = nil,        -- { itemId, at, foodWasUp }
    lastPoll = -1e9,
    cacheAt = -1e9, cacheFood = nil, cacheBuffs = nil,
    readFailed = false,
};

local function clock() return os.clock(); end

local function trim(s) return (s:gsub('^%s+', ''):gsub('%s+$', '')); end

local function parseList(str)
    S.want, S.wantOrder = {}, {};
    if type(str) ~= 'string' then return; end
    for part in str:gmatch('[^,]+') do
        local name = trim(part);
        local key = name:lower();
        if name ~= '' and S.want[key] == nil then
            S.wantOrder[#S.wantOrder + 1] = name;
            S.want[key] = #S.wantOrder;
        end
    end
end

local function saveList()
    if settings == nil then return; end
    settings.data.buffTagList = table.concat(S.wantOrder, ',');
    pcall(settings.save);
end

-- Your status icon ids, or nil when they can't be read (not logged in,
-- zoning, API missing).
-- (2026-12-05 fix) Was Player:GetBuffs() with a type(res) == 'table'
-- check -- nothing was ever tagged in game (3,719 of Lift's rows, 06:00 to
-- 12:39). Now the same read statustimers uses (party.lua
-- get_player_status / is_player_valid): GetStatusIcons(), indexed
-- [j + 1] for j = 0..31 with no type check (works for a table or a
-- userdata array), 255 / <= 0 = empty slot.
S.lastRead = 'not read yet';
local function readBuffIds()
    local ok, res, why = pcall(function()
        local mm = AshitaCore:GetMemoryManager();
        if mm:GetParty():GetMemberServerId(0) == 0 then return nil, 'not logged in'; end
        local player = mm:GetPlayer();
        if player == nil then return nil, 'no player'; end
        if player:GetIsZoning() ~= 0 then return nil, 'zoning'; end
        local icons = player:GetStatusIcons();
        if icons == nil then return nil, 'GetStatusIcons returned nil'; end
        local ids = {};
        for j = 0, 31 do
            local v = icons[j + 1];
            if type(v) == 'number' and v > 0 and v ~= 255 then ids[#ids + 1] = v; end
        end
        return ids, string.format('GetStatusIcons (%s), %d icon(s)', type(icons), #ids);
    end);
    if not ok then
        S.lastRead = 'error: ' .. tostring(res);
        if not S.readFailed then
            S.readFailed = true;
            printLine('buff tagging: could not read your buffs (' .. tostring(res) .. ') -- rows will not be tagged.');
        end
        return nil;
    end
    S.lastRead = why or 'ok';
    return res;
end

local function statusName(id)
    local ok, action_names = pcall(require, 'action_names');
    if not ok then return nil; end
    local ok2, n = pcall(action_names.statusName, id);
    if ok2 then return n; end
    return nil;
end

local function itemName(itemId)
    local ok, name = pcall(function()
        local item = AshitaCore:GetResourceManager():GetItemById(itemId);
        local n = item and item.Name and (item.Name[1] or item.Name[3]);
        if type(n) == 'string' and n ~= '' then return n; end
        return nil;
    end);
    if ok then return name; end
    return nil;
end

local function setFoodName(name)
    S.foodName = name;
    if settings ~= nil and settings.data.lastFood ~= (name or '') then
        settings.data.lastFood = name or '';
        pcall(settings.save);
    end
end

-- One read of your buffs: updates food state, returns ids (or nil).
local function poll()
    local now = clock();
    S.lastPoll = now;
    local ids = readBuffIds();
    if ids == nil then return nil; end
    local foodUp = false;
    for _, id in ipairs(ids) do
        if id == FOOD_STATUS_ID then foodUp = true; break; end
    end

    -- a pending item use becomes the food when the icon appears after it
    local p = S.pending;
    if p ~= nil then
        if foodUp and not p.foodWasUp then
            local name = itemName(p.itemId);
            if name ~= nil then
                setFoodName(name);
                printLine('food: ' .. name .. ' (rows you make are tagged with it until it wears off).');
            end
            S.pending = nil;
        elseif (now - p.at) > PENDING_SECONDS then
            S.pending = nil; -- not food (scroll, ring, medicine ...)
        end
    end

    if foodUp then
        if not S.foodUp then S.foodUpSince = now; end
        S.foodGoneSince = nil;
    elseif S.foodName ~= nil and now >= S.zoneGraceUntil then
        S.foodGoneSince = S.foodGoneSince or now;
        if (now - S.foodGoneSince) >= FOOD_GONE_SECONDS then
            setFoodName(nil);
            S.foodGoneSince = nil;
        end
    end
    S.foodUp = foodUp;
    return ids;
end

-- ---------------------------------------------------------------------------
-- Public
-- ---------------------------------------------------------------------------

---@param mobparserSettings table  mobparser_settings (already loaded)
---@param printer function|nil     prints one chat line
function self_buffs.init(mobparserSettings, printer)
    settings = mobparserSettings;
    if printer ~= nil then printLine = printer; end
    local d = settings.data;
    if type(d.buffTagList) ~= 'string' or d.buffTagList == '' then
        d.buffTagList = self_buffs.DEFAULT_LIST;
    end
    S.enabled = d.buffTagging ~= false;
    -- (2026-12-05) when tagging started on this install: the GUI's food/buff
    -- filters leave out older rows (they were never tagged).
    if type(d.buffTagSince) ~= 'number' then
        d.buffTagSince = os.time();
        pcall(settings.save);
    end
    parseList(d.buffTagList);
    -- remembered food: kept only if the Food icon is still up (checked by
    -- poll -- the grace window covers a reload during a zone)
    if type(d.lastFood) == 'string' and d.lastFood ~= '' then
        S.foodName = d.lastFood;
        S.zoneGraceUntil = clock() + ZONE_GRACE_SECONDS;
    end
end

function self_buffs.isEnabled() return S.enabled; end

function self_buffs.setEnabled(on)
    S.enabled = on and true or false;
    if settings ~= nil then
        settings.data.buffTagging = S.enabled;
        pcall(settings.save);
    end
end

-- Called by combat_router for a category-5 (item) action whose actor is you.
function self_buffs.onItemUse(itemId)
    if type(itemId) ~= 'number' or itemId <= 0 then return; end
    -- "was food up just before?" -- a fresh read now could already show the
    -- new icon, so use the last read (at most IDLE_POLL old). An icon that
    -- appeared in the last JUST_UP_SECONDS counts as not up yet (the status
    -- update can reach the client a frame before the item-use packet).
    local now = clock();
    local wasUp = S.foodUp and S.foodUpSince ~= nil and (now - S.foodUpSince) > JUST_UP_SECONDS;
    S.pending = { itemId = itemId, at = now, foodWasUp = wasUp };
end

function self_buffs.onZone()
    S.zoneGraceUntil = clock() + ZONE_GRACE_SECONDS;
    S.foodGoneSince = nil;
    S.cacheAt = -1e9;
end

-- Per frame (cheap: returns at once between polls).
function self_buffs.tick()
    local every = (S.pending ~= nil) and PENDING_POLL or IDLE_POLL;
    if (clock() - S.lastPoll) >= every then poll(); end
end

-- food, buffs for a row of yours (either may be nil). Read at most once
-- per TAG_CACHE_SECONDS.
function self_buffs.tags()
    if not S.enabled then return nil, nil; end
    local now = clock();
    if (now - S.cacheAt) < TAG_CACHE_SECONDS then return S.cacheFood, S.cacheBuffs; end
    S.cacheAt = now;
    local ids = poll();
    if ids == nil then
        S.cacheFood, S.cacheBuffs = nil, nil;
        return nil, nil;
    end
    local food = S.foodUp and (S.foodName or 'Food') or nil;
    local hits = {};
    for _, id in ipairs(ids) do
        if id ~= FOOD_STATUS_ID then
            local n = statusName(id);
            local pos = n and S.want[n:lower()];
            if pos ~= nil then hits[pos] = S.wantOrder[pos]; end
        end
    end
    local parts = {};
    for i = 1, #S.wantOrder do
        if hits[i] ~= nil then parts[#parts + 1] = hits[i]; end
    end
    S.cacheFood = food;
    S.cacheBuffs = (#parts > 0) and table.concat(parts, ',') or nil;
    return S.cacheFood, S.cacheBuffs;
end

-- /mobparser buffs: lines describing what is up now and the tag list.
function self_buffs.describe()
    local out = {};
    local ids = poll();
    out[#out + 1] = 'buff tagging: ' .. (S.enabled and 'ON' or 'OFF') ..
        '. Food: ' .. (S.foodUp and (S.foodName or 'Food (name not known)') or 'none') .. '.';
    if ids == nil then
        out[#out + 1] = 'could not read your buffs right now (' .. tostring(S.lastRead) .. ').';
    else
        local tagged, other = {}, {};
        for _, id in ipairs(ids) do
            if id ~= FOOD_STATUS_ID then
                local n = statusName(id) or ('#' .. id);
                if S.want[n:lower()] ~= nil then tagged[#tagged + 1] = n;
                else other[#other + 1] = n .. ' (' .. id .. ')'; end
            end
        end
        out[#out + 1] = 'read: ' .. tostring(S.lastRead);
        out[#out + 1] = 'up now, tagged: ' .. ((#tagged > 0) and table.concat(tagged, ', ') or 'none');
        out[#out + 1] = 'up now, not tagged: ' .. ((#other > 0) and table.concat(other, ', ') or 'none');
    end
    out[#out + 1] = string.format('tag list (%d): %s', #S.wantOrder, table.concat(S.wantOrder, ', '));
    return out;
end

function self_buffs.addName(name)
    name = trim(name or '');
    if name == '' then return false, 'usage: /mobparser buffs add <status name>'; end
    if S.want[name:lower()] ~= nil then return false, '"' .. name .. '" is already in the tag list.'; end
    S.wantOrder[#S.wantOrder + 1] = name;
    S.want[name:lower()] = #S.wantOrder;
    saveList();
    S.cacheAt = -1e9;
    return true, 'added "' .. name .. '" to the buff tag list.';
end

function self_buffs.removeName(name)
    name = trim(name or '');
    local key = name:lower();
    if S.want[key] == nil then return false, '"' .. name .. '" is not in the tag list.'; end
    local kept = {};
    for _, n in ipairs(S.wantOrder) do if n:lower() ~= key then kept[#kept + 1] = n; end end
    S.wantOrder = kept;
    S.want = {};
    for i, n in ipairs(kept) do S.want[n:lower()] = i; end
    saveList();
    S.cacheAt = -1e9;
    return true, 'removed "' .. name .. '" from the buff tag list.';
end

function self_buffs.resetList()
    parseList(self_buffs.DEFAULT_LIST);
    saveList();
    S.cacheAt = -1e9;
    return true, 'buff tag list reset to the default.';
end

self_buffs._state = S; -- offline tests only

return self_buffs;
