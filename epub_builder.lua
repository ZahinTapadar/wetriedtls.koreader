--[[--
Pure-Lua EPUB builder (uncompressed ZIP / STORE with CRC32) for Cyrisia.
Creates valid .epub files with embedded cover image, content.opf, toc.ncx,
and XHTML chapter files with zero external binary dependencies.
--]]--

local bit = require("bit")
local util = require("util")

local M = {}

local crc_table
local function initCrcTable()
    if crc_table then return end
    crc_table = {}
    for i = 0, 255 do
        local c = i
        for _j = 1, 8 do
            if bit.band(c, 1) ~= 0 then
                c = bit.bxor(bit.rshift(c, 1), 0xEDB88320)
            else
                c = bit.rshift(c, 1)
            end
        end
        crc_table[i] = c
    end
end

local function crc32(data)
    initCrcTable()
    local c = 0xFFFFFFFF
    for i = 1, #data do
        local b = string.byte(data, i)
        c = bit.bxor(bit.rshift(c, 8), crc_table[bit.band(bit.bxor(c, b), 0xFF)])
    end
    local res = bit.bxor(c, 0xFFFFFFFF)
    if res < 0 then res = res + 4294967296 end
    return res
end

local function u16(n)
    n = n % 65536
    return string.char(n % 256, math.floor(n / 256) % 256)
end

local function u32(n)
    n = n % 4294967296
    return string.char(
        n % 256,
        math.floor(n / 256) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 16777216) % 256
    )
end

local function writeZip(out_path, entries)
    local f, err = io.open(out_path, "wb")
    if not f then
        return false, err
    end

    local central = {}
    local offset = 0

    for _i, entry in ipairs(entries) do
        local name = entry.name
        local data = entry.data or ""
        local crc = crc32(data)
        local len = #data

        local lfh = table.concat({
            "PK\3\4",
            u16(20),
            u16(0),
            u16(0), -- STORE
            u16(0),
            u16(0x5421),
            u32(crc),
            u32(len),
            u32(len),
            u16(#name),
            u16(0),
            name,
        })
        f:write(lfh)
        f:write(data)

        local cdh = table.concat({
            "PK\1\2",
            u16(20),
            u16(20),
            u16(0),
            u16(0),
            u16(0),
            u16(0x5421),
            u32(crc),
            u32(len),
            u32(len),
            u16(#name),
            u16(0),
            u16(0),
            u16(0),
            u16(0),
            u32(0),
            u32(offset),
            name,
        })
        central[#central + 1] = cdh
        offset = offset + #lfh + len
    end

    local cd_data = table.concat(central)
    local eocd = table.concat({
        "PK\5\6",
        u16(0),
        u16(0),
        u16(#entries),
        u16(#entries),
        u32(#cd_data),
        u32(offset),
        u16(0),
    })
    f:write(cd_data)
    f:write(eocd)
    f:close()
    return true, nil
end

local function makeChapterXhtml(series_title, ch_title, article_html)
    -- Clean common HTML entities/void tags so XHTML parser is happy
    local body = (article_html or "")
        :gsub("<br%s*>", "<br />")
        :gsub("<hr%s*>", "<hr />")
        :gsub("&nbsp;", "&#160;")

    return table.concat({
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n",
        "<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\">\n",
        "<html xmlns=\"http://www.w3.org/1999/xhtml\" xml:lang=\"en\">\n",
        "<head>\n",
        "  <meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\" />\n",
        "  <title>", util.htmlEscape(ch_title), "</title>\n",
        "  <style type=\"text/css\">\n",
        "    body { font-family: serif; line-height: 1.5; margin: 1em; }\n",
        "    h1 { font-size: 1.3em; margin-bottom: 0.4em; }\n",
        "    .series { font-size: 0.85em; color: #555; margin-bottom: 1em; }\n",
        "    p { margin: 0.6em 0; }\n",
        "  </style>\n",
        "</head>\n",
        "<body>\n",
        "  <div class=\"series\">", util.htmlEscape(series_title), "</div>\n",
        "  <h1>", util.htmlEscape(ch_title), "</h1>\n",
        "  <hr />\n",
        body, "\n",
        "</body>\n",
        "</html>\n",
    })
end

--- Builds an EPUB file at `out_path`.
-- @param opts table { title, author, description, subjects, language, date, series, cover_data, cover_mime, cover_ext, chapters = { { title, html }, ... } }
function M.buildEpub(out_path, opts)
    local title = opts.title or "Cyrisia Novel"
    local author = opts.author or "Unknown"
    local language = opts.language or "en"
    local chapters = opts.chapters or {}
    local uid = "cyrisia-" .. tostring(os.time())

    local entries = {
        { name = "mimetype", data = "application/epub+zip" },
        {
            name = "META-INF/container.xml",
            data = table.concat({
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
                "<container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\">\n",
                "  <rootfiles>\n",
                "    <rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/>\n",
                "  </rootfiles>\n",
                "</container>\n",
            }),
        },
    }

    local manifest = {
        "    <item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/>",
    }
    local spine = {}
    local nav_points = {}
    local play_order = 1

    local has_cover = opts.cover_data and #opts.cover_data > 0
    if has_cover then
        local c_ext = opts.cover_ext or "webp"
        local c_mime = opts.cover_mime or "image/webp"
        local c_file = "cover." .. c_ext
        entries[#entries + 1] = { name = "OEBPS/" .. c_file, data = opts.cover_data }
        entries[#entries + 1] = {
            name = "OEBPS/cover.xhtml",
            data = table.concat({
                "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n",
                "<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\">\n",
                "<html xmlns=\"http://www.w3.org/1999/xhtml\">\n",
                "<head><title>Cover</title></head>\n",
                "<body style=\"margin:0;padding:0;text-align:center;\">\n",
                "  <img src=\"", c_file, "\" alt=\"Cover\" style=\"max-width:100%;max-height:100%;\"/>\n",
                "</body>\n",
                "</html>\n",
            }),
        }
        manifest[#manifest + 1] = string.format("    <item id=\"cover-image\" href=\"%s\" media-type=\"%s\"/>", c_file, c_mime)
        manifest[#manifest + 1] = "    <item id=\"cover\" href=\"cover.xhtml\" media-type=\"application/xhtml+xml\"/>"
        spine[#spine + 1] = "    <itemref idref=\"cover\"/>"
    end

    for idx, ch in ipairs(chapters) do
        local fname = string.format("ch%05d.xhtml", idx)
        local ch_id = string.format("ch%05d", idx)
        local ch_title = ch.title or ("Chapter " .. tostring(idx))
        entries[#entries + 1] = {
            name = "OEBPS/" .. fname,
            data = makeChapterXhtml(title, ch_title, ch.html),
        }
        manifest[#manifest + 1] = string.format("    <item id=\"%s\" href=\"%s\" media-type=\"application/xhtml+xml\"/>", ch_id, fname)
        spine[#spine + 1] = string.format("    <itemref idref=\"%s\"/>", ch_id)
        nav_points[#nav_points + 1] = table.concat({
            string.format("    <navPoint id=\"nav-%d\" playOrder=\"%d\">\n", play_order, play_order),
            "      <navLabel><text>", util.htmlEscape(ch_title), "</text></navLabel>\n",
            "      <content src=\"", fname, "\"/>\n",
            "    </navPoint>",
        })
        play_order = play_order + 1
    end

    local cover_meta = has_cover and "    <meta name=\"cover\" content=\"cover-image\"/>\n" or ""
    local series_meta = (opts.series and opts.series ~= "")
        and ("    <meta name=\"calibre:series\" content=\"" .. util.htmlEscape(opts.series) .. "\"/>\n") or ""
    local desc_meta = (opts.description and opts.description ~= "")
        and ("    <dc:description>" .. util.htmlEscape(opts.description) .. "</dc:description>\n") or ""
    local date_meta = (opts.date and opts.date ~= "")
        and ("    <dc:date>" .. util.htmlEscape(tostring(opts.date)) .. "</dc:date>\n") or ""
    local subject_lines = {}
    if type(opts.subjects) == "table" then
        for _i, subj in ipairs(opts.subjects) do
            if type(subj) == "string" and subj ~= "" then
                subject_lines[#subject_lines + 1] = "    <dc:subject>" .. util.htmlEscape(subj) .. "</dc:subject>\n"
            end
        end
    end
    local subjects_meta = table.concat(subject_lines)
    local guide = has_cover and "  <guide>\n    <reference type=\"cover\" title=\"Cover\" href=\"cover.xhtml\"/>\n  </guide>\n" or ""

    entries[#entries + 1] = {
        name = "OEBPS/content.opf",
        data = table.concat({
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n",
            "<package xmlns=\"http://www.idpf.org/2007/opf\" unique-identifier=\"BookId\" version=\"2.0\">\n",
            "  <metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:opf=\"http://www.idpf.org/2007/opf\">\n",
            "    <dc:title>", util.htmlEscape(title), "</dc:title>\n",
            "    <dc:creator opf:role=\"aut\">", util.htmlEscape(author), "</dc:creator>\n",
            "    <dc:language>", util.htmlEscape(language), "</dc:language>\n",
            "    <dc:identifier id=\"BookId\">", uid, "</dc:identifier>\n",
            desc_meta,
            date_meta,
            subjects_meta,
            series_meta,
            cover_meta,
            "  </metadata>\n",
            "  <manifest>\n",
            table.concat(manifest, "\n"), "\n",
            "  </manifest>\n",
            "  <spine toc=\"ncx\">\n",
            table.concat(spine, "\n"), "\n",
            "  </spine>\n",
            guide,
            "</package>\n",
        }),
    }

    entries[#entries + 1] = {
        name = "OEBPS/toc.ncx",
        data = table.concat({
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n",
            "<ncx xmlns=\"http://www.daisy.org/z3986/2005/ncx/\" version=\"2005-1\">\n",
            "  <head>\n",
            "    <meta name=\"dtb:uid\" content=\"", uid, "\"/>\n",
            "    <meta name=\"dtb:depth\" content=\"1\"/>\n",
            "    <meta name=\"dtb:totalPageCount\" content=\"0\"/>\n",
            "    <meta name=\"dtb:maxPageNumber\" content=\"0\"/>\n",
            "  </head>\n",
            "  <docTitle><text>", util.htmlEscape(title), "</text></docTitle>\n",
            "  <navMap>\n",
            table.concat(nav_points, "\n"), "\n",
            "  </navMap>\n",
            "</ncx>\n",
        }),
    }

    return writeZip(out_path, entries)
end

return M
