--[[--
Decides how local and remote (kosync) reading progress should be reconciled.

Positions are compared against a "base": the last position this device and
Grimmory agreed on. That turns the decision into a three-way merge instead of
a "newest timestamp wins" race, so events that do not move the reader (waking
the device, reopening a book) can never overwrite newer progress from another
device, and clock differences between devices do not matter.

This module is pure so it can be unit tested without KOReader.
--]]--

local ProgressReconciler = {}

---@alias ProgressReconcileAction
---| "none"     Nothing changed on either side.
---| "push"     Only this device moved; send local progress to Grimmory.
---| "pull"     Only Grimmory moved; offer / apply the remote progress.
---| "adopt"    Both sides are at the same position; record it as the new base.
---| "conflict" Both sides moved to different positions; the user must choose.

-- Percentage points (0-100 scale) under which two positions are the same.
ProgressReconciler.PERCENT_TOLERANCE = 0.01

---@param a ReadingSessionProgress | nil
---@param b ReadingSessionProgress | nil
---@return boolean
function ProgressReconciler.samePosition(a, b)
    if a == nil or b == nil then
        return a == b
    end

    if a.end_xpointer ~= nil and a.end_xpointer == b.end_xpointer then
        return true
    end

    -- Paged documents (PDF, CBZ, ...) have no xpointer, only pages.
    if a.end_xpointer == nil and b.end_xpointer == nil
        and a.end_page ~= nil and b.end_page ~= nil then
        return tonumber(a.end_page) == tonumber(b.end_page)
    end

    local a_percent = tonumber(a.end_progress)
    local b_percent = tonumber(b.end_progress)

    if a_percent == nil or b_percent == nil then
        return false
    end

    return math.abs(a_percent - b_percent) < ProgressReconciler.PERCENT_TOLERANCE
end

---@class ProgressBase
---@field local_side ReadingSessionProgress | nil agreed position as this device recorded it (nil: not captured yet)
---@field remote_side ReadingSessionProgress | nil agreed position as Grimmory stores it

---Devices paginate differently, so the same agreed spot can have a slightly
---different xpointer / percentage on each side. Comparing each side against
---its own representation avoids prompts bouncing between devices.
---@param local_progress ReadingSessionProgress | nil latest local position
---@param remote_progress ReadingSessionProgress | nil position on Grimmory
---@param base ProgressBase | nil last agreed position
---@return ProgressReconcileAction
function ProgressReconciler.decide(local_progress, remote_progress, base)
    local same = ProgressReconciler.samePosition

    if local_progress == nil and remote_progress == nil then
        return "none"
    end

    if remote_progress == nil then
        -- First device to read this book, or the remote record was reset.
        return "push"
    end

    if base == nil or (base.local_side == nil and base.remote_side == nil) then
        -- No agreed history yet (new device, or first run of this logic).
        if local_progress == nil then
            return "pull"
        end

        if same(local_progress, remote_progress) then
            return "adopt"
        end

        -- We cannot tell which side moved, so never overwrite silently.
        return "conflict"
    end

    local base_remote = base.remote_side or base.local_side
    local remote_changed = not same(remote_progress, base_remote)

    if local_progress == nil then
        return remote_changed and "pull" or "none"
    end

    -- An uncaptured local side (right after a pull) means "not moved"; the
    -- caller records the current local position as the base.
    local local_moved = base.local_side ~= nil and not same(local_progress, base.local_side)

    if not local_moved and not remote_changed then
        return "none"
    elseif local_moved and not remote_changed then
        return "push"
    elseif remote_changed and not local_moved then
        return "pull"
    elseif same(local_progress, remote_progress) then
        return "adopt"
    end

    return "conflict"
end

return ProgressReconciler
