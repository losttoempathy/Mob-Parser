--[[
mobparser_mini.lua -- compact live DPS window.

Contributed by Daniel (2026-11-13), cleaned up and merged into the current
mobparser by the project. Shows the running session only: job, name, DPS
and share of the damage, highest damage first, with a bar per row.

Pure display layer -- T2 Information Display (ServerRules.txt): reads rows
mobparser_gui.lua already built from export_log.liveEvents(), sends nothing
to the server, never acts for the player.

  prepare(list, limit, tracked) -> rows, total
      list     rows from mobparser_gui's computeRows('actorName') (pets are
               already rolled into their owner's row there)
      limit    max rows to show (Settings > max players, capped at 6 by the
               caller since 2026-12-06 -- top 6 across party + alliance)
      tracked  false when damage or DPS tracking is turned off
      Mob rows and rows with no damage are dropped. Share is worked out
      from every remaining row BEFORE the limit cuts the list, so hiding
      a row never inflates the others.

  render(visible, getRows)
      visible  imgui out-param table { bool } (the window's close button)
      getRows  function returning prepare()'s rows; only called when the
               window is actually drawing, so a hidden or clipped window
               does no aggregation work.
]]

local imgui = require('imgui');

local mini = {};

local WIDTH = 330;         -- px, fixed; the height follows the row count
local NAME_X = 36;         -- px from the row's left edge
local PAD = 4;

-- Job colours: FFXIV-overlay-inspired where the job exists there, picked
-- to sit alongside them for the FFXI-only jobs. 0xRRGGBB.
local JOB_COLOURS = {
    WAR = 0xCF2621, MNK = 0xD69C00, WHM = 0xFFF0DC, BLM = 0xA579D6,
    RDM = 0xE87B7B, THF = 0x66C97A, PLD = 0xA8D2E6, DRK = 0xD126CC,
    BST = 0xB6A66A, BRD = 0x91BA5E, RNG = 0x58B8A9, SAM = 0xE46D04,
    NIN = 0xAF1964, DRG = 0x6C80E8, SMN = 0x2D9B78, BLU = 0x4B80C0,
    COR = 0xD4B06A, PUP = 0xC98B61, DNC = 0xE2B0AF, SCH = 0xC9A4E8,
    GEO = 0x90B8AC, RUN = 0xA0B9DE,
};
local UNKNOWN_COLOUR = 0xA0A0A0;

local function jobColour(job, alpha)
    local n = JOB_COLOURS[job] or UNKNOWN_COLOUR;
    return imgui.GetColorU32({
        math.floor(n / 65536) % 256 / 255,
        math.floor(n / 256) % 256 / 255,
        n % 256 / 255,
        alpha,
    });
end

function mini.prepare(list, limit, tracked)
    local rows, total = {}, 0;
    for _, r in ipairs(list) do
        local damage = math.max(0, tonumber(r.damage) or 0);
        if not r.isMob and damage > 0 then
            total = total + damage;
            rows[#rows + 1] = { name = r.name, job = r.job, damage = damage, dps = r.dps, tracked = tracked };
        end
    end
    table.sort(rows, function (a, b)
        if a.damage ~= b.damage then return a.damage > b.damage; end
        return tostring(a.name) .. tostring(a.job) < tostring(b.name) .. tostring(b.job);
    end);
    for i = #rows, (limit or #rows) + 1, -1 do rows[i] = nil; end
    for _, r in ipairs(rows) do r.share = (total > 0) and (r.damage / total) or 0; end
    return rows, total;
end

-- Shortens name with '...' until it fits in room px.
local function fitName(name, room)
    if imgui.CalcTextSize(name) <= room then return name; end
    while #name > 0 and imgui.CalcTextSize(name .. '...') > room do name = name:sub(1, -2); end
    return name .. '...';
end

local function drawRows(rows)
    if #rows == 0 then
        imgui.TextDisabled('Waiting for combat...');
        return;
    end
    local height = imgui.GetTextLineHeight() + PAD * 2;
    local dl = imgui.GetWindowDrawList();
    local white = imgui.GetColorU32({ 1, 1, 1, 1 });
    local rowBg = imgui.GetColorU32({ 0, 0, 0, 0.22 });
    for _, r in ipairs(rows) do
        local x, y = imgui.GetCursorScreenPos();
        dl:AddRectFilled({ x, y }, { x + WIDTH, y + height }, rowBg);
        if r.share > 0 then
            dl:AddRectFilled({ x, y }, { x + WIDTH * r.share, y + height }, jobColour(r.job, 0.48));
        end
        local job = r.job or '--';
        local right = r.tracked and string.format('%.1f DPS  %4.1f%%', r.dps or 0, r.share * 100) or '-- DPS  --%';
        local rightWidth = imgui.CalcTextSize(right);
        local name = fitName(tostring(r.name or '?'), WIDTH - rightWidth - NAME_X - PAD * 4);
        dl:AddText({ x + PAD, y + PAD }, jobColour(job, 1), job);
        dl:AddText({ x + NAME_X, y + PAD }, white, name);
        dl:AddText({ x + WIDTH - rightWidth - PAD, y + PAD }, white, right);
        imgui.Dummy({ WIDTH, height });
    end
end

function mini.render(visible, getRows)
    imgui.SetNextWindowPos({ 30, 300 }, ImGuiCond_FirstUseEver);
    imgui.PushStyleColor(ImGuiCol_WindowBg, { 0.04, 0.05, 0.07, 0.48 });
    imgui.PushStyleColor(ImGuiCol_TitleBg, { 0.04, 0.05, 0.07, 0.55 });
    imgui.PushStyleColor(ImGuiCol_TitleBgActive, { 0.09, 0.11, 0.15, 0.65 });
    local flags = bit.bor(ImGuiWindowFlags_AlwaysAutoResize, ImGuiWindowFlags_NoResize, ImGuiWindowFlags_NoCollapse);
    local began = imgui.Begin('DPS - Session###mobparser_mini', visible, flags);
    if began then
        -- Same as the main window: an error shows in the window instead of
        -- counting toward the addon's GUI error shutoff.
        local ok, err = pcall(function () drawRows(getRows()); end);
        if not ok then imgui.TextDisabled('mini error: ' .. tostring(err)); end
    end
    -- End / PopStyleColor always run, so ImGui stays balanced.
    imgui.End();
    imgui.PopStyleColor(3);
end

return mini;
