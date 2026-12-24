--[[
  collections.lua - Collection tracker window for The Second Calling

  Shows the collection pieces you still need, tagged by where they come from:
    ORB  - Glowing Globe ground spawns
    MOB  - global loot from creatures in the zone
    ?    - not known yet
  Defaults to "orb pieces only" for your current zone; tick "All zones" to see everything.

  Run:   /lua run collections        Stop: /lua stop collections
  Commands:
    /collections               show / hide the window
    /collections refresh       re-export achievements (/outputfile achievements)
    /collections orb <item>    mark an item as an orb piece
    /collections mob <item>    mark an item as a mob drop
    /collections unknown <item>

  Where the data lives (shared by all characters on this server):
    <MQ config>/tsc_collections.lua          set sources (seeded from the TSC site) + your corrections
    <MQ config>/tsc_collections_learned.txt  pieces seen coming out of a globe (written by TAC Gather)
  What you still need comes from <Name>_<server>-Achievements.txt in your EQ folder.
  The script re-exports it (/outputfile achievements) on start, on every zone change,
  shortly after any chat message mentioning a collection or achievement (so pieces
  you collect by hand show up), every 5 minutes, and when you press Refresh.
]]

local mq = require('mq')
local ImGui = require('ImGui')

local DATA_FILE    = mq.configDir .. '/tsc_collections.lua'
local LEARNED_FILE = mq.configDir .. '/tsc_collections_learned.txt'

local state = {
    open = true,
    orbOnly = true,
    allZones = false,
    running = true,
    data = { version = 1, sets = {}, items = {} },
    learned = {},        -- item(lower) -> true  (seen from a globe)
    learnedSize = -1,
    exportText = nil,
    zones = {},          -- zoneLower -> { name=, sets = { {name=, key=, pieces={...}} } }
    zoneOrder = {},
    lastCheck = 0,
    lastExport = -1e9,   -- os.clock() of our last /outputfile achievements
    pendingExportAt = nil, -- debounced export requested by a chat event
    lastZone = nil,
}

-- Refresh timing (seconds)
local EXPORT_MIN_GAP   = 15   -- never export more often than this automatically
local EXPORT_EVENT_LAG = 2    -- wait after a collection/achievement message before exporting
local EXPORT_BACKSTOP  = 300  -- re-export at least this often while running

local function lower(s) return tostring(s or ''):lower() end
local function setKey(zone, set) return lower(zone) .. '|' .. lower(set) end

---------------------------------------------------------------------------
-- Persistence
---------------------------------------------------------------------------
local function serialize(v, indent)
    indent = indent or ''
    if type(v) == 'table' then
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        local out = { '{\n' }
        local inner = indent .. '  '
        for _, k in ipairs(keys) do
            out[#out + 1] = string.format('%s[%q] = %s,\n', inner, tostring(k), serialize(v[k], inner))
        end
        out[#out + 1] = indent .. '}'
        return table.concat(out)
    elseif type(v) == 'string' then
        return string.format('%q', v)
    else
        return tostring(v)
    end
end

local function loadData()
    local chunk = loadfile(DATA_FILE)
    if chunk then
        local ok, t = pcall(chunk)
        if ok and type(t) == 'table' then
            t.sets = t.sets or {}
            t.items = t.items or {}
            state.data = t
        end
    end
end

local function saveData()
    local f = io.open(DATA_FILE, 'w')
    if not f then return end
    f:write('-- TSC collection piece sources. Written by collections.lua; safe to edit.\n')
    f:write('-- source: "orb" (Glowing Globe), "mob" (global loot), "unknown"\n')
    f:write('return ' .. serialize(state.data) .. '\n')
    f:close()
end

-- Learned log lines: "orb|<item>|<zone>|<set>|<unix time>"
local function loadLearned()
    local f = io.open(LEARNED_FILE, 'r')
    if not f then return end
    local size = f:seek('end')
    if size == state.learnedSize then f:close() return end
    state.learnedSize = size
    f:seek('set', 0)
    for line in f:lines() do
        local src, item = line:match('^(%a+)|([^|]+)')
        if src == 'orb' and item then state.learned[lower(item)] = true end
    end
    f:close()
end

---------------------------------------------------------------------------
-- Achievements export
---------------------------------------------------------------------------
local function exportPath()
    return string.format('%s/%s_%s-Achievements.txt', mq.TLO.EverQuest.Path() or '.',
        mq.TLO.Me.CleanName() or 'unknown', mq.TLO.EverQuest.Server() or 'unknown')
end

local function parseExport(text)
    local zones, order = {}, {}
    local curZone, curSet
    for line in (text .. '\n'):gmatch('([^\n]*)\n') do
        line = line:gsub('\r$', '')
        local name, have, need = line:match('^I\t\t(.-)\t(%d+)/(%d+)%s*$')
        if name then
            if curSet and tonumber(have) < tonumber(need) then
                curSet.pieces[#curSet.pieces + 1] = name
            end
        else
            local header = line:match('^I\t([^\t]+)%s*$')
            local set, zone = (header or ''):match('^(.-)%s*%((.+)%)%s*$')
            -- Real zone collections only (skip skill/key style "(50)" / "(SoV)" groups)
            if set and zone and not zone:match('^%d+$') and #zone > 4 then
                local zk = lower(zone)
                if not zones[zk] then
                    zones[zk] = { name = zone, sets = {} }
                    order[#order + 1] = zk
                end
                curSet = { name = set, key = setKey(zone, set), pieces = {} }
                table.insert(zones[zk].sets, curSet)
            else
                curSet = nil
            end
        end
    end
    -- drop sets with nothing missing
    for _, zk in ipairs(order) do
        local kept = {}
        for _, s in ipairs(zones[zk].sets) do
            if #s.pieces > 0 then kept[#kept + 1] = s end
        end
        zones[zk].sets = kept
    end
    table.sort(order, function(a, b) return a < b end)
    state.zones, state.zoneOrder = zones, order
end

-- Ask EQ to rewrite the achievements file. Auto refreshes are rate-limited;
-- a manual refresh (force) always goes through.
local function requestExport(force)
    if not force and os.clock() - state.lastExport < EXPORT_MIN_GAP then
        state.pendingExportAt = state.lastExport + EXPORT_MIN_GAP -- catch up after the gap
        return
    end
    state.lastExport = os.clock()
    state.pendingExportAt = nil
    mq.cmd('/outputfile achievements')
end

local function checkExport()
    local f = io.open(exportPath(), 'r')
    if not f then return end
    local text = f:read('*a')
    f:close()
    if text and text ~= state.exportText then
        state.exportText = text
        parseExport(text)
    end
end

---------------------------------------------------------------------------
-- Source lookup: item override > learned from a globe > set source
---------------------------------------------------------------------------
local function sourceOf(item, sKey)
    local it = state.data.items[lower(item)]
    if it and it.source then return it.source end
    if state.learned[lower(item)] then return 'orb' end
    local s = state.data.sets[sKey]
    if s and s.source then return s.source end
    return 'unknown'
end

local function setSourceManual(item, source)
    state.data.items[lower(item)] = { source = source, how = 'manual', at = os.time() }
    saveData()
    print(string.format('\ag[Collections]\ax %s marked as %s', item, source))
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------
local COLORS = {
    orb     = { 0.45, 0.80, 1.00, 1 },
    mob     = { 1.00, 0.65, 0.35, 1 },
    unknown = { 0.70, 0.70, 0.70, 1 },
}
local TAGS = { orb = 'ORB', mob = 'MOB', unknown = ' ? ' }

local function drawZone(zk, defaultOpen)
    local z = state.zones[zk]
    if not z then return end
    -- count what we'd show
    local shown = 0
    for _, s in ipairs(z.sets) do
        for _, p in ipairs(s.pieces) do
            local src = sourceOf(p, s.key)
            if not state.orbOnly or src == 'orb' or src == 'unknown' then shown = shown + 1 end
        end
    end
    if shown == 0 then return end
    local flags = defaultOpen and ImGuiTreeNodeFlags.DefaultOpen or ImGuiTreeNodeFlags.None
    if ImGui.CollapsingHeader(string.format('%s  (%d)###zone_%s', z.name, shown, zk), flags) then
        for _, s in ipairs(z.sets) do
            local rows = {}
            for _, p in ipairs(s.pieces) do
                local src = sourceOf(p, s.key)
                if not state.orbOnly or src == 'orb' or src == 'unknown' then rows[#rows + 1] = { p, src } end
            end
            if #rows > 0 then
                ImGui.TextDisabled(s.name)
                for _, r in ipairs(rows) do
                    local c = COLORS[r[2]] or COLORS.unknown
                    ImGui.Indent()
                    ImGui.TextColored(c[1], c[2], c[3], c[4], TAGS[r[2]] or ' ? ')
                    ImGui.SameLine()
                    ImGui.Selectable(r[1] .. '##' .. s.key .. r[1])
                    if ImGui.BeginPopupContextItem('ctx##' .. s.key .. r[1]) then
                        if ImGui.MenuItem('Mark as orb piece') then setSourceManual(r[1], 'orb') end
                        if ImGui.MenuItem('Mark as mob drop') then setSourceManual(r[1], 'mob') end
                        if ImGui.MenuItem('Mark as unknown') then setSourceManual(r[1], 'unknown') end
                        ImGui.EndPopup()
                    end
                    ImGui.Unindent()
                end
            end
        end
    end
end

local function drawWindow()
    if not state.open then return end
    ImGui.SetNextWindowSize(340, 420, ImGuiCond.FirstUseEver)
    local open, show = ImGui.Begin('Collections##tsc', state.open)
    state.open = open
    if show then
        local zoneName = mq.TLO.Zone.Name() or '?'
        ImGui.Text('Zone: ' .. zoneName)
        state.orbOnly = ImGui.Checkbox('Orb pieces only', state.orbOnly)
        ImGui.SameLine()
        state.allZones = ImGui.Checkbox('All zones', state.allZones)
        ImGui.SameLine()
        if ImGui.SmallButton('Refresh') then requestExport(true) end
        if not state.exportText then
            ImGui.TextWrapped('No achievements export yet. Click Refresh.')
        end
        ImGui.Separator()

        local here = lower(zoneName)
        if state.allZones then
            drawZone(here, true)
            for _, zk in ipairs(state.zoneOrder) do
                if zk ~= here then drawZone(zk, false) end
            end
        else
            if state.zones[here] then
                drawZone(here, true)
            else
                ImGui.TextDisabled('Nothing left to collect in this zone.')
            end
        end
        ImGui.Separator()
        ImGui.TextDisabled('Right-click a piece to correct its source.')
    end
    ImGui.End()
end

mq.imgui.init('tsc_collections', drawWindow)

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------
mq.bind('/collections', function(cmd, ...)
    cmd = lower(cmd)
    local rest = table.concat({ ... }, ' ')
    if cmd == 'refresh' then
        requestExport(true)
    elseif (cmd == 'orb' or cmd == 'mob' or cmd == 'unknown') and rest ~= '' then
        setSourceManual(rest, cmd)
    elseif cmd == 'quit' or cmd == 'stop' then
        state.running = false
    else
        state.open = not state.open
    end
end)

---------------------------------------------------------------------------
-- Main loop
---------------------------------------------------------------------------
-- Pieces collected outside this script (by hand, other scripts) don't touch the
-- file, so watch chat for collection/achievement messages and re-export shortly after.
-- Our own and Gather's lines are ignored so we don't trigger ourselves.
local function onChatLine(line)
    if line:find('[Collections]', 1, true) or line:find('[Gather]', 1, true) then return end
    local l = line:lower()
    -- EQ's own "/outputfile" confirmation mentions the Achievements file: don't loop on it
    if l:find('achievements.txt', 1, true) or l:find('outputfile', 1, true) then return end
    if l:find('collect', 1, true) or l:find('achievement', 1, true) then
        local at = os.clock() + EXPORT_EVENT_LAG
        if not state.pendingExportAt or at < state.pendingExportAt then state.pendingExportAt = at end
    end
end
mq.event('tsc_col_collect', '#*#ollect#*#', onChatLine)
mq.event('tsc_col_achieve', '#*#chievement#*#', onChatLine)

loadData()
loadLearned()
print('\ag[Collections]\ax Running. /collections to show or hide, /collections refresh to re-export.')
while state.running do
    mq.doevents()
    if mq.TLO.MacroQuest.GameState() == 'INGAME' then
        local now = os.clock()
        local zone = mq.TLO.Zone.Name()
        -- Start-up and every zone change: get a fresh export first
        if zone and zone ~= state.lastZone then
            state.lastZone = zone
            requestExport(true)
        elseif state.pendingExportAt and now >= state.pendingExportAt then
            requestExport(false)
        elseif now - state.lastExport > EXPORT_BACKSTOP then
            requestExport(false)
        end
        if now - state.lastCheck > 2 then
            state.lastCheck = now
            checkExport()
            loadLearned()
        end
    end
    mq.delay(250)
end
mq.unevent('tsc_col_collect')
mq.unevent('tsc_col_achieve')
mq.unbind('/collections')
