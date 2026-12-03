local M = {}

local byte, char = string.byte, string.char

local function u16(data, offset)
    local a, b = byte(data, offset, offset + 1)
    return a + b * 256
end

local function u32(data, offset)
    local a, b, c, d = byte(data, offset, offset + 3)
    return a + b * 256 + c * 65536 + d * 16777216
end

local function encode_u16(n)
    return char(n % 256, math.floor(n / 256))
end

local function encode_u32(n)
    return encode_u16(n % 65536) .. encode_u16(math.floor(n / 65536))
end

-- A node contains the child count, word byte length, sorted child IDs and
-- offsets, then its word records. Offsets are local to a first-syllable bucket.
local function pack_node(node, chunks, offset)
    local ids = {}
    for id in pairs(node) do
        if id ~= "words" then ids[#ids + 1] = id end
    end
    table.sort(ids)
    local edges = {}
    for i, id in ipairs(ids) do
        local child_offset
        child_offset, offset = pack_node(node[id], chunks, offset)
        edges[i] = encode_u16(id) .. encode_u32(child_offset)
    end
    local words = node.words and table.concat(node.words) or ""
    local data = encode_u16(#ids) .. encode_u32(#words) .. table.concat(edges) .. words
    chunks[#chunks + 1] = data
    return offset, offset + #data
end

local function pack_bucket(rows)
    local root = {}
    for _, row in ipairs(rows) do
        local last = u16(row, 1) + 2
        local node = root
        for offset = 5, last, 2 do
            local id = u16(row, offset)
            local child = node[id]
            if not child then
                child = {}
                node[id] = child
            end
            node = child
        end
        local words = node.words or {}
        node.words = words
        words[#words + 1] = row:sub(last + 1)
    end
    local chunks = {}
    local offset = pack_node(root, chunks, 1)
    return { data = table.concat(chunks), root = offset }
end

local function load_rows(lines, in_entries)
    local buckets, syllables = {}, {}
    local count, max_word_syllables = 0, 0
    local parts = {}
    for line in lines do
        if in_entries then
            local text, code, weight = line:match("^([^\t]+)\t([^\t]+)\t(%d+)%s*$")
            if text and not text:match("^#") and code:match("^[a-z0-5 ]+$") then
                local size = 0
                for part in code:gmatch("%S+") do
                    if not part:match("^[a-z]+[0-5]$") then
                        size = 0
                        break
                    end
                    size = size + 1
                    parts[size] = part
                end
                if size > 0 then
                    local encoded = {}
                    for i = 1, size do
                        local part = parts[i]
                        local entry = syllables[part]
                        if not entry then
                            count = count + 1
                            local spelling, tone = part:match("^([a-z]+)([0-5])$")
                            entry = { spelling = spelling, tone = tonumber(tone), id = count, bytes = encode_u16(count) }
                            syllables[part] = entry
                        end
                        encoded[i] = entry.bytes
                    end
                    local id = syllables[parts[1]].id
                    local rows = buckets[id] or {}
                    buckets[id] = rows
                    rows[#rows + 1] = encode_u16(size * 2) .. table.concat(encoded) .. weight .. "\t" .. text .. "\n"
                    max_word_syllables = math.max(max_word_syllables, size)
                end
            end
        elseif line:match("^%.%.%.%s*$") then
            in_entries = true
        end
    end
    if max_word_syllables == 0 then return end

    for id, rows in pairs(buckets) do
        buckets[id] = pack_bucket(rows)
    end
    return buckets, syllables, max_word_syllables
end

function M.load(path)
    local file = io.open(path, "r")
    if not file then return end
    local buckets, syllables, longest = load_rows(file:lines(), false)
    file:close()
    return buckets, syllables, longest
end

-- Reverse lookup needs only words starting with the marked syllable.
-- Search the source buffer in C and parse just those rows into a small trie.
function M.load_syllable(source, spelling)
    local prefix = "\t" .. spelling
    local offset = 1
    local function next_line()
        while true do
            local tab, last = source:find(prefix, offset, true)
            if not tab then return end
            offset = last + 1
            local tone = source:byte(offset)
            if tone and tone >= 48 and tone <= 53 then
                local first = tab - 1
                while first > 0 and source:byte(first) ~= 10 do first = first - 1 end
                offset = source:find("\n", offset, true) or (#source + 1)
                return source:sub(first + 1, offset - 1)
            end
        end
    end
    return load_rows(next_line, true)
end

function M.child(dictionary, data, node, id)
    if not data then
        local bucket = dictionary[id]
        if bucket then return bucket.data, bucket.root end
        return
    end

    local lo, hi = 0, u16(data, node) - 1
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        local offset = node + 6 + mid * 6
        local child_id = u16(data, offset)
        if child_id == id then return data, u32(data, offset + 2) end
        if child_id < id then lo = mid + 1 else hi = mid - 1 end
    end
end

function M.words(data, node)
    if not data then return function() end end
    local offset = node + 6 + u16(data, node) * 6
    local stop = offset + u32(data, node + 2)
    return function()
        if offset >= stop then return end
        local _, last, weight, text = data:find("(%d+)\t([^\n]+)\n", offset)
        offset = last + 1
        return text, tonumber(weight)
    end
end

return M
