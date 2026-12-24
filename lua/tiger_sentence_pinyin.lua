-- Each marker introduces exactly one syllable. Consecutive marked syllables
-- can traverse a dictionary word together, preserving rare word candidates
-- that a character-only beam may prune before the second syllable arrives.
local dictionary = require("pinyin_sentence_dictionary")
local show_syllable = require("pinyin_display")
local M = {}
local cache = require("tiger_sentence_cache")
local roots = cache.new(32)
local source
local available = {}
local tones = { ["7"]=1, ["8"]=2, ["9"]=3, ["0"]=4 }
local max_syllable_length = 0

function M.format_preedit(preedit)
    return (preedit:gsub("`([a-z]+)([7890])", function(spelling, digit)
        return "`" .. show_syllable(spelling, tones[digit])
    end))
end

local function root_for(spelling)
    local root = roots.values[spelling]
    if root ~= nil then return root end
    local buckets, syllables = dictionary.load_syllable(source, spelling)
    if not buckets then return cache.put(roots, spelling, false) end
    root = {buckets=buckets, spellings={}}
    for _, entry in pairs(syllables) do
        local list = root.spellings[entry.spelling] or {}
        root.spellings[entry.spelling] = list
        list[#list + 1] = entry
    end
    return cache.put(roots, spelling, root)
end

function M.edges(raw, start, read_data_file)
    if not source then
        source = read_data_file("pinyin.dict.yaml") or ""
        for spelling in source:gmatch("([a-z]+)[0-5]") do
            if not available[spelling] then
                available[spelling] = true
                max_syllable_length = math.max(max_syllable_length, #spelling)
            end
        end
    end
    local groups, lengths = {}, {}
    local function visit(marker, data, node, count, display, spellings, root)
        local letters = raw:match("^([a-z]+)", marker + 1) or ""
        for size = 1, math.min(max_syllable_length, #letters) do
            local typed = letters:sub(1, size)
            local stop = marker + size
            local tone = tones[raw:sub(stop+1, stop+1)]
            if tone then stop = stop + 1 end
            local function extend(spelling)
                if not available[spelling] then return end
                local index = root or root_for(spelling)
                if not index then return end
                local segment = "`" .. spelling .. (tone and raw:sub(stop,stop) or "")
                local label = display == "" and segment or display .. " " .. segment
                for _, reading in ipairs(index.spellings[spelling] or {}) do
                    if not tone or tone == reading.tone then
                        local next_data, next_node = dictionary.child(index.buckets, data, node, reading.id)
                        if next_data then
                            local next_spellings = {table.unpack(spellings)}
                            next_spellings[count] = reading.spelling
                            for word, weight in dictionary.words(next_data, next_node) do
                                if utf8.len(word) == count then
                                    local length = stop - start + 1
                                    local group = groups[length]
                                    if not group then
                                        group = {}
                                        groups[length] = group
                                        lengths[#lengths + 1] = length
                                    end
                                    local previous = group[word]
                                    if not previous or previous.weight < weight then
                                        group[word] = {t=word, r=1, weight=weight, display=label,
                                            spellings=next_spellings}
                                    end
                                end
                            end
                            if raw:sub(stop+1,stop+1) == "`" then
                                visit(stop+1, next_data, next_node, count+1, label, next_spellings, index)
                            end
                        end
                    end
                end
            end
            extend(typed)
            -- Keep standard ju readings alongside the requested ju -> yu spelling.
            if typed == "ju" then extend("yu") end
        end
    end
    visit(start, nil, nil, 1, "", {})
    table.sort(lengths)
    for _, length in ipairs(lengths) do
        local list = {}
        for _, candidate in pairs(groups[length]) do list[#list+1] = candidate end
        table.sort(list, function(a,b)
            if a.weight ~= b.weight then return a.weight > b.weight end
            return a.t < b.t
        end)
        for rank, candidate in ipairs(list) do
            candidate.r = rank
            candidate._log_rank = math.log(rank)
        end
        groups[length] = list
    end
    return groups, lengths
end
-- A dictionary word can reach back across adjacent marked syllables, but
-- never across a longer stretch of shape code. Keep append-only decoding
-- local once the user has returned to shape input.
function M.rewind(old_raw, max_shape_length, selector_length)
    local first = #old_raw + 1 - max_shape_length - selector_length
    local run, last
    for marker in old_raw:gmatch("()`") do
        if not last or marker - last > max_syllable_length + 2 then run = marker end
        last = marker
    end
    if last and #old_raw - last <= max_syllable_length + 1 + selector_length then
        first = math.min(first, run - 1)
    end
    return first
end
-- Walk the chosen path in display order. A marked dictionary edge can emit
-- several characters, and different candidates can segment the same raw input differently.
function M.comment(spellings, codes, raw, path, committed_length)
    local parts = {}
    local function collect(edge)
        if not edge or not edge.previous or edge.raw_length <= committed_length then return end
        collect(edge.previous)
        local start = edge.previous.raw_length + 1
        if raw:sub(start, start) == "`" then
            for _, char in ipairs(edge.edge_chars) do
                local spelling = spellings[char]
                local code = codes[char]
                if spelling and code then
                    parts[#parts + 1] = "〔" .. spelling .. " " .. code .. "〕"
                elseif spelling or code then
                    parts[#parts + 1] = "〔" .. (spelling or code) .. "〕"
                end
            end
        end
    end
    collect(path)
    return table.concat(parts)
end

return M
