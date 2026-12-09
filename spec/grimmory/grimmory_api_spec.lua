local assert = require 'luassert'
local spy = require 'luassert.spy'

package.path = "grimmory.koplugin/?.lua;" .. package.path

local fake_logger = {}
for _, level in ipairs({ "err", "warn", "info", "dbg" }) do
    fake_logger[level] = function() end
end

local timeouts = {}
local http_request = function() return 1, 200 end

package.preload["grimmory/logger"] = function()
    return { new = function() return fake_logger end }
end
-- package.loaded (not preload) so this stub does not leak into other spec files
package.loaded["grimmory/plugin_metadata"] = {
    getVersion = function() return "test" end,
    getRepository = function() return "test/repo" end,
}
package.preload["gettext"] = function() return function(s) return s end end
package.preload["socket"] = function() return { sleep = function() end } end
package.preload["socket.http"] = function()
    return { request = function(...) return http_request(...) end }
end
package.preload["ssl.https"] = function()
    return { request = function(...) return http_request(...) end }
end
package.preload["ltn12"] = function()
    return { sink = { table = function() return function() return 1 end end } }
end
package.preload["json"] = function()
    return { encode = function() return "{}" end, decode = { simple = true } }
end
package.preload["socketutil"] = function()
    return {
        set_timeout = function(_, block, total)
            table.insert(timeouts, { block = block, total = total })
        end,
        reset_timeout = function()
            table.insert(timeouts, "reset")
        end,
    }
end

local GrimmoryAPI = require("grimmory/grimmory_api")

local function new_api()
    local api = GrimmoryAPI:new({
        settings = {
            getBaseUri = function() return "https://grimmory.example" end,
            getExtraHeaders = function() return {} end,
        },
    })

    -- Fake clock that advances with every sleep
    local now = 0
    api.clock = function() return now end
    api.sleep = spy.new(function(seconds) now = now + seconds end)

    return api
end

describe("GrimmoryAPI", function()
    describe("waitUntilReachable", function()
        it("returns immediately when the server answers", function()
            local api = new_api()
            api.rawRequest = spy.new(function() return true, 200 end)

            assert.is_true(api:waitUntilReachable())
            assert.spy(api.rawRequest).was_called(1)
            assert.spy(api.sleep).was_not_called()
        end)

        it("treats any HTTP status, even 401, as reachable", function()
            local api = new_api()
            api.rawRequest = function() return false, 401, "Unauthorized" end

            assert.is_true(api:waitUntilReachable())
        end)

        -- WiFi up, NetBird still establishing the route
        it("retries network failures until the server answers", function()
            local api = new_api()
            local calls = 0
            api.rawRequest = function()
                calls = calls + 1
                if calls < 4 then
                    return false, 0, "no route to host"
                end
                return true, 200
            end

            assert.is_true(api:waitUntilReachable(60, 3))
            assert.are.equal(4, calls)
            assert.spy(api.sleep).was_called(3)
        end)

        -- VPN never comes up / offline
        it("gives up after the maximum wait", function()
            local api = new_api()
            api.rawRequest = spy.new(function() return false, 0, "timeout" end)

            assert.is_false(api:waitUntilReachable(10, 3))
            -- attempts at t=0, 3, 6, 9; another sleep would pass the deadline
            assert.spy(api.rawRequest).was_called(4)
        end)
    end)

    describe("rawRequest", function()
        before_each(function()
            for i = #timeouts, 1, -1 do timeouts[i] = nil end
        end)

        it("bounds API requests and resets the timeout afterwards", function()
            http_request = function() return 1, 200 end
            local api = new_api()

            local ok, code = api:rawRequest("GET", "https://grimmory.example/api/v1/version")

            assert.is_true(ok)
            assert.are.equal(200, code)
            assert.are.same({
                { block = GrimmoryAPI.REQUEST_BLOCK_TIMEOUT, total = GrimmoryAPI.REQUEST_TOTAL_TIMEOUT },
                "reset",
            }, timeouts)
        end)

        it("does not cap the total time of downloads", function()
            http_request = function() return 1, 200 end
            local api = new_api()

            api:rawRequest("GET", "https://grimmory.example/book", nil, nil, function() return 1 end)

            assert.are.equal(-1, timeouts[1].total)
        end)

        it("reports timeouts as a failed request with code 0", function()
            http_request = function() return nil, "timeout" end
            local api = new_api()

            local ok, code = api:rawRequest("GET", "https://grimmory.example/api/v1/version")

            assert.is_false(ok)
            assert.are.equal(0, code)
            assert.are.equal("reset", timeouts[#timeouts])
        end)

        it("resets the timeout even if the request raises", function()
            http_request = function() error("boom") end
            local api = new_api()

            local ok, code = api:rawRequest("GET", "https://grimmory.example/api/v1/version")

            assert.is_false(ok)
            assert.are.equal(0, code)
            assert.are.equal("reset", timeouts[#timeouts])
        end)
    end)
end)
