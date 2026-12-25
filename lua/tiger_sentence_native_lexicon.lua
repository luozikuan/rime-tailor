local M = {}
local cache = require("tiger_sentence_cache")
local base_name = "tiger_sentence_base"
local extended_name = "tiger_sentence_extended"

-- Existing journal namespaces. These identify the charset, not a deployment.
local learning_modes = { base = "ff336d7d1f8b2a97", full = "968a82261e7c4598" }
local lengths = { 1, 2, 3, 4 }

local function load_dictionary(engine, name)
    local schema = Schema(name)
    local memory = assert(Memory(engine, schema, "translator"))
    assert(memory.dict and memory.dict.loaded, name .. " dictionary is not deployed")
    local reverse = assert(ReverseLookup(name), name .. " reverse dictionary is not deployed")
    return { memory = memory, reverse = reverse, schema = schema }
end

local function cached_dictionary(env, field, name)
    local dictionary = env[field]
    if dictionary == nil then
        local ok, result = pcall(load_dictionary, env.engine, name)
        dictionary = ok and result or false
        env[field] = dictionary
        if not ok and log then log.error("tiger_sentence: " .. tostring(result)) end
    end
    return dictionary
end

function M.index(env, full_charset, limit, ranks, whitelist, is_single_character)
    local base = cached_dictionary(env, "tiger_sentence_base_dictionary", base_name)
    local extended = full_charset and cached_dictionary(env, "tiger_sentence_extended_dictionary", extended_name)
    local max_code_len = lengths[#lengths]

    local function append_words(dictionary, code, words, seen)
        if not dictionary then return end
        local memory = dictionary.memory
        if memory:dict_lookup(code, false, 0) then
            for entry in memory:iter_dict() do
                if not seen[entry.text] then
                    words[#words + 1] = entry.text
                    seen[entry.text] = true
                end
            end
        end
    end

    local function words_by_code(code)
        if #code > max_code_len or not code:match("^[a-z]+$") then return end
        local words, seen = {}, {}
        append_words(base, code, words, seen)
        append_words(extended, code, words, seen)
        return #words > 0 and words or nil
    end

    local function choices(text)
        if not is_single_character(text) then return end
        local base_codes = base and base.reverse:lookup(text) or ""
        local extended_codes = extended and extended.reverse:lookup(text) or ""
        local codes = base_codes .. " " .. extended_codes
        local stem = extended_codes ~= "" and extended.reverse:lookup_stems(text) or ""
        if stem == "" and base_codes ~= "" then stem = base.reverse:lookup_stems(text) end
        local shortest, fallback, primary
        local sentence_count = 0
        for code in codes:gmatch("[a-z]+") do
            if #code <= max_code_len then
                if not shortest or #code < #shortest or (#code == #shortest and code < shortest) then
                    shortest = code
                end
                if code == stem and #code >= 2 then primary = code end
                if #code >= 2 then
                    sentence_count = sentence_count + 1
                    if not fallback or #code < #fallback then fallback = code end
                end
            end
        end
        if not shortest then return end
        -- An explicit stem takes priority. With multiple sentence codes and no
        -- stem, prefer the shortest code where this character ranks first.
        if not primary and sentence_count > 1 then
            local first
            for code in codes:gmatch("[a-z]+") do
                if #code >= 2 and #code <= max_code_len and (not first or #code < #first) and
                    (words_by_code(code) or {})[1] == text then
                    first = code
                end
            end
            primary = first
        end
        primary = primary or fallback
        if primary and #primary == #shortest then shortest = primary end
        return { shortest = shortest, primary = primary }
    end

    local function restricted(text)
        local rank = ranks and ranks[text]
        return rank ~= nil and rank <= limit and not whitelist[text]
    end

    local function lookup_candidates(code)
        local words = words_by_code(code)
        if not words then return end
        local result = {}
        for rank, text in ipairs(words) do
            local choice = choices(text)
            local limited = restricted(text)
            local primary = choice ~= nil and choice.primary == code
            local optimal = choice ~= nil and choice.shortest == code
            if #code == 1 or not choice or not limited or primary then
                result[#result + 1] = {
                    t = text, r = rank, optimal_single = optimal, primary_single = primary,
                    whole_single_reward_eligible = optimal or not limited
                }
            end
        end
        return #result > 0 and result or nil
    end

    -- Overlapping segments repeatedly read the same ranked candidate lists.
    local candidate_cache = cache.new(1024)
    local candidates = setmetatable({}, {
        __index = function(_, code)
            local result = candidate_cache.values[code]
            if result == nil then
                result = cache.put(candidate_cache, code, lookup_candidates(code) or false)
            end
            return result or nil
        end
    })

    local function completions(dictionary, prefix, limit, accept)
        if not dictionary then return end
        local memory = dictionary.memory
        if memory:dict_lookup(prefix, true, limit) then
            for entry in memory:iter_dict() do
                if entry.remaining_code_length > 0 then
                    local code = prefix .. entry.comment:sub(2)
                    if #code <= max_code_len and accept(code, entry.text) then return true end
                end
            end
        end
    end

    local function proper_prefix(prefix)
        if #prefix >= max_code_len or not prefix:match("^[a-z]+$") then return end
        local function eligible(code, text)
            local choice = restricted(text) and choices(text)
            return not choice or choice.primary == code
        end
        -- The exact match counts toward the expansion limit. Try the first
        -- completion before expanding a large prefix with many descendants.
        return completions(base, prefix, 2, eligible) or completions(extended, prefix, 2, eligible) or
            completions(base, prefix, 0, eligible) or completions(extended, prefix, 0, eligible)
    end

    local function materialize()
        local result, seen = {}, {}
        local function add(code)
            if not seen[code] then
                seen[code] = true
                result[code] = candidates[code]
            end
        end
        completions(base, "", 0, add)
        completions(extended, "", 0, add)
        return result
    end

    return {
        codes = candidates, materialize_codes = materialize,
        primary_codes = setmetatable({}, {
            __index = function(_, text)
                local choice = choices(text)
                return choice and choice.primary
            end
        }),
        proper_code_prefixes = setmetatable({}, {
            __index = function(_, prefix) return proper_prefix(prefix) end
        }),
        lengths = lengths, max_code_len = max_code_len, available = base ~= false,
        learning_rules = learning_modes[full_charset and "full" or "base"]
    }
end

function M.release(env)
    env.tiger_sentence_base_dictionary = nil
    env.tiger_sentence_extended_dictionary = nil
end

return M
