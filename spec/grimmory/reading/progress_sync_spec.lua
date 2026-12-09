local assert = require 'luassert'
local spy = require 'luassert.spy'

package.path = "grimmory.koplugin/?.lua;" .. package.path

local fake_logger = {}
for _, level in ipairs({ "err", "warn", "info", "dbg" }) do
    fake_logger[level] = function() end
end

package.preload["grimmory/logger"] = function()
    return { new = function() return fake_logger end }
end
package.preload["ui/event"] = function()
    return { new = function(_, name, arg) return { name = name, arg = arg } end }
end
package.preload["util"] = function()
    return { partialMD5 = function(path) return "md5:" .. path end }
end
package.preload["ffi/sha2"] = function()
    return { md5 = function(value) return value end }
end
local scheduled = {}
package.preload["ui/uimanager"] = function()
    return { scheduleIn = function(_, _, fn) table.insert(scheduled, fn) end }
end
package.preload["ffi/MD5"] = function() return {} end
package.preload["readcollection"] = function() return {} end

local ProgressManager = require("grimmory/reading/progress_manager")
local Synchronize = require("grimmory/synchronize")

local BOOK = "/books/book.epub"
local BOOK_ID = 1

local function at(percent, xpointer, end_time)
    return {
        book_path = BOOK,
        book_md5 = "md5:" .. BOOK,
        end_progress = percent,
        end_xpointer = xpointer,
        end_page = 1,
        end_time = end_time or 100,
    }
end

-- kosync API wire format for a remote position
local function wire(percent, xpointer, timestamp)
    return {
        document = "md5:" .. BOOK,
        percentage = percent / 100,
        progress = xpointer,
        timestamp = timestamp or 50,
        device = "Phone",
        device_id = "phone",
    }
end

local function agreed(percent, xpointer)
    return { local_side = at(percent, xpointer), remote_side = at(percent, xpointer) }
end

local function setup(opts)
    local state = {
        local_progress = opts.local_progress,
        base = opts.base,
        sync_ts = opts.sync_ts or 0,
    }

    local repository = {
        upsertBook = function() return true, BOOK_ID end,
        getReadingProgress = function() return true, state.local_progress end,
        getProgressBase = function() return true, state.base end,
        setProgressBase = function(_, _, local_side, remote_side)
            state.base = { local_side = local_side, remote_side = remote_side }
            return true
        end,
        getBookSyncTimestamp = function() return true, state.sync_ts end,
        updateBookSyncTimestamp = function(_, _, _, ts) state.sync_ts = ts return true end,
    }

    local api = {
        getKoreaderSync = function() return true, true end,
        getKoreaderCredentials = function() return true, "user", "secret" end,
        getReadingProgress = function()
            if opts.unreachable then
                return false, nil
            end
            return true, opts.remote_wire
        end,
        pushReadingProgress = spy.new(function() return true end),
    }

    local doc_metadata = { setProgress = spy.new(function() end) }

    local manager = ProgressManager:new({
        ui = {
            document = opts.open and { file = BOOK, info = {} } or nil,
            handleEvent = function() end,
        },
        api = api,
        settings = {
            getDeviceName = function() return "Kindle" end,
            getDeviceId = function() return "kindle" end,
        },
        repository = repository,
        reading_recorder = {
            onSessionEnd = function() end,
            getOpenBookPath = function() return BOOK end,
            getOpenBookCurrentPage = function() return opts.landed_page or 1 end,
            getOpenBookTotalPages = function() return 100 end,
            getOpenBookXPointer = function() return opts.landed_xpointer end,
        },
        doc_metadata = doc_metadata,
    })

    local synchronize = Synchronize:new({
        settings = { getSyncReadingProgress = function() return true end },
        repository = repository,
        reading_progress_manager = manager,
    })

    return {
        state = state,
        api = api,
        doc_metadata = doc_metadata,
        manager = manager,
        synchronize = synchronize,
    }
end

local function push(env)
    local states = {}
    env.synchronize:pushBookProgress(BOOK_ID, function(update)
        table.insert(states, update.state)
    end)
    return states
end

describe("progress sync", function()
    describe("pushBookProgress", function()
        -- Scenario 6 / the original bug: waking creates a new local event at
        -- the old position with a newer timestamp than the other device.
        it("does not push a wake event over newer remote progress", function()
            local env = setup({
                local_progress = at(30, "/base", 2000),
                base = agreed(30, "/base"),
                remote_wire = wire(60, "/phone", 1000),
                sync_ts = 1500,
            })

            local states = push(env)

            assert.spy(env.api.pushReadingProgress).was_not_called()
            assert.are.same({ "progress-remote-pull" }, states)
        end)

        -- Scenario 3: VPN / WiFi never came up
        it("never pushes when Grimmory progress cannot be read", function()
            local env = setup({
                local_progress = at(50, "/local", 2000),
                base = agreed(30, "/base"),
                unreachable = true,
            })

            local states = push(env)

            assert.spy(env.api.pushReadingProgress).was_not_called()
            assert.are.same({ "progress-failed" }, states)
            assert.are.equal(0, env.state.sync_ts)
        end)

        -- Scenario 4: read offline on this device only
        it("pushes local reading and records it as the new base", function()
            local env = setup({
                local_progress = at(50, "/local", 2000),
                base = agreed(30, "/base"),
                remote_wire = wire(30, "/base"),
            })

            local states = push(env)

            assert.spy(env.api.pushReadingProgress).was_called(1)
            assert.are.same({ "progress-pushed" }, states)
            assert.are.equal("/local", env.state.base.local_side.end_xpointer)
            assert.are.equal("/local", env.state.base.remote_side.end_xpointer)
            assert.are.equal(2000, env.state.sync_ts)
        end)

        -- Scenario 5: both devices read offline
        it("does not push on conflict", function()
            local env = setup({
                local_progress = at(50, "/local", 2000),
                base = agreed(30, "/base"),
                remote_wire = wire(60, "/phone"),
            })

            local states = push(env)

            assert.spy(env.api.pushReadingProgress).was_not_called()
            assert.are.same({ "progress-remote-conflict" }, states)
        end)

        -- Scenario 7: first device to read the book
        it("pushes when Grimmory has no progress yet", function()
            local env = setup({
                local_progress = at(5, "/start", 2000),
                remote_wire = nil,
            })

            push(env)

            assert.spy(env.api.pushReadingProgress).was_called(1)
        end)

        it("pushes after the user chose to keep the local position", function()
            local env = setup({
                local_progress = at(50, "/local", 2000),
                base = agreed(30, "/base"),
                remote_wire = wire(60, "/phone"),
                sync_ts = 2000,
            })

            local _, result = env.manager:reconcile(BOOK)
            assert.are.equal("conflict", result.action)

            env.manager:keepLocalProgress(result)
            push(env)

            assert.spy(env.api.pushReadingProgress).was_called(1)
        end)
    end)

    describe("reconcile", function()
        it("reports failure instead of 'no progress' when unreachable", function()
            local env = setup({ local_progress = at(30, "/base"), unreachable = true })

            local ok, result = env.manager:reconcile(BOOK)

            assert.is_false(ok)
            assert.is_nil(result)
        end)

        -- Scenario 8: new device
        it("offers remote progress to a device with no history", function()
            local env = setup({ remote_wire = wire(45, "/phone") })

            local ok, result = env.manager:reconcile(BOOK)

            assert.is_true(ok)
            assert.are.equal("pull", result.action)
            assert.are.equal("Phone", result.remote_progress.source_name)
        end)

        it("records the base when both sides already agree", function()
            local env = setup({
                local_progress = at(45, "/same"),
                remote_wire = wire(45, "/same"),
            })

            local _, result = env.manager:reconcile(BOOK)

            assert.are.equal("adopt", result.action)
            assert.are.equal("/same", env.state.base.remote_side.end_xpointer)
        end)
    end)

    describe("acceptRemoteProgress", function()
        it("captures where this device landed, then pushes further reading only", function()
            local env = setup({
                open = true,
                local_progress = at(30, "/base"),
                base = agreed(30, "/base"),
                remote_wire = wire(60, "/phone"),
                landed_page = 61,
                landed_xpointer = "/kindle-61",
            })

            local _, result = env.manager:reconcile(BOOK)
            env.manager:acceptRemoteProgress(result)
            for _, fn in ipairs(scheduled) do fn() end

            assert.are.equal("/kindle-61", env.state.base.local_side.end_xpointer)
            assert.are.equal("/phone", env.state.base.remote_side.end_xpointer)

            -- Landing spot differs from the phone's, but it is not a move
            env.state.local_progress = at(61, "/kindle-61", 3000)
            push(env)
            assert.spy(env.api.pushReadingProgress).was_not_called()

            -- Reading on is
            env.state.local_progress = at(70, "/kindle-70", 4000)
            push(env)
            assert.spy(env.api.pushReadingProgress).was_called(1)
        end)
    end)

    describe("pullProgressForClosedBook", function()
        -- Scenario 11: the subprocess cannot move the open book
        it("leaves the open book for the reader to prompt", function()
            local env = setup({
                open = true,
                local_progress = at(30, "/base"),
                base = agreed(30, "/base"),
                remote_wire = wire(60, "/phone"),
            })

            env.manager:pullProgressForClosedBook(BOOK)

            assert.spy(env.doc_metadata.setProgress).was_not_called()
        end)

        it("applies remote progress to a closed book and suppresses the stale push", function()
            local env = setup({
                local_progress = at(30, "/base", 2000),
                base = agreed(30, "/base"),
                remote_wire = wire(60, "/phone"),
            })

            env.manager:pullProgressForClosedBook(BOOK)

            assert.spy(env.doc_metadata.setProgress).was_called(1)
            assert.are.equal("/phone", env.state.base.remote_side.end_xpointer)
            assert.is_nil(env.state.base.local_side)

            -- The old local history must not be pushed back afterwards
            push(env)
            assert.spy(env.api.pushReadingProgress).was_not_called()
        end)
    end)
end)
