--[[
mobparser -- reclassify.lua  (2026-11-25)

One-shot repair for rows already in db\events.jsonl, run with
`/mobparser reclassify`. Every UNKNOWN / UNKNOWN_ADD_EFFECT row keeps the
message fields it was classified from in `raw`, so it can be replayed
through the CURRENT classify.lua. Rows the current rules still don't know
are left exactly as they are. Also trims the NUL byte that used to end
monster TP move names ("Feather Tickle\0").

transform(line) returns the new JSON line, or nil when the row is
unchanged (alltime_db.beginRewrite keeps nil rows byte-for-byte).
Local files only -- nothing is sent to the server.
]]

local classify    = require('classify');
local json_encode = require('json_encode');
local json_decode = require('json_decode');
local okNames, action_names = pcall(require, 'action_names');
if not okNames then action_names = nil; end

local reclassify = {};

-- Same classifier per exported type as combat_router's
-- CLASSIFY_FN_BY_CATEGORY (pet_melee rides category 1 = melee).
local FN_BY_TYPE = {
    melee           = { offense = classify.offense,             defense = classify.defense },
    pet_melee       = { offense = classify.offense,             defense = classify.defense },
    weaponskill     = { offense = classify.weaponskillOffense,  defense = classify.weaponskillDefense },
    job_ability     = { offense = classify.jobAbilityOffense,   defense = classify.jobAbilityDefense },
    ranged          = { offense = classify.rangedOffense,       defense = classify.rangedDefense },
    pet_tp_move     = { offense = classify.petTpMoveOffense,    defense = classify.petTpMoveDefense },
    magic           = { offense = classify.magicOffense,        defense = classify.magicDefense },
    monster_tp_move = { offense = classify.monsterTpMoveOffense, defense = classify.monsterTpMoveDefense },
    item_use        = { offense = classify.itemUseOffense,      defense = classify.itemUseDefense },
};

-- Same list as combat_router.LIFTED_FIELDS.
local LIFTED = { 'statusId', 'thLevel', 'itemId', 'effectLevel', 'effectParam',
                 'counterDamage', 'stat', 'shot' };

local function statusName(id)
    if action_names == nil or id == nil then return nil; end
    local ok, n = pcall(action_names.statusName, id);
    if ok then return n; end
    return nil;
end

local function lift(ev, extra)
    if extra == nil then return; end
    for _, k in ipairs(LIFTED) do
        if extra[k] ~= nil then ev[k] = extra[k]; end
    end
    if ev.statusId ~= nil then ev.statusName = statusName(ev.statusId); end
end

-- Main (non-proc) row. Returns true if changed.
local function redoMain(ev)
    local fns = FN_BY_TYPE[ev.type];
    local r = ev.raw;
    if fns == nil or type(r) ~= 'table' then return false; end
    local fn = (ev.side == 'defense') and fns.defense or fns.offense;
    local result = {
        message = r.message, reaction = r.reaction, animation = r.animation, param = r.param,
        has_spike_effect = r.hasSpike, spike_effect_message = r.spikeMessage,
        has_add_effect = r.hasAddEffect, add_effect_message = r.addEffectMessage,
        -- spike_effect_param was never kept in raw, so a counter replayed
        -- here has no counterDamage (new captures do).
    };
    local outcome, damage, extra = fn(result);
    if outcome == nil or outcome == classify.OUTCOME.UNKNOWN then return false; end
    ev.outcome = outcome;
    ev.damage = damage or 0;
    ev.raw = nil;
    lift(ev, extra);
    -- same re-typing as combat_router: a JA_* outcome on a WS packet is a JA
    if ev.type == 'weaponskill' and outcome:sub(1, 3) == 'JA_' then
        ev.type = 'job_ability';
    end
    if ev.shot ~= nil then ev.actionName = nil; end -- see combat_router (2026-11-25)
    return true;
end

-- Add-effect row (proc riding on another action). Returns true if changed.
local function redoAddEffect(ev)
    local r = ev.raw;
    if type(r) ~= 'table' then return false; end
    local result = {
        has_add_effect = true,
        add_effect_message = r.message,
        add_effect_animation = r.animation,
        add_effect_param = ev.damage or 0, -- UNKNOWN_ADD_EFFECT exported the param as damage
        message = r.baseMessage,
    };
    local outcome, damage, raw = classify.addEffect(result);
    if outcome == nil or outcome == classify.OUTCOME.UNKNOWN_ADD_EFFECT then return false; end
    if outcome == classify.OUTCOME.SKILLCHAIN then
        -- reshape to combat_router's skillchain row
        local sc = {
            type = 'skillchain',
            timestamp = ev.timestamp,
            finisherActorId = ev.actorId,
            finisherName = ev.actorName,
            finisherJob = ev.actorJob,
            finisherTargetId = ev.targetId,
            finisherEntityName = ev.actorEntityName,
            finisherIsPet = ev.actorIsPet,
            finisherOwnerName = ev.actorOwnerName,
            finisherOwnerJob = ev.actorOwnerJob,
            targetName = ev.targetName,
            property = raw and raw.property or nil,
            actionId = ev.actionId,
            actionName = ev.actionName,
            outcome = outcome,
            damage = damage or 0,
            gearStateId = ev.gearStateId,
            hitIndex = ev.hitIndex,
            hitCount = ev.hitCount,
            raw = raw,
        };
        for k in pairs(ev) do ev[k] = nil; end
        for k, v in pairs(sc) do ev[k] = v; end
        return true;
    end
    ev.outcome = outcome;
    ev.damage = damage or 0;
    ev.raw = nil;
    lift(ev, raw);
    return true;
end

function reclassify.transform(line)
    -- cheap pre-check: most lines need nothing
    if not (line:find('"UNKNOWN', 1, true) or line:find('\\u0000', 1, true)) then
        return nil;
    end
    local ev = json_decode.decode(line);
    if type(ev) ~= 'table' then return nil; end
    local changed = false;
    if type(ev.actionName) == 'string' and ev.actionName:find('%z') then
        local n = ev.actionName:match('^[^%z]*');
        ev.actionName = (n ~= '') and n or nil;
        changed = true;
    end
    if ev.outcome == classify.OUTCOME.UNKNOWN then
        if redoMain(ev) then changed = true; end
    elseif ev.outcome == classify.OUTCOME.UNKNOWN_ADD_EFFECT then
        if redoAddEffect(ev) then changed = true; end
    end
    if not changed then return nil; end
    return json_encode.encode(ev);
end

-- Backup name that doesn't exist yet (os.rename won't overwrite on Windows).
function reclassify.backupPath(eventsPath)
    local base = eventsPath .. '.pre-reclassify-' .. os.date('%Y%m%d-%H%M%S');
    local path, i = base .. '.bak', 1;
    while true do
        local f = io.open(path, 'rb');
        if f == nil then return path; end
        f:close();
        i = i + 1;
        path = base .. '-' .. i .. '.bak';
    end
end

return reclassify;
