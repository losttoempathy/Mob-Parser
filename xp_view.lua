--[[
mobparser -- xp_view.lua  (2026-11-26)

The XP view inside the full window (the "XP" button next to Group by).
Draws xp_log's rows grouped job > mob for the source picked at the top of
the window: Session, or All time (db\xp.jsonl, read on first use). Party
saves don't hold XP. Display only -- reads local data, sends nothing.
]]

local imgui = require('imgui');
local xp_log = require('xp_log');

local xp_view = {};

local TABLE_FLAGS = bit.bor(ImGuiTableFlags_Resizable, ImGuiTableFlags_RowBg, ImGuiTableFlags_Borders);
local MIN_RATE_SECONDS = 60; -- XP/hr shown once the first kill is this old

local cache = { rows = nil, version = nil, agg = nil };

local function commas(n)
    local s = tostring(math.floor(n + 0.5));
    local neg = s:sub(1, 1) == '-';
    if neg then s = s:sub(2); end
    s = s:reverse():gsub('(%d%d%d)', '%1,'):reverse():gsub('^,', '');
    return (neg and '-' or '') .. s;
end

local function perKill(total, kills)
    if kills == nil or kills == 0 then return nil; end
    return string.format('%.1f', total / kills);
end

local function nz(v) if v == nil or v == 0 then return nil; end return commas(v); end

local COLS = {
    { 'Mob',        function (l) return l.name; end },
    { 'Kills',      function (l) return nz(l.kills); end },
    { 'XP',         function (l) return nz(l.xp); end },
    { 'XP/kill',    function (l) return perKill(l.xp, l.xpKills); end },
    { 'LP',         function (l) return nz(l.lp); end },
    { 'LP/kill',    function (l) return perKill(l.lp, l.lpKills); end },
    { 'Best chain', function (l) return nz(l.bestChain); end },
};

local function drawTable(id, lines)
    if imgui.BeginTable(id, #COLS, TABLE_FLAGS) then
        local ok, err = pcall(function ()
            for _, col in ipairs(COLS) do imgui.TableSetupColumn(col[1]); end
            imgui.TableHeadersRow();
            for _, l in ipairs(lines) do
                imgui.TableNextRow();
                for i, col in ipairs(COLS) do
                    imgui.TableNextColumn();
                    local v = col[2](l);
                    if i == 1 then imgui.Text(tostring(v));
                    elseif v == nil then imgui.TextDisabled('--');
                    else imgui.Text(v); end
                end
            end
        end);
        imgui.EndTable();
        if not ok then imgui.TextDisabled('table error: ' .. tostring(err)); end
    end
end

local function summaryText(t, isSession)
    local parts = { string.format('Kills %s', commas(t.kills)) };
    if t.xp > 0 or t.lp == 0 then
        table.insert(parts, string.format('XP %s (%s/kill)', commas(t.xp), perKill(t.xp, t.xpKills) or '0'));
    end
    if t.lp > 0 then
        table.insert(parts, string.format('LP %s (%s/kill)', commas(t.lp), perKill(t.lp, t.lpKills) or '0'));
    end
    if isSession and t.first ~= nil then
        local secs = os.time() - t.first;
        if secs >= MIN_RATE_SECONDS then
            local hrs = secs / 3600;
            if t.xp > 0 then table.insert(parts, 'XP/hr ' .. commas(t.xp / hrs)); end
            if t.lp > 0 then table.insert(parts, 'LP/hr ' .. commas(t.lp / hrs)); end
        end
    end
    if t.bestChain > 0 then table.insert(parts, 'Best chain ' .. t.bestChain); end
    return table.concat(parts, '   |   ');
end

-- source: 'session', 'alltime' or 'save' (the full window's state.source).
function xp_view.draw(source)
    if source == 'save' then
        imgui.TextDisabled('Party saves don\'t hold XP -- pick Session or All time.');
        return;
    end
    local rows, version;
    local isSession = source ~= 'alltime';
    if isSession then
        rows, version = xp_log.session();
    else
        rows, version = xp_log.allTime();
        if rows == nil then
            local ok, msg = xp_log.beginLoad();
            if not ok then imgui.TextDisabled('All time XP unavailable: ' .. tostring(msg)); return; end
            imgui.TextDisabled('Loading all time XP...');
            return;
        end
    end

    if cache.rows ~= rows or cache.version ~= version then
        cache.rows = rows; cache.version = version;
        cache.agg = xp_log.aggregate(rows);
    end
    local agg = cache.agg;

    imgui.Text((isSession and 'Session' or 'All time') .. ':  ' .. summaryText(agg.totals, isSession));
    if #agg.jobs == 0 then
        imgui.Separator();
        imgui.TextDisabled('No XP yet -- kill something that gives experience.');
        return;
    end

    for _, j in ipairs(agg.jobs) do
        local lv = '';
        if j.lvMin ~= nil then
            lv = (j.lvMin == j.lvMax) and (' Lv' .. j.lvMin) or string.format(' Lv%d-%d', j.lvMin, j.lvMax);
        end
        local t = j.totals;
        local label = string.format('%s%s  --  %s kill(s), %s XP%s###mobparser_xp_job_%s',
            j.key, lv, commas(t.kills), commas(t.xp),
            t.lp > 0 and (', ' .. commas(t.lp) .. ' LP') or '', j.key);
        local okH, open = pcall(imgui.CollapsingHeader, label, ImGuiTreeNodeFlags_DefaultOpen or 0);
        if not okH then
            imgui.Separator();
            imgui.Text((label:gsub('###.*$', '')));
            open = true;
        end
        if open then drawTable('mobparser.xp.' .. j.key, j.mobs); end
    end
end

return xp_view;
