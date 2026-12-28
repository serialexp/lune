-- Doc 73 §7 & Doc 95 §2: the task library `async function` and `await`
-- compile to (bytecode `intrinsic`). The VM compiles it the first time a
-- program uses either (or `proc.spawn` / `aio`) and calls this chunk with the
-- natives below, made fresh, so a program that rebinds `coroutine` or `error`
-- can't reach into it. It returns spawn, wait (`await`), drain, the host's
-- half, and the job/race helpers (`interp.TaskFn` names the order).
--
-- A task is a table marked by TAG. A job handle carries a private [TASK]
-- entry pointing to its `pending(false)` task; `wait(x)` and `result(x)`
-- unwrap it so `await job` and `job:wait()` work directly.
local create, resume, yield, running, status, close, error, select, unpack, type, rawget, host_wait,
    host_cancel = ...

local TAG = {}
local TASK = {}
local JOB_META = {}
local queue, head, tail = {}, 1, 0
-- Failed tasks no one may have awaited yet, judged at idle.
local unobserved, nun = {}, 0
-- The task whose coroutine is resumed innermost.
local current = nil
-- All host operations not settled yet (including background jobs).
local inflight = 0
-- Keep-alive host operations (`aio.sleep`, `aio.read`, `aio.write`,
-- `mh_pending_new`, active stream reads). Background jobs pass
-- `keep_alive = false` so un-awaited daemons do not stall `drain()`
-- (doc 75 REQ-50.1, doc 95 §2).
local keep_alive_inflight = 0
-- Coroutine tasks currently suspended on some task's `waiters` list.
local suspended_tasks = 0

local function pack(...)
    return { n = select("#", ...), ... }
end

local function unwrap(x)
    if type(x) ~= "table" then
        return x
    end
    local inner = rawget(x, TASK)
    if inner ~= nil then
        return inner
    end
    return x
end

local finish

-- Settle an `aio.any` race: unlink its waiter entry from every participant so
-- repeated races against a long-running job keep `waiters` O(1), cancel the
-- internal timeout timer on early win (live and replay), and never mark any
-- loser as observed (doc 95 §2).
local function resolveRace(race, winner_index)
    if race.done then
        return
    end
    race.done = true
    local entries = race.entries
    race.entries = nil
    if entries then
        for i = 1, #entries do
            local target = entries[i]
            local ws = target.waiters
            if ws then
                for j = #ws, 1, -1 do
                    if ws[j].race == race then
                        for k = j, #ws - 1 do
                            ws[k] = ws[k + 1]
                        end
                        ws[#ws] = nil
                    end
                end
            end
        end
    end
    local tid = race.timer_id
    local tp = race.timer_pending
    race.timer_id = nil
    race.timer_pending = nil
    if winner_index ~= nil and tid ~= nil then
        if tp and tp.state == "waiting" then
            tp.state = "cancelled"
            inflight = inflight - 1
            if tp.keep_alive then
                keep_alive_inflight = keep_alive_inflight - 1
            end
            tp.waiters = nil
        end
        host_cancel(tid)
    end
    finish(race.task, true, { n = 2, true, winner_index })
end

finish = function(t, ok, r)
    if ok then
        t.state = "done"
        t.results = r
    else
        t.state = "failed"
        t.err = r
        if t.report_unobserved ~= false then
            nun = nun + 1
            unobserved[nun] = t
        end
    end
    local ws = t.waiters
    t.waiters = nil
    if ws then
        for i = 1, #ws do
            local w = ws[i]
            if w.race then
                resolveRace(w.race, w.index)
            else
                suspended_tasks = suspended_tasks - 1
                tail = tail + 1
                queue[tail] = w
            end
        end
    end
end

-- Resume `t` until it waits or ends.
local function step(t, ...)
    local prev = current
    current = t
    t.state = "running"
    local r = pack(resume(t.co, ...))
    current = prev
    if not r[1] then
        return finish(t, false, r[2])
    end
    if status(t.co) == "dead" then
        return finish(t, true, r)
    end
    if r[2] == TAG then
        local x = r[3]
        t.state = "waiting"
        suspended_tasks = suspended_tasks + 1
        local ws = x.waiters
        if ws == nil then
            ws = {}
            x.waiters = ws
        end
        ws[#ws + 1] = t
    else
        -- A task's coroutine is the library's: yielding from it is yielding
        -- from outside a coroutine.
        close(t.co)
        finish(t, false, "attempt to yield from outside a coroutine")
    end
end

-- Raise the first failure no one awaited.
local function idle()
    local n = nun
    nun = 0
    local found = nil
    for i = 1, n do
        local t = unobserved[i]
        unobserved[i] = nil
        if not t.observed then
            if found == nil then
                found = t
            else
                nun = nun + 1
                unobserved[nun] = t
            end
        end
    end
    if found then
        found.observed = true
        local e = found.err
        if type(e) == "string" then
            e = "unobserved task error: " .. e
        end
        error(e, 0)
    end
end

-- Run the next ready task; false when none is.
local function runReady()
    if head > tail then
        return false
    end
    local t = queue[head]
    queue[head] = nil
    head = head + 1
    step(t)
    return true
end

local function spawn(f, ...)
    local t = { [TAG] = true, co = create(f), observed = false }
    step(t, ...)
    -- Before its first wait an error is the call's, as a coroutine's is
    -- the resume's.
    if t.state == "failed" then
        t.observed = true
        error(t.err, 0)
    end
    return t
end

local function wait(x)
    x = unwrap(x)
    if type(x) ~= "table" or rawget(x, TAG) == nil then
        return x
    end
    while true do
        local s = x.state
        if s == "done" then
            local r = x.results
            return unpack(r, 2, r.n)
        end
        if s == "failed" then
            x.observed = true
            error(x.err, 0)
        end
        local c = current
        if c ~= nil and running() == c.co then
            if x == c then
                error("a task cannot await itself", 2)
            end
            yield(TAG, x)
        elseif not runReady() then
            if inflight == 0 then
                idle()
                error("deadlock: the awaited task can never finish", 2)
            end
            if not host_wait() then
                error("await would block: the host has no way to wait outside a task", 2)
            end
        end
    end
end

-- Run the ready tasks, and wait on the host while keep-alive operations are
-- in flight or any coroutine task is suspended waiting on a host op. True
-- once nothing is left to run; false when tasks still wait on the host and
-- it has no way to wait (doc 73 §7.5, doc 95 §2).
local function tick()
    while true do
        if not runReady() then
            if inflight == 0 or (keep_alive_inflight == 0 and suspended_tasks == 0) then
                idle()
                return true
            end
            if not host_wait() then
                idle()
                return false
            end
        end
    end
end

-- The main chunk's results, once the tasks have run.
local function drain(r)
    tick()
    return unpack(r, 1, r.n)
end

-- A host's operation in flight: a task with no coroutine, which `settle`
-- finishes. `keep_alive` defaults to true; background jobs pass false so
-- they neither block VM drain when un-awaited nor raise unobserved errors.
local function pending(keep_alive)
    local ka = keep_alive ~= false
    inflight = inflight + 1
    if ka then
        keep_alive_inflight = keep_alive_inflight + 1
    end
    return {
        [TAG] = true,
        state = "waiting",
        observed = false,
        keep_alive = ka,
        report_unobserved = ka,
    }
end

local function settle(t, ok, ...)
    if type(t) ~= "table" or rawget(t, TAG) == nil or t.co ~= nil or t.state ~= "waiting" then
        error("not a pending operation", 2)
    end
    inflight = inflight - 1
    if t.keep_alive then
        keep_alive_inflight = keep_alive_inflight - 1
    end
    if ok then
        finish(t, true, pack(true, ...))
    else
        finish(t, false, (...))
    end
end

-- The host's look at task `t`: true and its results once it is done,
-- false and `t` while it waits, its error raised once it failed; nothing
-- when `t` is no task.
local function result(t)
    t = unwrap(t)
    if type(t) ~= "table" or rawget(t, TAG) == nil then
        return
    end
    local s = t.state
    if s == "done" then
        local r = t.results
        return true, unpack(r, 2, r.n)
    end
    if s == "failed" then
        t.observed = true
        error(t.err, 0)
    end
    return false, t
end

-- A host entry run as a task, as `result` gives it back. The host
-- observes it, so its failure is never an unobserved one.
local function call(f, ...)
    local t = spawn(f, ...)
    t.observed = true
    return result(t)
end

-- `call`, then the ready tasks, as the drain runs them.
local function enter(f, ...)
    local t = spawn(f, ...)
    t.observed = true
    tick()
    return result(t)
end

-- Compiled Lua method `job:wait()` (doc 95 §2): yields only the calling
-- async task (including across plain functions and yieldable pcall) or
-- drives the scheduler at top level, identically to `await job`.
local function job_wait(self)
    if type(self) ~= "table" or rawget(self, TASK) == nil then
        error("bad argument #1 to 'wait' (not a job (use job:method()))", 2)
    end
    return wait(self)
end

-- Build the awaitable returned by `aio.any(list [, timeout])` (doc 95 §2).
-- `list` is the caller's table and `n` is its raw length (already validated by
-- `aio.any`, ignoring any `__len`/`__index` metamethods); `timer_id` and
-- `timer_pending` are nil unless a timeout timer was started.
local function race(list, n, timer_id, timer_pending)
    local targets = {}
    for i = 1, n do
        targets[i] = unwrap(rawget(list, i))
    end
    -- Already-settled tie-break: lowest index wins immediately without
    -- marking any entry observed.
    for i = 1, n do
        local s = targets[i].state
        if s == "done" or s == "failed" then
            return {
                [TAG] = true,
                state = "done",
                results = { n = 2, true, i },
                observed = false,
            }
        end
    end
    local rtask = { [TAG] = true, state = "waiting", observed = false }
    local all = {}
    for i = 1, n do
        all[i] = targets[i]
    end
    if timer_pending ~= nil then
        all[#all + 1] = timer_pending
    end
    local r = {
        task = rtask,
        done = false,
        entries = all,
        timer_id = timer_id,
        timer_pending = timer_pending,
    }
    for i = 1, n do
        local x = targets[i]
        local ws = x.waiters
        if ws == nil then
            ws = {}
            x.waiters = ws
        end
        ws[#ws + 1] = { race = r, index = i }
    end
    if timer_pending ~= nil then
        local ws = timer_pending.waiters
        if ws == nil then
            ws = {}
            timer_pending.waiters = ws
        end
        ws[#ws + 1] = { race = r, index = nil }
    end
    return rtask
end

local function resolved_nil()
    return {
        [TAG] = true,
        state = "done",
        results = { n = 2, true, nil },
        observed = false,
    }
end

return {
    spawn,
    wait,
    drain,
    pending,
    settle,
    tick,
    result,
    call,
    enter,
    TASK,
    job_wait,
    race,
    TAG,
    JOB_META,
    resolved_nil,
}
