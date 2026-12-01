--[[
mobparser -- reclassify.lua  (2026-11-25)

One-shot repair for rows already in db\events.jsonl (and, since 2026-11-30,
every party save in db\saves\), run with `/mobparser reclassify`.
(2026-11-30) Also zeroes `damage` on outcomes whose number was never damage
(Warcry's status ID, Despoil's item ID, Harvest's MP, ...) -- see NOT_DAMAGE. Every UNKNOWN / UNKNOWN_ADD_EFFECT row keeps the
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

-- (2026-11-30) Outcomes whose `damage` was never damage -- a status ID, item
-- ID, MP, TP, gil, roll value ... -- and the field that number belongs in.
-- Built from the same tables classify.lua uses for new captures, so old rows
-- end up exactly like new ones. Rows don't keep `raw` for known outcomes, so
-- this goes by outcome name alone.
local NOT_DAMAGE = {};
for _, t in ipairs({ classify.JA_PARAM_FIELD_BY_OUTCOME,
                     classify.MAGIC_PARAM_FIELD_BY_OUTCOME,
                     classify.WS_PARAM_FIELD_BY_OUTCOME }) do
    if type(t) == 'table' then
        for o, f in pairs(t) do NOT_DAMAGE[o] = f; end
    end
end
for _, o in ipairs({ 'MAGIC_STATUS_LANDED', 'MAGIC_BURST_STATUS_LANDED', 'MAGIC_REMOVE_EFFECT',
                     'MAGIC_ERASE', 'WS_STATUS_LANDED', 'WS_STATUS_REMOVED', 'ADD_EFFECT_STATUS' }) do
    NOT_DAMAGE[o] = NOT_DAMAGE[o] or 'statusId';
end
NOT_DAMAGE.ADD_EFFECT_TREASURE_HUNTER = NOT_DAMAGE.ADD_EFFECT_TREASURE_HUNTER or 'thLevel';
for _, o in ipairs({ 'MAGIC_ABSORB_STAT', 'MAGIC_VANISHES', 'MAGIC_FAILED_PARALYZED',
                     'MAGIC_FAILED_TOO_FAR', 'MAGIC_FAILED_INTIMIDATED', 'MAGIC_SHADOW_ABSORB',
                     'ADD_EFFECT_MP_DRAIN', 'ADD_EFFECT_MP_HEAL', 'ADD_EFFECT_TP_DRAIN',
                     'ADD_EFFECT_SELFBUFF', 'ADD_EFFECT_DISPEL', 'ADD_EFFECT_WARP',
                     'ADD_EFFECT_STATUS_SPIKES' }) do
    NOT_DAMAGE[o] = NOT_DAMAGE[o] or 'effectParam';
end
reclassify.NOT_DAMAGE = NOT_DAMAGE; -- offline tests

-- Returns true if the row was changed.
local function fixNotDamage(ev)
    local f = NOT_DAMAGE[ev.outcome];
    if f == nil or type(ev.damage) ~= 'number' or ev.damage == 0 then return false; end
    if ev[f] == nil then ev[f] = ev.damage; end
    ev.damage = 0;
    if f == 'statusId' and ev.statusName == nil then ev.statusName = statusName(ev.statusId); end
    return true;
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
        -- (2026-11-30) or a non-damage outcome still carrying damage
        local o = line:match('"outcome":"([%w_]+)"');
        if o == nil or NOT_DAMAGE[o] == nil or line:find('"damage":0[,}]') then
            return nil;
        end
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
    if fixNotDamage(ev) then changed = true; end -- (2026-11-30)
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

-- ---------------------------------------------------------------------------
-- Party saves (2026-11-30). The same transform over every db\saves\ file in
-- the index, one file at a time, a time slice per frame. A changed file is
-- swapped in and its original kept as <file>.pre-fix-<date>.bak; an
-- unchanged file is left alone (its temp copy is deleted).
-- Local files only -- nothing is sent to the server.
-- ---------------------------------------------------------------------------
local function freeName(base)
    local path, i = base .. '.bak', 1;
    while true do
        local f = io.open(path, 'rb');
        if f == nil then return path; end
        f:close();
        i = i + 1;
        path = base .. '-' .. i .. '.bak';
    end
end

reclassify.saves = nil; -- running job, or nil

-- dir ends in a separator; files = array of save file names.
function reclassify.beginSaves(dir, files)
    if reclassify.saves ~= nil then return false, 'already running'; end
    if type(dir) ~= 'string' or type(files) ~= 'table' then return false, 'no party saves'; end
    reclassify.saves = { dir = dir, files = files, i = 0, cur = nil, stamp = os.date('%Y%m%d-%H%M%S'),
                         filesChanged = 0, rows = 0, failed = 0, errors = 0, lastError = nil };
    return true;
end

local function closeCur(J, keep)
    local C = J.cur;
    J.cur = nil;
    if C.inF ~= nil then C.inF:close(); end
    if C.out ~= nil then
        if #C.buf > 0 then C.out:write(table.concat(C.buf, '\n')); C.out:write('\n'); end
        C.out:close();
    end
    if not keep or C.changed == 0 then
        os.remove(C.tmp);
        return;
    end
    local bak = freeName(C.path .. '.pre-fix-' .. J.stamp);
    local okB, errB = os.rename(C.path, bak);
    if not okB then
        os.remove(C.tmp);
        J.errors = J.errors + 1;
        J.lastError = C.file .. ': could not back up (' .. tostring(errB) .. ')';
        return;
    end
    local okR, errR = os.rename(C.tmp, C.path);
    if not okR then
        os.rename(bak, C.path); -- put the original back
        os.remove(C.tmp);
        J.errors = J.errors + 1;
        J.lastError = C.file .. ': could not swap (' .. tostring(errR) .. ')';
        return;
    end
    J.filesChanged = J.filesChanged + 1;
    J.rows = J.rows + C.changed;
end

-- Returns true when every file is done (then reclassify.saves is the summary
-- in reclassify.savesResult and the job is cleared).
function reclassify.savesStep(budget)
    local J = reclassify.saves;
    if J == nil then return true; end
    local deadline = os.clock() + (budget or 0.003);
    local n = 0;
    while true do
        if J.cur == nil then
            J.i = J.i + 1;
            local file = J.files[J.i];
            if file == nil then
                reclassify.saves = nil;
                reclassify.savesResult = J;
                return true;
            end
            local path = J.dir .. file;
            local inF = io.open(path, 'rb');
            local out = (inF ~= nil) and io.open(path .. '.tmp', 'wb') or nil;
            if inF == nil or out == nil then
                if inF ~= nil then inF:close(); end
                J.errors = J.errors + 1;
                J.lastError = file .. ': could not open';
            else
                J.cur = { file = file, path = path, tmp = path .. '.tmp', inF = inF, out = out,
                          buf = {}, changed = 0 };
            end
        else
            local C = J.cur;
            local line = C.inF:read('*l');
            if line == nil then
                closeCur(J, true);
            else
                line = line:gsub('\r$', '');
                local okT, newLine = pcall(reclassify.transform, line);
                if not okT then
                    J.failed = J.failed + 1;
                elseif newLine ~= nil then
                    line = newLine;
                    C.changed = C.changed + 1;
                end
                C.buf[#C.buf + 1] = line;
                if #C.buf >= 2000 then
                    C.out:write(table.concat(C.buf, '\n'));
                    C.out:write('\n');
                    C.buf = {};
                end
            end
        end
        n = n + 1;
        if n % 32 == 0 and os.clock() >= deadline then return false; end
    end
end

-- Stop a running saves job now (addon unload): the file in progress is left
-- untouched, its temp copy removed.
function reclassify.abortSaves()
    local J = reclassify.saves;
    if J == nil then return; end
    if J.cur ~= nil then closeCur(J, false); end
    reclassify.saves = nil;
end

function reclassify.savesSummary(J)
    if J == nil then return 'party saves: nothing done'; end
    local s = string.format('party saves: fixed %d row(s) in %d of %d file(s)',
        J.rows, J.filesChanged, #J.files);
    if J.failed > 0 then s = s .. string.format(', %d line(s) could not be read (kept)', J.failed); end
    if J.errors > 0 then s = s .. string.format(', %d file error(s), last: %s', J.errors, tostring(J.lastError)); end
    return s .. '. Originals kept as *.pre-fix-' .. J.stamp .. '.bak';
end

return reclassify;
