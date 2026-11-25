--[[
mobparser -- alltime_db.lua

All-time event database (2026-10-30; rebuilt 2026-10-30 night after the
afternoon files were lost -- same on-disk format, so the existing
db\events.jsonl / db\gear.jsonl keep working).

- Every event export_log.record() stores is also appended to
  <addon>\db\events.jsonl (JSON Lines, one event per line). Its
  gearStateId is the DATABASE's permanent gear id, not the session's.
- Gear compositions go to db\gear.jsonl, one per line:
  {"id":N,"gear":{slot:name},"ids":{weapon slot:itemId}}
- Clear data, /mobparser wipe, reload and game exit all leave this data.
  (2026-11-07) It is deleted only from the GUI's Manage data window:
  deleteRanges() rewrites events.jsonl without the events whose
  timestamp falls in the chosen ranges (sliced across frames, written to
  events.jsonl.tmp, then swapped in); deleteAll() empties it. gear.jsonl
  is never touched (a small lookup table; unused entries are harmless).
  Permanent, no undo.
- Writes are buffered and flushed every FLUSH_SECONDS (tick() from
  d3d_present) and on unload. A crash loses at most ~2 s. A line cut
  short by a crash is skipped on load, and a newline is written before
  the next append so later lines stay intact.
- gear.jsonl is read at init (small) so ids continue after the highest
  one on disk. events.jsonl is read only on the first loadAll() (the
  GUI's All time button); after that new events are added live.

Not SQLite: no SQLite binding is confirmed in this Ashita install.
Read-only with respect to the game: touches local files only.
]]

local json_encode = require('json_encode');
local json_decode = require('json_decode');

local alltime_db = {};

local FLUSH_SECONDS = 2;
-- (2026-10-30, perf) Unwritten event lines kept while writes are failing.
local MAX_PENDING = 20000;
-- (2026-10-30, perf) All time loads in slices across frames: at most this
-- many seconds of decoding per frame, so the game never stalls on it.
local LOAD_BUDGET_SECONDS = 0.004;
local SLOT_ORDER = {
    'Main', 'Sub', 'Range', 'Ammo', 'Head', 'Neck', 'Ear1', 'Ear2',
    'Body', 'Hands', 'Ring1', 'Ring2', 'Back', 'Waist', 'Legs', 'Feet',
};
local WEAPON_SLOTS = { 'Main', 'Sub', 'Range', 'Ammo' };

local db = {
    dir = nil, eventsPath = nil, gearPath = nil,
    ready = false,
    gearById = {},        -- dbId -> entry {id=, Main=name, ...}
    idsById = {},         -- dbId -> {Main=itemId, ...}
    idBySig = {},         -- signature -> dbId
    maxGearId = 0,
    pendingEvents = {},   -- encoded lines not yet written
    pendingGear = {},
    eventsNeedNl = false, gearNeedNl = false,
    loaded = false,       -- events.jsonl read into `events`
    events = {},
    version = 0,          -- bumped when `events` changes
    writtenThisSession = 0,
    badLines = 0,
    lastError = nil,
    lastFlush = nil,
    loading = nil,        -- (2026-10-30) in-progress sliced load, see beginLoad
    dropped = 0,          -- (2026-10-30) pending lines dropped by MAX_PENDING
    job = nil,            -- (2026-11-07) running scan / delete, see startJob
    days = nil,           -- (2026-11-07) day key -> {key,count,first,last}; nil = never scanned
    daysVersion = 0,
    lastJob = nil,        -- {kind, ok, removed, kept, message}
};

local function clock() return os.clock(); end

local function setError(msg)
    db.lastError = tostring(msg);
end

local function signature(entry)
    local parts = {};
    for _, slot in ipairs(SLOT_ORDER) do
        table.insert(parts, slot .. '=' .. tostring(entry[slot] or ''));
    end
    return table.concat(parts, '|');
end

-- true if a non-empty file does not end in '\n' (crash-truncated line)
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

local function readGearFile()
    local f = io.open(db.gearPath, 'r');
    if f == nil then return; end
    for line in f:lines() do
        if line:match('%S') then
            local ok, rec = pcall(json_decode.decode, line);
            if ok and type(rec) == 'table' and type(rec.id) == 'number' then
                local entry = { id = rec.id };
                if type(rec.gear) == 'table' then
                    for slot, name in pairs(rec.gear) do entry[slot] = name; end
                end
                local ids = {};
                if type(rec.ids) == 'table' then
                    for slot, v in pairs(rec.ids) do ids[slot] = v; end
                end
                db.gearById[rec.id] = entry;
                db.idsById[rec.id] = ids;
                db.idBySig[signature(entry)] = rec.id;
                if rec.id > db.maxGearId then db.maxGearId = rec.id; end
            else
                db.badLines = db.badLines + 1;
            end
        end
    end
    f:close();
end

-- dir: absolute folder path ending in a separator, e.g. addon.path .. 'db\\'
function alltime_db.init(dir)
    db.dir = dir;
    db.eventsPath = dir .. 'events.jsonl';
    db.gearPath = dir .. 'gear.jsonl';
    if ashita ~= nil and ashita.fs ~= nil and ashita.fs.create_directory ~= nil then
        local ok, err = pcall(ashita.fs.create_directory, dir);
        if not ok then setError('create_directory: ' .. tostring(err)); end
    end
    local ok, err = pcall(readGearFile);
    if not ok then setError('reading gear.jsonl: ' .. tostring(err)); end
    db.eventsNeedNl = needsLeadingNewline(db.eventsPath);
    db.gearNeedNl = needsLeadingNewline(db.gearPath);
    db.ready = true;
    db.lastFlush = clock();
end

-- Permanent database gear id for a session gear entry (creates one if new).
local function dbGearId(entry, weaponIds)
    local e = { };
    if entry ~= nil then
        for _, slot in ipairs(SLOT_ORDER) do
            if entry[slot] ~= nil then e[slot] = entry[slot]; end
        end
    end
    local sig = signature(e);
    local id = db.idBySig[sig];
    if id ~= nil then
        -- fill in weapon ids an older line didn't have
        local ids = db.idsById[id];
        if weaponIds ~= nil and ids ~= nil then
            for _, slot in ipairs(WEAPON_SLOTS) do
                if ids[slot] == nil and weaponIds[slot] ~= nil then ids[slot] = weaponIds[slot]; end
            end
        end
        return id;
    end
    db.maxGearId = db.maxGearId + 1;
    id = db.maxGearId;
    e.id = id;
    local ids = {};
    if weaponIds ~= nil then
        for _, slot in ipairs(WEAPON_SLOTS) do ids[slot] = weaponIds[slot]; end
    end
    db.gearById[id] = e;
    db.idsById[id] = ids;
    db.idBySig[sig] = id;

    local gear = {};
    local anyGear, anyIds = false, false;
    for _, slot in ipairs(SLOT_ORDER) do
        if e[slot] ~= nil then gear[slot] = e[slot]; anyGear = true; end
    end
    for _ in pairs(ids) do anyIds = true; break; end
    table.insert(db.pendingGear, json_encode.encode({
        id = id,
        gear = anyGear and gear or json_encode.EMPTY_ARRAY,
        ids = anyIds and ids or json_encode.EMPTY_ARRAY,
    }));
    return id;
end

-- Called from export_log.record (pcall-wrapped there).
function alltime_db.record(event, gearEntry, weaponIds)
    if not db.ready then return; end
    local copy = {};
    for k, v in pairs(event) do copy[k] = v; end
    copy.gearStateId = dbGearId(gearEntry, weaponIds);
    table.insert(db.pendingEvents, json_encode.encode(copy));
    db.writtenThisSession = db.writtenThisSession + 1;
    -- (2026-11-07) keep the Manage data day list current
    if db.days ~= nil and type(copy.timestamp) == 'number' then
        local k = os.date('%Y-%m-%d', copy.timestamp);
        local d = db.days[k];
        if d == nil then
            d = { key = k, count = 0, first = copy.timestamp, last = copy.timestamp };
            db.days[k] = d;
        end
        d.count = d.count + 1;
        if copy.timestamp < d.first then d.first = copy.timestamp; end
        if copy.timestamp > d.last then d.last = copy.timestamp; end
        db.daysVersion = db.daysVersion + 1;
    end
    if db.loaded then
        table.insert(db.events, copy);
        db.version = db.version + 1;
    elseif db.loading ~= nil then
        -- (2026-10-30) recorded while All time is still loading: the load
        -- reads a snapshot taken before this event was written, so hold it
        -- and append it when the load finishes.
        table.insert(db.loading.backlog, copy);
    end
    -- (2026-10-30) Pending cap: if writes keep failing (disk full, file
    -- locked), drop the OLDEST unwritten lines past the cap instead of
    -- growing memory forever. Counted, shown in /mobparser status.
    -- Trims to 90% of the cap in one go so this runs rarely, not per event.
    if #db.pendingEvents > MAX_PENDING then
        local over = #db.pendingEvents - math.floor(MAX_PENDING * 0.9);
        local kept = {};
        for i = over + 1, #db.pendingEvents do kept[#kept + 1] = db.pendingEvents[i]; end
        db.pendingEvents = kept;
        db.dropped = db.dropped + over;
    end
end

local function appendLines(path, lines, needNl)
    local f, err = io.open(path, 'ab');
    if f == nil then return false, err; end
    if needNl then f:write('\n'); end
    f:write(table.concat(lines, '\n'));
    f:write('\n');
    f:close();
    return true;
end

-- Writes everything pending. Gear first, so an event never references a
-- gear id that isn't on disk yet.
function alltime_db.flush()
    if not db.ready then return; end
    -- (2026-11-07) events.jsonl is being rewritten: hold new lines in
    -- pending until the new file is in place (else they'd be lost).
    if db.job ~= nil and db.job.out ~= nil then return; end
    if #db.pendingGear > 0 then
        local ok, err = appendLines(db.gearPath, db.pendingGear, db.gearNeedNl);
        if ok then
            db.pendingGear = {};
            db.gearNeedNl = false;
        else
            setError('writing gear.jsonl: ' .. tostring(err));
            -- (2026-10-30) BUGFIX: lastFlush was not updated on this path,
            -- so a failing write was retried (file reopened) EVERY frame.
            -- Now waits FLUSH_SECONDS like any other flush.
            db.lastFlush = clock();
            return; -- keep events pending too, retry next tick
        end
    end
    if #db.pendingEvents > 0 then
        local ok, err = appendLines(db.eventsPath, db.pendingEvents, db.eventsNeedNl);
        if ok then
            db.pendingEvents = {};
            db.eventsNeedNl = false;
        else
            setError('writing events.jsonl: ' .. tostring(err));
        end
    end
    db.lastFlush = clock();
end

-- ---------------------------------------------------------------------------
-- Sliced All time load (2026-10-30, perf). The old loadAll() decoded the
-- whole events.jsonl in ONE frame -- measured 135 ms for 7,756 events on a
-- fast PC with LuaJIT, several times that on a weak one, and the file only
-- grows. Now: beginLoad() flushes, reads the file's bytes once (fast -- the
-- slow part is JSON decoding, not disk), then loadStep() decodes lines for
-- at most LOAD_BUDGET_SECONDS per frame (called from tick()). Events
-- recorded mid-load are held in a backlog and appended at the end, so
-- nothing is missed or counted twice.
-- ---------------------------------------------------------------------------
function alltime_db.beginLoad()
    if not db.ready then return false, 'database not initialised'; end
    if db.loaded then return true, 'already loaded'; end
    if db.loading ~= nil then return true, 'loading'; end
    if db.job ~= nil then return false, 'busy -- wait for the scan/delete in Manage data to finish'; end
    alltime_db.flush();
    local content = '';
    local f = io.open(db.eventsPath, 'rb');
    if f ~= nil then
        content = f:read('*a') or '';
        f:close();
    end
    db.loading = { content = content, pos = 1, events = {}, backlog = {} };
    return true, 'loading';
end

-- Decodes lines for up to `budget` seconds (default LOAD_BUDGET_SECONDS).
-- Returns true when the load has finished.
function alltime_db.loadStep(budget)
    local L = db.loading;
    if L == nil then return db.loaded; end
    local deadline = clock() + (budget or LOAD_BUDGET_SECONDS);
    local content, len = L.content, #L.content;
    local n = 0;
    while L.pos <= len do
        local nl = content:find('\n', L.pos, true);
        local line;
        if nl == nil then
            line = content:sub(L.pos); L.pos = len + 1;
        else
            line = content:sub(L.pos, nl - 1); L.pos = nl + 1;
        end
        if line:find('%S') then
            line = line:gsub('\r$', '');
            local ok, ev = pcall(json_decode.decode, line);
            if ok and type(ev) == 'table' then
                L.events[#L.events + 1] = ev;
            else
                db.badLines = db.badLines + 1;
            end
        end
        n = n + 1;
        -- check the clock every 32 lines, not every line
        if n % 32 == 0 and clock() >= deadline then return false; end
    end
    for _, ev in ipairs(L.backlog) do L.events[#L.events + 1] = ev; end
    db.events = L.events;
    db.loading = nil;
    db.loaded = true;
    db.version = db.version + 1;
    return true;
end

function alltime_db.isLoading() return db.loading ~= nil; end

-- 0..1 while loading, nil otherwise.
function alltime_db.loadProgress()
    local L = db.loading;
    if L == nil then return nil; end
    if #L.content == 0 then return 1; end
    return (L.pos - 1) / #L.content;
end

-- Call every frame; flushes at most every FLUSH_SECONDS, and advances a
-- sliced All time load.
function alltime_db.tick()
    if not db.ready then return; end
    if db.job ~= nil then
        alltime_db.jobStep(LOAD_BUDGET_SECONDS);
        return; -- one slice per frame; flushing waits for the job
    end
    if db.loading ~= nil then alltime_db.loadStep(); end
    if #db.pendingEvents == 0 and #db.pendingGear == 0 then return; end
    if db.lastFlush ~= nil and (clock() - db.lastFlush) < FLUSH_SECONDS then return; end
    alltime_db.flush();
end

-- Blocking load (offline tests / anything that needs it now). The GUI uses
-- beginLoad() + tick() instead. Returns ok, message.
function alltime_db.loadAll()
    local ok, msg = alltime_db.beginLoad();
    if not ok then return false, msg; end
    alltime_db.loadStep(math.huge);
    return true, string.format('loaded %d event(s)', #db.events);
end

function alltime_db.isLoaded() return db.loaded; end

-- Live reference -- DO NOT MUTATE.
function alltime_db.events() return db.events; end

function alltime_db.version() return db.version; end

-- entry ({id, Main=name, ...}), weaponIds ({Main=itemId, ...}) or nil
function alltime_db.gearState(id)
    if id == nil then return nil, nil; end
    return db.gearById[id], db.idsById[id];
end

function alltime_db.status()
    local gearCount = 0;
    for _ in pairs(db.gearById) do gearCount = gearCount + 1; end
    return {
        loaded = db.loaded,
        events = db.loaded and #db.events or nil,
        writtenThisSession = db.writtenThisSession,
        gearStates = gearCount,
        pending = #db.pendingEvents + #db.pendingGear,
        badLines = db.badLines,
        dir = db.dir,
        lastError = db.lastError,
        dropped = db.dropped,
        loading = db.loading ~= nil,
    };
end

-- ---------------------------------------------------------------------------
-- Scan / delete (2026-11-07, Brad's request: delete All time events by day
-- or by a From/To range from the GUI). One pass over events.jsonl, a slice
-- per frame (same budget as the All time load):
--   scan   -- counts events per local calendar day (the Manage data list)
--   delete -- the same, but writes every line NOT in the ranges to
--             events.jsonl.tmp, then removes events.jsonl and renames the
--             tmp file over it (os.rename can't replace on Windows, hence
--             remove first). If the rename fails the kept events are left
--             in events.jsonl.tmp and the error says so.
-- The timestamp is pulled out with a string match, not a full JSON
-- decode, so the pass is quick; a line with no readable timestamp (e.g.
-- one cut short by a crash) is always kept. Flushing pauses while a
-- job runs (new events wait in pending) and an All time load in
-- progress is stopped by a delete, since it was reading the old file.
-- ---------------------------------------------------------------------------
local WRITE_CHUNK = 512;

local function lineTimestamp(line)
    local t = line:match('"timestamp":%s*(%-?%d+)');
    if t ~= nil then return tonumber(t); end
    local ok, ev = pcall(json_decode.decode, line);
    if ok and type(ev) == 'table' and type(ev.timestamp) == 'number' then return ev.timestamp; end
    return nil;
end

local function inRanges(ts, ranges)
    if ts == nil or ranges == nil then return false; end
    for _, r in ipairs(ranges) do
        if ts >= r[1] and ts <= r[2] then return true; end
    end
    return false;
end

local function noteDay(days, ts)
    local k = os.date('%Y-%m-%d', ts);
    local d = days[k];
    if d == nil then
        d = { key = k, count = 0, first = ts, last = ts };
        days[k] = d;
    end
    d.count = d.count + 1;
    if ts < d.first then d.first = ts; end
    if ts > d.last then d.last = ts; end
end

-- ranges: nil = scan only; else { {fromTs, toTs}, ... } (inclusive)
local function startJob(ranges)
    if not db.ready then return false, 'database not initialised'; end
    if db.job ~= nil then return false, 'busy -- a scan or delete is already running'; end
    alltime_db.flush();
    if ranges ~= nil and (#db.pendingEvents > 0 or #db.pendingGear > 0) then
        return false, 'could not write pending events first: ' .. tostring(db.lastError);
    end
    local content = '';
    local f = io.open(db.eventsPath, 'rb');
    if f ~= nil then
        content = f:read('*a') or '';
        f:close();
    end
    local job = { kind = ranges and 'delete' or 'scan', content = content, pos = 1,
                  ranges = ranges, days = {}, removed = 0, kept = 0,
                  buf = {}, out = nil, tmpPath = db.eventsPath .. '.tmp' };
    if ranges ~= nil then
        local out, err = io.open(job.tmpPath, 'wb');
        if out == nil then
            return false, 'could not open ' .. job.tmpPath .. ': ' .. tostring(err);
        end
        job.out = out;
        db.loading = nil; -- was reading the old file
    end
    db.job = job;
    return true, job.kind == 'scan' and 'scanning' or 'deleting';
end

local function finishJob(J)
    local ok, msg = true, nil;
    if J.out ~= nil then
        if #J.buf > 0 then J.out:write(table.concat(J.buf, '\n')); J.out:write('\n'); end
        J.out:close();
        J.out = nil;
        os.remove(db.eventsPath);
        local rnOk, rnErr = os.rename(J.tmpPath, db.eventsPath);
        if not rnOk then
            ok = false;
            msg = 'could not replace events.jsonl (' .. tostring(rnErr) ..
                  ') -- the kept events are in ' .. J.tmpPath;
            setError(msg);
        else
            db.eventsNeedNl = false;
            -- events recorded while the delete ran
            local pend = {};
            for _, line in ipairs(db.pendingEvents) do
                local ts = lineTimestamp(line);
                if inRanges(ts, J.ranges) then
                    J.removed = J.removed + 1;
                else
                    pend[#pend + 1] = line;
                    if ts ~= nil then noteDay(J.days, ts); end
                end
            end
            db.pendingEvents = pend;
            -- the loaded All time view
            if db.loaded then
                local keep = {};
                for _, ev in ipairs(db.events) do
                    if not inRanges(ev.timestamp, J.ranges) then keep[#keep + 1] = ev; end
                end
                db.events = keep;
                db.version = db.version + 1;
            end
            msg = string.format('deleted %d event(s) from the all-time database, %d kept',
                J.removed, J.kept + #pend);
        end
    else
        -- scan: add events not yet flushed
        for _, line in ipairs(db.pendingEvents) do
            local ts = lineTimestamp(line);
            if ts ~= nil then noteDay(J.days, ts); end
        end
        msg = string.format('scanned %d event(s)', J.kept + #db.pendingEvents);
    end
    if ok then
        db.days = J.days;
        db.daysVersion = db.daysVersion + 1;
    end
    db.lastJob = { kind = J.kind, ok = ok, removed = J.removed, kept = J.kept, message = msg };
    db.job = nil;
    db.lastFlush = clock();
end

-- Returns true when no job is left.
-- (2026-11-25) Rewrite job: streams events.jsonl line by line through
-- J.transform(line) -> new line, or nil to keep the line as is. Streams
-- instead of reading the whole file (the delete job's way) because the
-- file is ~200 MB and the game client is 32-bit. The original is kept as
-- J.backupPath; the rewritten copy is built in events.jsonl.tmp.
local function finishRewrite(J)
    if #J.buf > 0 then J.out:write(table.concat(J.buf, '\n')); J.out:write('\n'); end
    J.out:close(); J.out = nil;
    J.inF:close(); J.inF = nil;
    local ok, msg = true, nil;
    local bOk, bErr = os.rename(db.eventsPath, J.backupPath);
    if not bOk then
        ok = false;
        msg = 'could not back up events.jsonl (' .. tostring(bErr) ..
              ') -- nothing changed; the rewritten copy is in ' .. J.tmpPath;
    else
        local rOk, rErr = os.rename(J.tmpPath, db.eventsPath);
        if not rOk then
            os.rename(J.backupPath, db.eventsPath); -- put the original back
            ok = false;
            msg = 'could not swap in the rewritten file (' .. tostring(rErr) ..
                  ') -- original restored; the rewritten copy is in ' .. J.tmpPath;
        end
    end
    if ok then
        db.eventsNeedNl = false;
        for _, line in ipairs(db.pendingEvents) do
            local ts = lineTimestamp(line);
            if ts ~= nil then noteDay(J.days, ts); end
        end
        db.days = J.days;
        db.daysVersion = db.daysVersion + 1;
        if db.loaded then -- in-memory copy is the old version; reload on next All time
            db.loaded = false;
            db.events = {};
            db.version = db.version + 1;
        end
        msg = string.format('reclassified %d of %d event(s)%s. Backup: %s',
            J.changed, J.kept,
            J.failed > 0 and string.format(' (%d line(s) could not be read, kept as is)', J.failed) or '',
            J.backupPath);
    else
        setError(msg);
    end
    db.lastJob = { kind = 'rewrite', ok = ok, removed = 0, kept = J.kept, changed = J.changed, message = msg };
    db.job = nil;
    db.lastFlush = clock();
end

local function rewriteStep(J, budget)
    local deadline = clock() + (budget or LOAD_BUDGET_SECONDS);
    local n = 0;
    while true do
        local line = J.inF:read('*l');
        if line == nil then break; end
        line = line:gsub('\r$', '');
        if line:find('%S') then
            local okT, newLine = pcall(J.transform, line);
            if not okT then
                J.failed = J.failed + 1;
            elseif newLine ~= nil then
                line = newLine;
                J.changed = J.changed + 1;
            end
            J.kept = J.kept + 1;
            local ts = lineTimestamp(line);
            if ts ~= nil then noteDay(J.days, ts); end
            J.buf[#J.buf + 1] = line;
            if #J.buf >= WRITE_CHUNK then
                J.out:write(table.concat(J.buf, '\n'));
                J.out:write('\n');
                J.buf = {};
            end
        end
        n = n + 1;
        if n % 32 == 0 and clock() >= deadline then return false; end
    end
    finishRewrite(J);
    return true;
end

function alltime_db.beginRewrite(transform, backupPath)
    if not db.ready then return false, 'database not initialised'; end
    if db.job ~= nil then return false, 'busy -- a scan or delete is already running'; end
    if db.loading ~= nil then return false, 'busy -- All time is still loading, try again in a moment'; end
    if type(transform) ~= 'function' or type(backupPath) ~= 'string' then return false, 'bad arguments'; end
    alltime_db.flush();
    if #db.pendingEvents > 0 or #db.pendingGear > 0 then
        return false, 'could not write pending events first: ' .. tostring(db.lastError);
    end
    local inF, err = io.open(db.eventsPath, 'rb');
    if inF == nil then return false, 'could not open events.jsonl: ' .. tostring(err); end
    local size = inF:seek('end') or 0;
    inF:seek('set', 0);
    local tmpPath = db.eventsPath .. '.tmp';
    local out, err2 = io.open(tmpPath, 'wb');
    if out == nil then
        inF:close();
        return false, 'could not open ' .. tmpPath .. ': ' .. tostring(err2);
    end
    db.job = { kind = 'rewrite', inF = inF, size = size, out = out, buf = {},
               transform = transform, changed = 0, kept = 0, failed = 0, removed = 0,
               days = {}, tmpPath = tmpPath, backupPath = backupPath };
    return true, 'reclassifying';
end

function alltime_db.eventsPath() return db.eventsPath; end

function alltime_db.jobStep(budget)
    local J = db.job;
    if J == nil then return true; end
    if J.kind == 'rewrite' then return rewriteStep(J, budget); end
    local deadline = clock() + (budget or LOAD_BUDGET_SECONDS);
    local content, len = J.content, #J.content;
    local n = 0;
    while J.pos <= len do
        local nl = content:find('\n', J.pos, true);
        local line;
        if nl == nil then line = content:sub(J.pos); J.pos = len + 1;
        else line = content:sub(J.pos, nl - 1); J.pos = nl + 1; end
        if line:find('%S') then
            line = line:gsub('\r$', '');
            local ts = lineTimestamp(line);
            if J.ranges ~= nil and inRanges(ts, J.ranges) then
                J.removed = J.removed + 1;
            else
                J.kept = J.kept + 1;
                if ts ~= nil then noteDay(J.days, ts); end
                if J.out ~= nil then
                    J.buf[#J.buf + 1] = line;
                    if #J.buf >= WRITE_CHUNK then
                        J.out:write(table.concat(J.buf, '\n'));
                        J.out:write('\n');
                        J.buf = {};
                    end
                end
            end
        end
        n = n + 1;
        if n % 32 == 0 and clock() >= deadline then return false; end
    end
    finishJob(J);
    return true;
end

function alltime_db.beginScan() return startJob(nil); end

-- ranges: { {fromTs, toTs}, ... } inclusive, os.time() seconds
function alltime_db.deleteRanges(ranges)
    if type(ranges) ~= 'table' or #ranges == 0 then return false, 'nothing selected'; end
    return startJob(ranges);
end

function alltime_db.deleteAll()
    if not db.ready then return false, 'database not initialised'; end
    if db.job ~= nil then return false, 'busy -- a scan or delete is already running'; end
    alltime_db.flush(); -- gear first, so gear.jsonl stays complete
    local f, err = io.open(db.eventsPath, 'wb');
    if f == nil then return false, 'could not empty events.jsonl: ' .. tostring(err); end
    f:close();
    db.pendingEvents = {};
    db.eventsNeedNl = false;
    db.loading = nil;
    if db.loaded then db.events = {}; db.version = db.version + 1; end
    db.days = {};
    db.daysVersion = db.daysVersion + 1;
    db.lastJob = { kind = 'delete', ok = true, message = 'deleted every event in the all-time database' };
    return true, db.lastJob.message;
end

-- Finishes a running scan/delete now (unload).
function alltime_db.finishJob()
    if db.job ~= nil then alltime_db.jobStep(math.huge); end
end

-- nil, or kind ('scan'|'delete'), progress 0..1
function alltime_db.jobStatus()
    local J = db.job;
    if J == nil then return nil, nil; end
    if J.kind == 'rewrite' then -- (2026-11-25) streamed, progress by file position
        if J.size == 0 or J.inF == nil then return J.kind, 1; end
        return J.kind, (J.inF:seek('cur') or 0) / J.size;
    end
    if #J.content == 0 then return J.kind, 1; end
    return J.kind, (J.pos - 1) / #J.content;
end

-- Days, NEWEST FIRST (new array each call -- cache by daysVersion()); nil
-- if never scanned.
function alltime_db.days()
    if db.days == nil then return nil; end
    local out = {};
    for _, d in pairs(db.days) do out[#out + 1] = d; end
    table.sort(out, function(a, b) return a.key > b.key; end);
    return out;
end
function alltime_db.daysVersion() return db.daysVersion; end
function alltime_db.getLastJob() return db.lastJob; end

-- Offline tests only.
function alltime_db._reset()
    db.ready = false; db.gearById = {}; db.idsById = {}; db.idBySig = {}; db.maxGearId = 0;
    db.pendingEvents = {}; db.pendingGear = {}; db.loaded = false; db.events = {};
    db.version = 0; db.writtenThisSession = 0; db.badLines = 0; db.lastError = nil;
    db.loading = nil; db.dropped = 0;
    db.job = nil; db.days = nil; db.daysVersion = 0; db.lastJob = nil;
end

return alltime_db;
