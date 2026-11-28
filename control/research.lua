-- server-connector-mod / control/research.lua
--
-- The tech tree is one tree in Space Age, but this stack runs one save per planet, so
-- every server has its own copy of it and they drift apart immediately. The manager owns
-- the shared state; this module reports what this server has and applies what it is told,
-- which is the same split as everything else here.
--
-- Required as "__server-connector-mod__.control.research".

local state = require("__server-connector-mod__.control.state")
local outbound = require("__server-connector-mod__.control.outbound")

local instance = state.instance
local main_force = state.main_force

-- A research event, for the manager: which research, what level it is at, and when the
-- game says it happened.
--
-- The level travels with the event because that is the value the fleet shares: the ledger
-- keeps the highest any planet has reached and raises the ones behind it. The event is the
-- fast path; `reconcile` is the one that heals a datagram nobody received.
local function note_research(kind, name)
    if not name then
        return
    end
    local technology = main_force().technologies[name]
    local level = technology and tonumber(technology.level) or nil

    state.record_event({
        kind = kind,
        tech = name,
        level = level,
        tick = game.tick,
    })

    -- Queue and selection changes go over UDP at once: the manager has to put the same
    -- research (and queue) on every planet, not wait for its next poll.
    outbound.push("research_event", {
        instance = instance(),
        tick = game.tick,
        event = kind,
        tech = name,
        level = level,
        queue = (function()
            local out = {}
            for _, queued in pairs(main_force().research_queue or {}) do
                out[#out + 1] = queued.name
            end
            return out
        end)(),
    })
end

-- Which research this server is on, right now.
--
-- Read from the force rather than from the event: a technology can be cancelled, reversed
-- or replaced, and the event's own name is then the one that *was* being researched. What
-- the manager needs is what this server is on afterwards.
local function current_name()
    local research = main_force().current_research
    return research and research.name or nil
end

-- What this server's tech tree looks like, a page at a time.
--
-- The whole tree does not fit in one RCON frame once enough of it is
-- researched, and it only grows as the save progresses. The companion mod this
-- stack replaced had to chunk its reports at 4096 bytes for the same reason, so
-- this asks for a slice and the node assembles the pages.
--
-- Paging is safe without a snapshot because the manager unions what it reads on
-- every poll: a technology that shifts across a page boundary and is missed once
-- is picked up on the next pass.
local function research_state(payload)
    state.ensure_storage()
    payload = payload or {}

    local force = main_force()
    local all = {}
    for name, technology in pairs(force.technologies) do
        if technology.researched then
            all[#all + 1] = name
        end
    end
    table.sort(all)

    local total = #all
    local offset = tonumber(payload.offset) or 0
    local limit = tonumber(payload.limit) or 64
    if offset < 0 then offset = 0 end
    if limit < 1 then limit = 1 end

    local items = {}
    local count = 0
    for index = offset + 1, math.min(offset + limit, total) do
        items[#items + 1] = all[index]
        count = count + 1
    end

    local queue = {}
    for _, technology in pairs(force.research_queue or {}) do
        if technology and technology.name then
            queue[#queue + 1] = technology.name
        end
    end

    return {
        instance = instance(),
        items = items,
        count = count,
        total = total,
        current = force.current_research and force.current_research.name or nil,
        -- An infinite research keeps its name as it levels, and its bar restarts each
        -- time. Without the level, one level's progress is indistinguishable from the
        -- next and the manager cannot tell a level-up from a bar going backwards.
        level = force.current_research and force.current_research.level or 0,
        progress = force.research_progress,
        queue = queue,
        tick = game.tick,
    }
end

-- Whether a technology is level-based rather than a one-off unlock.
--
-- A finite research is finished at one level and reports it as its maximum. An infinite
-- one reports a max that is the engine's uint32 ceiling, so the comparison is what tells
-- the two apart without a hard-coded list of names.
local function level_based(technology)
    local prototype = technology.prototype
    if prototype == nil then
        return false
    end
    return tonumber(prototype.max_level or 0) > tonumber(prototype.level or 0)
end

-- Every level-based technology on this server, sorted. Built once and kept in storage:
-- the tree only grows when a save gains a technology, and a reconcile that re-sorted two
-- hundred names every second would cost more than the push it makes.
local function level_names()
    state.ensure_storage()
    local names = storage.level_names
    if names and #names > 0 then
        return names
    end

    local force = main_force()
    names = {}
    for name, technology in pairs(force.technologies) do
        if level_based(technology) then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    storage.level_names = names
    return names
end

-- One technology's level, to the ledger, on a rotation.
--
-- The event above is the fast path and it is a datagram: one that is dropped leaves two
-- planets disagreeing with nothing to notice it. This is the heal. It walks one technology
-- per call and keeps its index in storage, so the whole tree is covered in about as many
-- seconds as there are technologies, at the cost of one small push each.
--
-- It reports what this server has and lets the ledger decide, because only the ledger holds
-- the fleet's answer: a planet that is behind is sent the higher value back, and a planet
-- that is ahead raises the others.
local function reconcile()
    if not state.known() then
        return
    end

    local names = level_names()
    if #names == 0 then
        return
    end

    local index = tonumber(storage.reconcile_index) or 0
    if index < 0 or index >= #names then
        index = 0
    end
    storage.reconcile_index = index + 1

    local name = names[index + 1]
    local force = main_force()
    local technology = force.technologies[name]
    if technology == nil then
        return
    end

    local current = force.current_research

    outbound.push("research_level", {
        instance = instance(),
        tick = game.tick,
        tech = name,
        level = tonumber(technology.level) or 0,
        -- What this planet is researching right now, for the Ledger page. It is this
        -- server's own business; nothing is written to another planet from it.
        current = current and current.name or nil,
        index = index,
        total = #names,
    })
end

-- Apply what the ledger decided: technologies to mark done, and levels to raise.
--
-- The research in progress is deliberately *not* written here. Each planet researches
-- whatever it wants; the fleet shares the levels it has earned, which is the value that
-- cannot be re-earned, not which bar is currently filling.
local function apply_research(payload)
    state.ensure_storage()
    payload = payload or {}

    local force = main_force()
    local applied = 0

    for _, name in ipairs(payload.researched or {}) do
        local technology = force.technologies[name]
        if technology and not technology.researched then
            -- A technology the game is currently researching cannot be marked done
            -- directly: the assignment is dropped and the research keeps running, so
            -- a fleet could never finish anything it had started. Cancelling the
            -- research first is the supported way to abandon it, and the technology
            -- takes the flag once nothing is running.
            if force.current_research == technology then
                pcall(function() force.cancel_current_research() end)
            end

            technology.researched = true

            -- Counted only when it took. Reporting a change the game refused is how
            -- the manager comes to believe a server has something it does not.
            if technology.researched then
                applied = applied + 1
            end
        end
    end

    -- Levels, raised and never lowered.
    --
    -- A technology level is work: a planet that spent the science to reach level 39 has
    -- produced something real, so the ledger keeps the highest and a planet behind it is
    -- pulled up. Writing a lower value would delete what the other server earned.
    --
    -- A level write also sets the technology's `enabled` flag, so a locked technology is
    -- skipped rather than forced open: prerequisites are the game's to decide.
    for name, wanted in pairs(payload.levels or {}) do
        local technology = force.technologies[name]
        local target = math.floor(tonumber(wanted) or 0)
        local open = technology and (technology.enabled == true or technology.researched == true)
        if open and target > 0 and target > (tonumber(technology.level) or 0) then
            local ok = pcall(function() technology.level = target end)
            if ok and tonumber(technology.level) == target then
                applied = applied + 1
            end
        end
    end

    return {instance = instance(), applied = applied}
end

-- Unlock the whole tree on this force.
--
-- A sandbox asks for this instead of the fleet's tree: it wants everything available, and it
-- is never a source, so nothing it unlocks travels back to the planets.
local function research_all()
    if not state.known() then
        return {skipped = "no identity"}
    end

    local force = main_force()
    local ok, err = pcall(function() force.research_all_technologies() end)
    if not ok then
        return {instance = instance(), error = tostring(err)}
    end

    return {instance = instance(), all = true}
end

return {
    note_research = note_research,
    current_name = current_name,
    research_state = research_state,
    reconcile = reconcile,
    apply_research = apply_research,
    research_all = research_all,
}
