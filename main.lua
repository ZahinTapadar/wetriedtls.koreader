--[[--
WeTriedTLS reader plugin for KOReader.
Fetches series and chapters from api.wetriedtls.com, saves clean HTML files
for offline/native CoolReader reading, and opens them directly in ReaderUI.
--]]--

local BD = require("ui/bidi")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local ReaderUI = require("apps/reader/readerui")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local https = require("ssl.https")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socketutil = require("socketutil")
local util = require("util")
local _ = require("gettext")
local EpubBuilder = require("epub_builder")

local API_BASE = "https://api.wetriedtls.com"
local DEFAULT_SERIES = {
    {
        slug = "the-forgotten-curse-knight",
        title = "The Forgotten Curse Knight",
    },
}

local WeTriedTLS = WidgetContainer:extend{
    name = "wetriedtls",
    is_doc_only = false,
}

local function ensureDir(path)
    if lfs.attributes(path, "mode") == "directory" then
        return true
    end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and lfs.attributes(parent, "mode") ~= "directory" then
        ensureDir(parent)
    end
    return lfs.mkdir(path)
end

local function sanitizeFilename(str)
    return (str or ""):gsub("[^%w%._%- ]", "_"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

local function httpGetJson(url)
    local response_body = {}
    socketutil:set_timeout(15, 30)
    local ok, code = https.request{
        url = url,
        method = "GET",
        headers = {
            ["User-Agent"] = "Mozilla/5.0 (compatible; KOReader-WeTriedTLS/1.0)",
            ["Accept"] = "application/json",
        },
        sink = ltn12.sink.table(response_body),
    }
    socketutil:reset_timeout()

    if not ok or tonumber(code) ~= 200 then
        return nil, string.format("HTTP error %s for %s", tostring(code or ok), url)
    end

    local body = table.concat(response_body)
    local decoded_ok, data = pcall(rapidjson.decode, body)
    if not decoded_ok or type(data) ~= "table" then
        return nil, "Failed to parse JSON response"
    end
    return data, nil
end

local function buildChapterHtml(series_title, chapter)
    local ch_name = chapter.chapter_name or chapter.chapter_slug or "Chapter"
    local ch_title = chapter.chapter_title
    local heading = ch_name
    if ch_title and ch_title ~= "" then
        heading = ch_name .. ": " .. ch_title
    end
    local content = chapter.chapter_content or ""
    return table.concat({
        "<!DOCTYPE html>\n",
        "<html lang=\"en\">\n",
        "<head>\n",
        "  <meta charset=\"utf-8\" />\n",
        "  <title>", util.htmlEscape(series_title .. " - " .. heading), "</title>\n",
        "  <style>\n",
        "    body { font-family: serif; line-height: 1.5; margin: 1em; }\n",
        "    h1 { font-size: 1.3em; margin-bottom: 0.2em; }\n",
        "    .series { font-size: 0.9em; color: #555; margin-bottom: 1.2em; }\n",
        "    p { margin: 0.6em 0; text-indent: 0; }\n",
        "  </style>\n",
        "</head>\n",
        "<body>\n",
        "  <div class=\"series\">", util.htmlEscape(series_title), "</div>\n",
        "  <h1>", util.htmlEscape(heading), "</h1>\n",
        "  <hr />\n",
        content, "\n",
        "</body>\n",
        "</html>\n",
    })
end

local function getDefaultDownloadRoot(subdir)
    local base = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if not base or base == "" then
        base = Device:isAndroid() and "/storage/emulated/0/Books" or "/mnt/us/documents"
    end
    return base:gsub("/+$", "") .. "/" .. subdir
end

function WeTriedTLS:init()
    self.settings_path = DataStorage:getSettingsDir() .. "/wetriedtls.lua"
    self.settings = LuaSettings:open(self.settings_path)
    if not self.settings:has("series_list") then
        self.settings:saveSetting("series_list", DEFAULT_SERIES)
        self.settings:flush()
    end
    self.download_root = self.settings:readSetting("download_root") or getDefaultDownloadRoot("WeTriedTLS")

    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function WeTriedTLS:onDispatcherRegisterActions()
    Dispatcher:registerAction("wetriedtls_open", {
        category = "none",
        event = "WeTriedTLSOpen",
        title = _("WeTriedTLS"),
        general = true,
    })
end

function WeTriedTLS:onWeTriedTLSOpen()
    self:openSeriesMenu()
    return true
end

function WeTriedTLS:addToMainMenu(menu_items)
    menu_items.wetriedtls = {
        text = _("WeTriedTLS"),
        sorting_hint = "search",
        callback = function()
            self:openSeriesMenu()
        end,
    }
end

function WeTriedTLS:getChapterFilePath(series_slug, ch)
    local dir = self.download_root .. "/" .. sanitizeFilename(series_slug)
    ensureDir(dir)
    local idx_num = tonumber(ch.index) or 0
    local prefix = string.format("%04d", math.floor(idx_num))
    local slug = sanitizeFilename(ch.chapter_slug or ch.chapter_name or "chapter")
    return dir .. "/" .. prefix .. "_" .. slug .. ".html"
end

function WeTriedTLS:isChapterDownloaded(series_slug, ch)
    local path = self:getChapterFilePath(series_slug, ch)
    local attr = lfs.attributes(path)
    return attr ~= nil and attr.mode == "file" and (attr.size or 0) > 0, path
end

function WeTriedTLS:downloadChapter(series_slug, series_title, ch)
    local is_dl, filepath = self:isChapterDownloaded(series_slug, ch)
    if is_dl then
        return filepath, nil
    end
    local url = string.format("%s/chapter/%s/%s", API_BASE, series_slug, ch.chapter_slug)
    local data, err = httpGetJson(url)
    if not data then
        return nil, err
    end
    local chapter = data.chapter
    if not chapter or not chapter.chapter_content or chapter.chapter_content == "" then
        return nil, data.message or _("Chapter content unavailable (may be locked/paid).")
    end

    local html = buildChapterHtml(series_title, chapter)
    local f, ferr = io.open(filepath, "wb")
    if not f then
        return nil, "Failed to write file: " .. tostring(ferr)
    end
    f:write(html)
    f:close()
    return filepath, nil
end

function WeTriedTLS:openChapter(series_slug, series_title, ch)
    local is_dl, existing_path = self:isChapterDownloaded(series_slug, ch)
    local function doOpen(filepath)
        local last_map = self.settings:readSetting("last_chapter") or {}
        last_map[series_slug] = ch.chapter_slug
        self.settings:saveSetting("last_chapter", last_map)
        self.settings:flush()

        if self.active_menu then
            UIManager:close(self.active_menu)
            self.active_menu = nil
        end
        if self.series_menu then
            UIManager:close(self.series_menu)
            self.series_menu = nil
        end
        ReaderUI:showReader(filepath)
    end

    if is_dl then
        doOpen(existing_path)
        return
    end

    NetworkMgr:runWhenOnline(function()
        local msg = InfoMessage:new{ text = _("Downloading chapter…") }
        UIManager:show(msg)
        UIManager:forceRePaint()

        local filepath, err = self:downloadChapter(series_slug, series_title, ch)
        UIManager:close(msg)

        if not filepath then
            UIManager:show(InfoMessage:new{
                text = _("Failed to load chapter:\n") .. tostring(err),
                timeout = 4,
            })
            return
        end
        doOpen(filepath)
    end)
end

function WeTriedTLS:fetchAllChapters(series_slug)
    local chapters = {}
    local page = 1
    while true do
        local url = string.format("%s/chapters/%s?page=%d&perPage=200&order=asc", API_BASE, series_slug, page)
        local data, err = httpGetJson(url)
        if not data then
            return nil, err
        end
        if type(data.data) == "table" then
            for _, ch in ipairs(data.data) do
                chapters[#chapters + 1] = ch
            end
        end
        local meta = data.meta or {}
        if not meta.last_page or page >= tonumber(meta.last_page) then
            break
        end
        page = page + 1
    end
    return chapters, nil
end

function WeTriedTLS:downloadBatch(series_slug, series_title, chapters, max_count)
    NetworkMgr:runWhenOnline(function()
        local missing = {}
        for _i, ch in ipairs(chapters) do
            if (tonumber(ch.price) or 0) == 0 and ch.public ~= false then
                local is_dl = self:isChapterDownloaded(series_slug, ch)
                if not is_dl then
                    missing[#missing + 1] = ch
                    if max_count and #missing >= max_count then
                        break
                    end
                end
            end
        end

        if #missing == 0 then
            UIManager:show(InfoMessage:new{
                text = _("All available chapters are already downloaded."),
                timeout = 3,
            })
            return
        end

        local ok_count = 0
        local fail_count = 0
        local progress = InfoMessage:new{
            text = string.format(_("Downloading %d chapters…"), #missing),
        }
        UIManager:show(progress)
        UIManager:forceRePaint()

        for _i, ch in ipairs(missing) do
            local fp, _e = self:downloadChapter(series_slug, series_title, ch)
            if fp then
                ok_count = ok_count + 1
            else
                fail_count = fail_count + 1
            end
        end

        UIManager:close(progress)
        UIManager:show(InfoMessage:new{
            text = string.format(_("Downloaded %d chapters (%d failed)."), ok_count, fail_count),
            timeout = 4,
        })
        self:showChaptersMenu(series_slug, series_title, chapters)
    end)
end

function WeTriedTLS:downloadEntireSeriesAsEpub(series_slug, series_title, chapters)
    NetworkMgr:runWhenOnline(function()
        local public_chs = {}
        for _i, ch in ipairs(chapters) do
            if (tonumber(ch.price) or 0) == 0 and ch.public ~= false then
                public_chs[#public_chs + 1] = ch
            end
        end
        if #public_chs == 0 then
            UIManager:show(InfoMessage:new{ text = _("No public chapters available."), timeout = 3 })
            return
        end

        local progress = InfoMessage:new{
            text = string.format(_("Downloading %d chapters for EPUB…"), #public_chs),
        }
        UIManager:show(progress)
        UIManager:forceRePaint()

        local epub_chapters = {}
        for idx, ch in ipairs(public_chs) do
            local fp = self:downloadChapter(series_slug, series_title, ch)
            if fp then
                local f = io.open(fp, "rb")
                if f then
                    local raw = f:read("*a")
                    f:close()
                    local body = raw:match("<hr%s*/>%s*(.-)%s*</body>") or raw
                    local ch_title = ch.chapter_name or ch.chapter_slug or ("Chapter " .. idx)
                    if ch.chapter_title and ch.chapter_title ~= "" then
                        ch_title = ch_title .. ": " .. ch.chapter_title
                    end
                    epub_chapters[#epub_chapters + 1] = {
                        title = ch_title,
                        html = body,
                    }
                end
            end
            if idx % 20 == 0 then
                UIManager:close(progress)
                progress = InfoMessage:new{
                    text = string.format(_("Downloaded %d / %d chapters…"), idx, #public_chs),
                }
                UIManager:show(progress)
                UIManager:forceRePaint()
            end
        end

        -- Fetch series metadata & cover thumbnail if available
        local cover_data, cover_ext, cover_mime
        local epub_author, epub_desc, epub_lang, epub_date
        local epub_subjects = {}
        local s_data = httpGetJson(API_BASE .. "/series/" .. series_slug)
        if s_data then
            if type(s_data.author) == "string" and s_data.author ~= "" then
                epub_author = s_data.author
            elseif type(s_data.authors) == "table" and s_data.authors[1] and s_data.authors[1].name then
                epub_author = s_data.authors[1].name
            end
            if type(s_data.description) == "string" and s_data.description ~= "" then
                epub_desc = s_data.description:gsub("<[^>]+>", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
            end
            if type(s_data.language) == "string" and s_data.language ~= "" then
                epub_lang = s_data.language
            end
            if s_data.release_year then
                epub_date = tostring(s_data.release_year)
            end
            if type(s_data.tags) == "table" then
                for _i, t in ipairs(s_data.tags) do
                    if type(t) == "table" and type(t.name) == "string" then
                        epub_subjects[#epub_subjects + 1] = t.name
                    end
                end
            end
            if s_data.thumbnail and s_data.thumbnail ~= "" then
                local c_body = {}
                socketutil:set_timeout(10, 20)
                local ok, code = https.request{
                    url = s_data.thumbnail,
                    method = "GET",
                    sink = ltn12.sink.table(c_body),
                }
                socketutil:reset_timeout()
                if ok and tonumber(code) == 200 then
                    cover_data = table.concat(c_body)
                    if s_data.thumbnail:match("%.jpe?g") then
                        cover_ext, cover_mime = "jpg", "image/jpeg"
                    elseif s_data.thumbnail:match("%.webp") then
                        cover_ext, cover_mime = "webp", "image/webp"
                    else
                        cover_ext, cover_mime = "png", "image/png"
                    end
                end
            end
        end

        ensureDir(self.download_root)
        local epub_path = self.download_root .. "/" .. sanitizeFilename(series_title) .. ".epub"
        local ok, berr = EpubBuilder.buildEpub(epub_path, {
            title = series_title,
            author = epub_author or "WeTriedTLS",
            description = epub_desc,
            subjects = epub_subjects,
            language = epub_lang or "en",
            date = epub_date,
            series = series_title,
            cover_data = cover_data,
            cover_ext = cover_ext,
            cover_mime = cover_mime,
            chapters = epub_chapters,
        })
        UIManager:close(progress)

        if not ok then
            UIManager:show(InfoMessage:new{
                text = _("Failed to build EPUB:\n") .. tostring(berr),
                timeout = 5,
            })
            return
        end

        UIManager:show(ConfirmBox:new{
            text = string.format(_("Built %s.epub (%d chapters) with cover!\n\nOpen it now?"),
                sanitizeFilename(series_title), #epub_chapters),
            ok_text = _("Read EPUB"),
            cancel_text = _("Stay Here"),
            ok_callback = function()
                if self.active_menu then
                    UIManager:close(self.active_menu)
                    self.active_menu = nil
                end
                if self.series_menu then
                    UIManager:close(self.series_menu)
                    self.series_menu = nil
                end
                ReaderUI:showReader(epub_path)
            end,
        })
    end)
end

function WeTriedTLS:showChaptersMenu(series_slug, series_title, chapters)
    local item_table = {}

    local last_map = self.settings:readSetting("last_chapter") or {}
    local last_slug = last_map[series_slug]
    local resume_ch = chapters[1]
    if last_slug then
        for _, ch in ipairs(chapters) do
            if ch.chapter_slug == last_slug then
                resume_ch = ch
                break
            end
        end
    end

    if resume_ch then
        local label = last_slug and _("Continue Reading: ") or _("Start Reading: ")
        item_table[#item_table + 1] = {
            text = label .. (resume_ch.chapter_name or resume_ch.chapter_slug),
            bold = true,
            callback = function()
                self:openChapter(series_slug, series_title, resume_ch)
            end,
        }
    end

    item_table[#item_table + 1] = {
        text = string.format(_("Download Entire Series as EPUB with Cover (%d total)"), #chapters),
        callback = function()
            self:downloadEntireSeriesAsEpub(series_slug, series_title, chapters)
        end,
    }

    item_table[#item_table + 1] = {
        text = _("Download Next 20 Missing Chapters"),
        callback = function()
            self:downloadBatch(series_slug, series_title, chapters, 20)
        end,
    }

    item_table[#item_table + 1] = {
        text = string.format(_("Download All Missing Chapters (%d total)"), #chapters),
        callback = function()
            self:downloadBatch(series_slug, series_title, chapters, nil)
        end,
    }

    for _, ch in ipairs(chapters) do
        local is_dl = self:isChapterDownloaded(series_slug, ch)
        local title_part = (ch.chapter_title and ch.chapter_title ~= "") and (" — " .. ch.chapter_title) or ""
        local lock_part = ((tonumber(ch.price) or 0) > 0 or ch.public == false) and " [Locked]" or ""
        local prefix = is_dl and "✓ " or ""
        item_table[#item_table + 1] = {
            text = prefix .. (ch.chapter_name or ch.chapter_slug) .. title_part .. lock_part,
            callback = function()
                self:openChapter(series_slug, series_title, ch)
            end,
        }
    end

    if self.active_menu then
        UIManager:close(self.active_menu)
    end
    self.active_menu = Menu:new{
        title = series_title,
        item_table = item_table,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuHold = function(_, item)
            return true
        end,
    }
    UIManager:show(self.active_menu)
end

function WeTriedTLS:openSeries(series)
    NetworkMgr:runWhenOnline(function()
        local msg = InfoMessage:new{ text = _("Fetching chapter list…") }
        UIManager:show(msg)
        UIManager:forceRePaint()

        local chapters, err = self:fetchAllChapters(series.slug)
        UIManager:close(msg)

        if not chapters then
            UIManager:show(InfoMessage:new{
                text = _("Failed to fetch chapters:\n") .. tostring(err),
                timeout = 4,
            })
            return
        end
        if #chapters == 0 then
            UIManager:show(InfoMessage:new{
                text = _("No chapters found for this series."),
                timeout = 3,
            })
            return
        end
        self:showChaptersMenu(series.slug, series.title or series.slug, chapters)
    end)
end

function WeTriedTLS:promptAddSeries()
    local dialog
    dialog = InputDialog:new{
        title = _("Add WeTriedTLS Series"),
        input = "",
        input_hint = "https://wetriedtls.com/series/...",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Add"),
                    is_enter_default = true,
                    callback = function()
                        local raw = dialog:getInputText() or ""
                        UIManager:close(dialog)
                        local slug = raw:match("wetriedtls%.com/series/([^/%?#%s]+)") or raw:match("^%s*([^/%?#%s]+)%s*$")
                        if not slug or slug == "" then
                            UIManager:show(InfoMessage:new{ text = _("Invalid series URL or slug."), timeout = 3 })
                            return
                        end
                        NetworkMgr:runWhenOnline(function()
                            local data, err = httpGetJson(API_BASE .. "/series/" .. slug)
                            if not data or not data.series_slug then
                                UIManager:show(InfoMessage:new{
                                    text = _("Could not find series:\n") .. tostring(err or "Unknown error"),
                                    timeout = 4,
                                })
                                return
                            end
                            local list = self.settings:readSetting("series_list") or {}
                            for _, s in ipairs(list) do
                                if s.slug == data.series_slug then
                                    self:openSeriesMenu()
                                    return
                                end
                            end
                            list[#list + 1] = {
                                slug = data.series_slug,
                                title = data.title or data.series_slug,
                            }
                            self.settings:saveSetting("series_list", list)
                            self.settings:flush()
                            self:openSeriesMenu()
                        end)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function WeTriedTLS:openSeriesMenu()
    local list = self.settings:readSetting("series_list") or DEFAULT_SERIES
    local item_table = {}
    for _, s in ipairs(list) do
        item_table[#item_table + 1] = {
            text = s.title or s.slug,
            callback = function()
                self:openSeries(s)
            end,
        }
    end
    item_table[#item_table + 1] = {
        text = _("+ Add Series by URL / Slug"),
        callback = function()
            self:promptAddSeries()
        end,
    }

    if self.series_menu then
        UIManager:close(self.series_menu)
    end
    self.series_menu = Menu:new{
        title = _("WeTriedTLS"),
        item_table = item_table,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
    }
    UIManager:show(self.series_menu)
end

return WeTriedTLS
