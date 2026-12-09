local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local util = require("util")
local md5 = require("ffi/sha2").md5

local GrimmoryLogger = require("grimmory/logger")
local ProgressReconciler = require("grimmory/reading/progress_reconciler")

local logger = GrimmoryLogger:new()

---@class ReadingProgressManager
---@field ui any
---@field api GrimmoryAPI
---@field repository GrimmoryLocalRepository
---@field settings GrimmorySettings
---@field reading_recorder ReadingRecorder
---@field doc_metadata DocMetadata
---@field private koreader_auth_id string | nil
---@field private koreader_auth_secret_md5 string | nil
local ReadingProgressManager = {}

function ReadingProgressManager:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

---@class ProgressReconcileResult
---@field action ProgressReconcileAction
---@field book_id integer
---@field book_path string
---@field local_progress ReadingSessionProgress | nil
---@field remote_progress ReadingSessionProgress | nil

---Compare local and remote progress against the last agreed position.
---@param book_path string
---@return boolean ok false when Grimmory could not be reached
---@return ProgressReconcileResult | nil result
function ReadingProgressManager:reconcile(book_path)
    local book_ok, book_id = self.repository:upsertBook(book_path)

    if not book_ok or book_id == nil then
        return false, nil
    end

    local remote_ok, remote_progress = self:getRemoteProgressForBook(book_path)

    if not remote_ok then
        -- Never decide anything (especially never push) blind.
        return false, nil
    end

    -- Include events from this very second (e.g. the session start that
    -- was just recorded when the book opened or the device woke).
    local _, local_progress = self.repository:getReadingProgress(book_id, os.time() + 1)
    local base_ok, base = self.repository:getProgressBase(book_id)

    if not base_ok then
        return false, nil
    end

    local action = ProgressReconciler.decide(local_progress, remote_progress, base)

    logger:dbg("Progress reconcile for", book_path, "->", action)

    if action == "adopt" or action == "none" then
        -- In agreement: record both sides (also captures a local side that
        -- was left unknown after a pull).
        self.repository:setProgressBase(book_id, local_progress, remote_progress)
    end

    return true, {
        action = action,
        book_id = book_id,
        book_path = book_path,
        local_progress = local_progress,
        remote_progress = remote_progress,
    }
end

---The user chose the remote position for the open book.
---@param result ProgressReconcileResult
function ReadingProgressManager:acceptRemoteProgress(result)
    -- The local side is unknown until the reader has moved there.
    self.repository:setProgressBase(result.book_id, nil, result.remote_progress)
    self:applyProgress(result.remote_progress)

    -- Capture where this device actually landed (its pagination differs
    -- from the other device's) once the jump has rendered, so reading on
    -- from here counts as a local move and gets pushed.
    UIManager:scheduleIn(1, function()
        local position = self:getOpenBookPosition(result.book_path)

        if position then
            self.repository:setProgressBase(result.book_id, position, result.remote_progress)
        end
    end)
end

---Current position of the open book, in the same shape as local history.
---@param book_path string
---@return ReadingSessionProgress | nil
function ReadingProgressManager:getOpenBookPosition(book_path)
    local recorder = self.reading_recorder

    if recorder:getOpenBookPath() ~= book_path then
        return nil
    end

    local page = recorder:getOpenBookCurrentPage()
    local page_count = recorder:getOpenBookTotalPages()

    return {
        end_page = page,
        end_progress = page_count > 0 and (page / page_count) * 100 or 0,
        end_xpointer = recorder:getOpenBookXPointer(),
    }
end

---The user chose to keep this device's position. Recording the remote
---position as the base makes the local position count as "moved", so the
---next sync pushes it.
---@param result ProgressReconcileResult
function ReadingProgressManager:keepLocalProgress(result)
    self.repository:setProgressBase(result.book_id, result.remote_progress, result.remote_progress)
    -- Make sure the book is picked up by the next sync's pending check.
    self.repository:updateBookSyncTimestamp(result.book_id, "progress", 0)
end

---Apply remote progress to a book that is not open. Open books are
---handled in the UI process, which can prompt the user.
---@param book_path string
function ReadingProgressManager:pullProgressForClosedBook(book_path)
    if self.ui and self.ui.document and self.ui.document.file == book_path then
        logger:dbg("Book is open, leaving progress for the reader to reconcile:", book_path)
        return
    end

    local ok, result = self:reconcile(book_path)

    if not ok or result == nil or result.action ~= "pull" then
        return
    end

    self.doc_metadata:setProgress(
        book_path,
        result.remote_progress.end_progress,
        result.remote_progress.end_xpointer,
        result.remote_progress.end_page
    )

    -- Local side is captured the next time the book is opened.
    self.repository:setProgressBase(result.book_id, nil, result.remote_progress)

    -- Local reading history still points at the old position until the
    -- book is opened again; stop the next sync from pushing it.
    local end_time = result.local_progress and result.local_progress.end_time or os.time()
    self.repository:updateBookSyncTimestamp(result.book_id, "progress", end_time)
end

---@private
---@return string | nil koreader_auth_id
---@return string | nil koreader_auth_secret_md5
function ReadingProgressManager:getCredentials()
    if self.koreader_auth_id and self.koreader_auth_secret_md5 then
        return self.koreader_auth_id, self.koreader_auth_secret_md5
    end

    local sync_ok, sync_enabled = self.api:getKoreaderSync()

    if not sync_ok then
        logger:err("Could not read sync status")
        return nil, nil
    end

    if not sync_enabled then
        -- If sync isn't enabled, let's try to enable it.
        local ok = self.api:setKoreaderSync(true)

        if not ok then
            logger:err("Failed to set koreader sync status")
            return nil, nil
        end
    end

    -- Get recent progress records
    local credentials_ok, koreader_auth_id, koreader_auth_secret = self.api:getKoreaderCredentials()

    if not credentials_ok then
        logger:err("Failed to get koreader sync credentials")
        return nil, nil
    end

    local koreader_auth_secret_md5 = md5(koreader_auth_secret)

    self.koreader_auth_id = koreader_auth_id
    self.koreader_auth_secret_md5 = koreader_auth_secret_md5

    return koreader_auth_id, koreader_auth_secret_md5
end

---@param progress ReadingSessionProgress
function ReadingProgressManager:pushRemoteProgress(progress)
    local koreader_auth_id, koreader_auth_secret = self:getCredentials()

    if koreader_auth_id == nil or koreader_auth_secret == nil then
        logger:dbg("Skipping progress push because no credentials")
        return
    end

    local device_name = self.settings:getDeviceName()
    local device_id = self.settings:getDeviceId()

    local ok, result = self.api:pushReadingProgress(
        koreader_auth_id,
        koreader_auth_secret,
        device_name,
        device_id,
        progress.book_md5,
        progress.end_time,
        progress.end_progress / 100,
        progress.end_xpointer or progress.end_page
    )

    if not ok then
        self.koreader_auth_id = nil
        self.koreader_auth_secret_md5 = nil
    end

    return ok, result
end

---@return boolean ok false when the request failed (unreachable, auth, ...)
---@return ReadingSessionProgress | nil progress nil when Grimmory has none
function ReadingProgressManager:getRemoteProgressForBook(book_path)
    local koreader_auth_id, koreader_auth_secret = self:getCredentials()

    if koreader_auth_id == nil or koreader_auth_secret == nil then
        logger:dbg("Skipping progress pull because no credentials")
        return false, nil
    end

    local partial_md5 = util.partialMD5(book_path)
    if partial_md5 == nil then
        return false, nil
    end

    local ok, progress = self.api:getReadingProgress(
        koreader_auth_id,
        koreader_auth_secret,
        partial_md5
    )

    if not ok or type(progress) == "string" then
        self.koreader_auth_id = nil
        self.koreader_auth_secret_md5 = nil

        logger:err("Failed to get progress")
        return false, nil
    end

    if progress == nil then
        -- There's just no progress
        return true, nil
    end

    if type(progress.percentage) ~= "number" then
        -- This is sometimes a `json.util.null` - perhaps if the record
        -- exists but has been reset?  The value is `null` in the JSON
        return true, nil
    end

    local xpointer = nil
    local page = tonumber(progress.progress, 10)

    if page == nil then
        xpointer = progress.progress
    end

    ---@type ReadingSessionProgress
    local source_progress = {
        book_path = book_path,
        book_md5 = progress.document,
        end_time = progress.timestamp,
        end_progress = progress.percentage * 100,
        end_page = page,
        end_xpointer = xpointer,
        source_name = progress.device or "Unknown Device",
        source_id = progress.device_id or "",
    }

    return true, source_progress
end

---@param progress ReadingSessionProgress
function ReadingProgressManager:applyProgress(progress)
    -- If book path is the currently open book, use the go to command
    -- DocMetadata -> "last_xpointer" to progress
    if self.ui.document and progress.book_path == self.ui.document.file then
        self.reading_recorder:onSessionEnd()

        if self.ui.document.info.has_pages then
            if progress.end_page then
                self.ui:handleEvent(Event:new("GotoPage", tonumber(progress.end_page)))
                return
            end
        else
            if progress.end_xpointer then
                self.ui:handleEvent(Event:new("GotoXPointer", progress.end_xpointer))
                return
            end
        end

        self.ui:handleEvent(Event:new("GoToPercent", tonumber(progress.end_progress)))
    else
        -- Write doc metadata
        self.doc_metadata:setProgress(
            progress.book_path,
            progress.end_progress,
            progress.end_xpointer,
            progress.end_page
        )
    end
end

return ReadingProgressManager
