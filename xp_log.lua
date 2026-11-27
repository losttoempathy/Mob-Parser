--[[
mobparser -- xp_log.lua  (2026-11-26)

Experience and Limit Points per kill, for the running session and all time.

Source: incoming packet 0x02D (the "gains N experience points" message the
client already receives). Read-only -- nothing is sent to the server.
Layout (0-based offsets), as read by the Metrics addon (ashita\packets.lua,
Ashita.Packets.EXP) and the Points addon (points.lua, 0x02D handler), which
agree:
  0x04 u32 player server id      0x08 u32 target (the mob) server id
  0x0C u16 player index          0x0E u16 target index
  0x10 u32 amount                0x14 u32 chain number
  0x18 u16 message id            (Points masks it with % 1024)
Message ids (Metrics modules\exp\messages.lua; Points):
  8 = EXP, 253 = EXP chain, 371 = Limit Points, 372 = Limit Points chain.
  105 = EXP per Points only (Metrics doesn't list it) -- counted as EXP.
  Capacity / Exemplar (718/735/809/810) don't exist on a 75-era server and
  are ignored.
Only packets addressed to you (player id == your server id) count. One XP
message = one kill. XP that has no mob (target 0 or yourself) is still
counted in the totals, under "(no mob)".

Storage: db\xp.jsonl, one JSON object per line, separate from events.jsonl
so the combat tables, the reclassify job and the simulator export never see
these rows. Writes are buffered and flushed every FLUSH_SECONDS and on
unload, same as alltime_db. All time is read on first use, a slice per frame.

Row: { t, kind = 'xp'|'lp', amount, chain, msg, mobId, mob,
       job, jobLv, sub, subLv, zone, zoneName }
  job / sub are job ids (same numbering as actorJob on combat events).
]]

local json_encode = require('json_encode');
local json_decode = require('json_decode');

local xp_log = {};

local FLUSH_SECONDS = 2;
local MAX_PENDING = 5000;
local SESSION_CAP = 20000;
local LOAD_BUDGET_SECONDS = 0.004;

xp_log.KIND_BY_MSG = { [8] = 'xp', [105] = 'xp', [253] = 'xp', [371] = 'lp', [372] = 'lp' };
xp_log.CHAIN_MSG   = { [253] = true, [372] = true };

xp_log.JOB_ABBR = {
    [1] = 'WAR', [2] = 'MNK', [3] = 'WHM', [4] = 'BLM', [5] = 'RDM', [6] = 'THF',
    [7] = 'PLD', [8] = 'DRK', [9] = 'BST', [10] = 'BRD', [11] = 'RNG', [12] = 'SAM',
    [13] = 'NIN', [14] = 'DRG', [15] = 'SMN', [16] = 'BLU', [17] = 'COR', [18] = 'PUP',
    [19] = 'DNC', [20] = 'SCH', [21] = 'GEO', [22] = 'RUN',
};

local st = {
    path = nil, ready = false, needNl = false,
    pending = {}, lastFlush = nil, lastError = nil, dropped = 0,
    session = {}, sessionStart = os.time(), sessionVersion = 0,
    all = nil, allVersion = 0, loading = nil, badLines = 0,
    nameOf = nil, -- function(serverId) -> name, injected by mobparser.lua
};

local function setError(msg) st.lastError = tostring(msg); end

-- Little-endian reads, 0-based offset (string.byte is 1-based).
local function u16(s, off)
    local a, b = s:byte(off + 1, off + 2);
    if b == nil then return nil; end
    return a + b * 256;
end
local function u32(s, off)
    local a, b, c, d = s:byte(off + 1, off + 4);
    if d == nil then return nil; end
    return a + b * 256 + c * 65536 + d * 16777216;
end

-- Pure: raw 0x02D bytes -> fields, or nil if it isn't an EXP/LP message.
function xp_log.parse(data)
    if type(data) ~= 'string' or #data < 0x1A then return nil; end
    local msg = u16(data, 0x18) % 1024;
    local kind = xp_log.KIND_BY_MSG[msg];
    if kind == nil then return nil; end
    return {
        player = u32(data, 0x04), target = u32(data, 0x08),
        targetIndex = u16(data, 0x0E),
        amount = u32(data, 0x10), chain = xp_log.CHAIN_MSG[msg] and u32(data, 0x14) or 0,
        msg = msg, kind = kind,
    };
end

local function needsLeadingNewline(path)
    local f = io.open(path, 'rb');
    if f == nil then return false; end
    local size = f:seek('end');
    if size == nil or size == 0 then f:close(); return false; end
    f:seek('set', size - 1);
    local last = f:read(1);
    f:close();
    return last ~= '\n';
end

-- dir ends in a separator (addon.path .. 'db\\'); nameOf resolves a mob's name.
function xp_log.init(dir, nameOf)
    st.path = dir .. 'xp.jsonl';
    st.nameOf = nameOf;
    if ashita ~= nil and ashita.fs ~= nil and ashita.fs.create_directory ~= nil then
        pcall(ashita.fs.create_directory, dir);
    end
    st.needNl = needsLeadingNewline(st.path);
    st.ready = true;
end

-- ---------------------------------------------------------------------------
-- Ashita glue: who you are right now (local client memory only).
-- ---------------------------------------------------------------------------
local function myServerId()
    local party = AshitaCore:GetMemoryManager():GetParty();
    return party and party:GetMemberServerId(0) or nil;
end

local function playerContext(row)
    local ok = pcall(function ()
        local p = AshitaCore:GetMemoryManager():GetPlayer();
        row.job = p:GetMainJob(); row.jobLv = p:GetMainJobLevel();
        row.sub = p:GetSubJob();  row.subLv = p:GetSubJobLevel();
    end);
    if not ok then row.job = nil; end
    pcall(function ()
        local zone = AshitaCore:GetMemoryManager():GetParty():GetMemberZone(0);
        row.zone = zone;
        local name = AshitaCore:GetResourceManager():GetString('zones.names', zone);
        if type(name) == 'string' and name ~= '' then row.zoneName = name; end
    end);
end

local function addRow(row)
    table.insert(st.session, row);
    if #st.session > SESSION_CAP then table.remove(st.session, 1); end
    st.sessionVersion = st.sessionVersion + 1;
    if st.all ~= nil then
        table.insert(st.all, row);
        st.allVersion = st.allVersion + 1;
    elseif st.loading ~= nil then
        table.insert(st.loading.live, row); -- added when the load finishes
    end
    if st.ready then
        local ok, line = pcall(json_encode.encode, row);
        if ok then
            table.insert(st.pending, line);
            if #st.pending > MAX_PENDING then
                table.remove(st.pending, 1);
                st.dropped = st.dropped + 1;
            end
        else
            setError('encode: ' .. tostring(line));
        end
    end
end

-- Call for every incoming packet. Never blocks or edits it.
function xp_log.handlePacket(id, data)
    if id ~= 0x02D then return; end
    local p = xp_log.parse(data);
    if p == nil then return; end
    local me = myServerId();
    if me == nil or me == 0 or p.player ~= me then return; end
    local row = { t = os.time(), kind = p.kind, amount = p.amount, chain = p.chain, msg = p.msg };
    if p.target ~= nil and p.target ~= 0 and p.target ~= me then
        row.mobId = p.target;
        if st.nameOf ~= nil then
            local ok, name = pcall(st.nameOf, p.target);
            if ok and type(name) == 'string' and name ~= '' then row.mob = name; end
        end
    end
    playerContext(row);
    addRow(row);
end

-- ---------------------------------------------------------------------------
-- Writing / loading
-- ---------------------------------------------------------------------------
function xp_log.flush(force)
    if not st.ready or #st.pending == 0 then return; end
    if st.loading ~= nil and not force then return; end -- see loadSlice
    st.lastFlush = os.clock();
    local f, err = io.open(st.path, 'a');
    if f == nil then setError('open xp.jsonl: ' .. tostring(err)); return; end
    if st.needNl then f:write('\n'); end
    f:write(table.concat(st.pending, '\n'), '\n');
    f:close();
    st.pending = {};
    st.needNl = false;
end

local function loadSlice()
    local L = st.loading;
    local deadline = os.clock() + LOAD_BUDGET_SECONDS;
    while os.clock() < deadline do
        local line = L.f:read('*l');
        if line == nil then
            L.f:close();
            -- rows recorded while loading are held in pending (no flush
            -- while loading, so the file can't grow under the reader).
            for _, row in ipairs(L.live) do table.insert(L.rows, row); end
            st.all = L.rows;
            st.allVersion = st.allVersion + 1;
            st.loading = nil;
            return;
        end
        if line:match('%S') then
            local ok, rec = pcall(json_decode.decode, line);
            if ok and type(rec) == 'table' and type(rec.amount) == 'number' then
                table.insert(L.rows, rec);
            else
                st.badLines = st.badLines + 1;
            end
        end
    end
end

-- Starts reading xp.jsonl (once). Pending lines are flushed first so the
-- file holds everything recorded so far.
function xp_log.beginLoad()
    if st.all ~= nil or st.loading ~= nil then return true; end
    if not st.ready then return false, 'not initialised'; end
    xp_log.flush();
    local f = io.open(st.path, 'r');
    if f == nil then st.all = {}; st.allVersion = st.allVersion + 1; return true; end
    st.loading = { f = f, rows = {}, live = {} };
    return true;
end

function xp_log.tick()
    if st.loading ~= nil then
        local ok, err = pcall(loadSlice);
        if not ok then
            pcall(function () st.loading.f:close(); end);
            st.loading = nil;
            setError('loading xp.jsonl: ' .. tostring(err));
        end
    end
    if #st.pending > 0 and (st.lastFlush == nil or os.clock() - st.lastFlush >= FLUSH_SECONDS
            or os.clock() < st.lastFlush) then
        local ok, err = pcall(xp_log.flush);
        if not ok then setError(err); end
    end
end

-- Running session cleared (zone with Clear on zone, Clear data, wipe).
function xp_log.wipeSession()
    st.session = {};
    st.sessionStart = os.time();
    st.sessionVersion = st.sessionVersion + 1;
end

function xp_log.session() return st.session, st.sessionVersion, st.sessionStart; end
function xp_log.allTime() return st.all, st.allVersion; end
function xp_log.isLoading() return st.loading ~= nil; end

function xp_log.status()
    return { session = #st.session, pending = #st.pending, path = st.path,
             loaded = st.all ~= nil and #st.all or nil, badLines = st.badLines,
             dropped = st.dropped, lastError = st.lastError };
end

-- ---------------------------------------------------------------------------
-- Aggregation (pure): rows -> job > mob.
-- Returns { totals, jobs = { {key, label, lvMin, lvMax, totals, mobs = {...}} } }
-- totals/mob line: kills, xpKills, xp, lpKills, lp, bestChain, first, last
-- ---------------------------------------------------------------------------
local function newLine(name)
    return { name = name, kills = 0, xpKills = 0, xp = 0, lpKills = 0, lp = 0,
             bestChain = 0, first = nil, last = nil };
end

local function addTo(l, r)
    l.kills = l.kills + 1;
    if r.kind == 'lp' then
        l.lpKills = l.lpKills + 1; l.lp = l.lp + (r.amount or 0);
    else
        l.xpKills = l.xpKills + 1; l.xp = l.xp + (r.amount or 0);
    end
    if (r.chain or 0) > l.bestChain then l.bestChain = r.chain; end
    if r.t ~= nil then
        if l.first == nil or r.t < l.first then l.first = r.t; end
        if l.last == nil or r.t > l.last then l.last = r.t; end
    end
end

function xp_log.aggregate(rows)
    local out = { totals = newLine('Total'), jobs = {} };
    local jobMap = {};
    for _, r in ipairs(rows or {}) do
        local jobKey = r.job ~= nil and (xp_log.JOB_ABBR[r.job] or tostring(r.job)) or '?';
        local j = jobMap[jobKey];
        if j == nil then
            j = { key = jobKey, totals = newLine(jobKey), mobs = {}, mobMap = {} };
            jobMap[jobKey] = j;
            table.insert(out.jobs, j);
        end
        if r.jobLv ~= nil then
            if j.lvMin == nil or r.jobLv < j.lvMin then j.lvMin = r.jobLv; end
            if j.lvMax == nil or r.jobLv > j.lvMax then j.lvMax = r.jobLv; end
        end
        local mobKey = r.mob or '(no mob)';
        local m = j.mobMap[mobKey];
        if m == nil then
            m = newLine(mobKey);
            j.mobMap[mobKey] = m;
            table.insert(j.mobs, m);
        end
        addTo(m, r); addTo(j.totals, r); addTo(out.totals, r);
    end
    table.sort(out.jobs, function (a, b) return a.totals.last > b.totals.last; end);
    for _, j in ipairs(out.jobs) do
        table.sort(j.mobs, function (a, b)
            if a.xp + a.lp ~= b.xp + b.lp then return a.xp + a.lp > b.xp + b.lp; end
            return a.name < b.name;
        end);
        j.mobMap = nil;
    end
    return out;
end

-- Offline tests only.
xp_log._test = { st = st, addRow = addRow };

return xp_log;
