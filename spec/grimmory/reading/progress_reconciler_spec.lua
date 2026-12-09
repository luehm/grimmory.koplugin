local assert = require 'luassert'

package.path = "grimmory.koplugin/?.lua;" .. package.path

local Reconciler = require("grimmory/reading/progress_reconciler")

local function at(percent, xpointer, page)
    return {
        end_progress = percent,
        end_xpointer = xpointer,
        end_page = page,
        end_time = 0,
    }
end

describe("ProgressReconciler", function()
    describe("samePosition", function()
        it("matches identical xpointers", function()
            assert.is_true(Reconciler.samePosition(at(10, "/body/p[1]"), at(80, "/body/p[1]")))
        end)

        it("falls back to percentage when xpointers differ", function()
            assert.is_true(Reconciler.samePosition(at(42.001, "/a"), at(42.005, "/b")))
            assert.is_false(Reconciler.samePosition(at(42, "/a"), at(43, "/b")))
        end)

        it("compares pages for paged documents", function()
            assert.is_true(Reconciler.samePosition(at(10, nil, 5), at(11, nil, 5)))
            assert.is_false(Reconciler.samePosition(at(10, nil, 5), at(10, nil, 6)))
        end)

        it("treats nil as only equal to nil", function()
            assert.is_true(Reconciler.samePosition(nil, nil))
            assert.is_false(Reconciler.samePosition(at(1), nil))
        end)
    end)

    describe("decide", function()
        local base = { local_side = at(30, "/base"), remote_side = at(30, "/base") }

        -- Scenario 7: first device to read the book
        it("pushes when there is no remote progress", function()
            assert.are.equal("push", Reconciler.decide(at(10, "/a"), nil, nil))
            assert.are.equal("push", Reconciler.decide(at(10, "/a"), nil, base))
        end)

        it("does nothing with no progress anywhere", function()
            assert.are.equal("none", Reconciler.decide(nil, nil, nil))
        end)

        -- Scenario 8: new device, remote exists, no local history
        it("pulls when only remote progress exists", function()
            assert.are.equal("pull", Reconciler.decide(nil, at(45, "/r"), nil))
        end)

        it("adopts matching positions without history", function()
            assert.are.equal("adopt", Reconciler.decide(at(45, "/r"), at(45, "/r"), nil))
        end)

        it("asks the user when positions differ without history", function()
            assert.are.equal("conflict", Reconciler.decide(at(10, "/l"), at(45, "/r"), nil))
        end)

        -- Scenario 6: waking or reopening does not move the reader
        it("does nothing when neither side moved", function()
            assert.are.equal("none", Reconciler.decide(at(30, "/base"), at(30, "/base"), base))
        end)

        -- Scenario 4: read offline on this device only
        it("pushes when only local moved", function()
            assert.are.equal("push", Reconciler.decide(at(50, "/l"), at(30, "/base"), base))
        end)

        -- Scenarios 1, 2, 3, 11: another device moved ahead
        it("pulls when only remote moved, regardless of local timestamps", function()
            local local_progress = at(30, "/base")
            local_progress.end_time = 2000000000 -- a wake event far in the "future"
            local remote_progress = at(60, "/r")
            remote_progress.end_time = 1

            assert.are.equal("pull", Reconciler.decide(local_progress, remote_progress, base))
        end)

        -- Scenario 5: both devices read offline
        it("reports a conflict when both moved to different positions", function()
            assert.are.equal("conflict", Reconciler.decide(at(50, "/l"), at(60, "/r"), base))
        end)

        it("adopts when both moved to the same position", function()
            assert.are.equal("adopt", Reconciler.decide(at(60, "/r"), at(60, "/r"), base))
        end)

        -- Devices paginate differently: after accepting the phone's spot the
        -- Kindle lands on a slightly different xpointer / percentage.
        it("does not bounce prompts between devices with different pagination", function()
            local agreed = {
                local_side = at(45.3, "/kindle-page-start"),
                remote_side = at(45.0, "/phone-page-start"),
            }

            assert.are.equal("none", Reconciler.decide(at(45.3, "/kindle-page-start"), at(45.0, "/phone-page-start"), agreed))
            assert.are.equal("push", Reconciler.decide(at(50, "/kindle-later"), at(45.0, "/phone-page-start"), agreed))
            assert.are.equal("pull", Reconciler.decide(at(45.3, "/kindle-page-start"), at(60, "/phone-later"), agreed))
        end)

        it("treats an uncaptured local side as not moved", function()
            local after_pull = { local_side = nil, remote_side = at(60, "/r") }

            assert.are.equal("none", Reconciler.decide(at(59.8, "/l"), at(60, "/r"), after_pull))
            assert.are.equal("pull", Reconciler.decide(at(59.8, "/l"), at(70, "/r2"), after_pull))
        end)

        it("pulls when local history is missing but remote changed", function()
            assert.are.equal("pull", Reconciler.decide(nil, at(60, "/r"), base))
            assert.are.equal("none", Reconciler.decide(nil, at(30, "/base"), base))
        end)
    end)
end)
