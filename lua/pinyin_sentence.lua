local reader = require("tiger_sentence_ngram").new()
local supplement = require("sentence_supplement")
local learning = require("sentence_learning")
local dictionary_reader = require("pinyin_sentence_dictionary")
local key_correction = require("tiger_sentence_correction")
local neighbors = key_correction.neighbors

local M = {}
local default_algebra = {
    "derive/^([nl])ve/$1ue/", "derive/^([jqxy])u/$1v/",
    "derive/^([a-z]+)[0-5]$/$1/", "erase/^.*[05]$/", "xlit/1234/7890/",
}
local beam_width = 16
local correction_beam_width = 6
local correction_seed_limit = 8
local correction_homophone_limit = 12
local correction_cost = 6
local correction_option = "pinyin_sentence_key_correction"
local homophone_limit = 32
local single_candidate_confidence = 0.90
local decode_heap_threshold_kib = 18 * 1024
local decode_heap_growth_kib = 4 * 1024
local early_commit_option = "pinyin_sentence_early_commit"
local proposal_property = "pinyin_sentence_early_proposal"
local history_property = "pinyin_sentence_history"
local syllables_property = "pinyin_sentence_syllables"
local shared_learning_name = "pinyin-learning"
local shared_learning_mode = "拼音整句|音节版=1"
local utf8_char = "[\0-\127\194-\244][\128-\191]*"
local early_strong_share = 0.995
local early_stable_share = 0.98
local early_retained_keys = 4

local show_syllable = require("pinyin_display")

local function contains(keys, key)
    return key ~= "" and keys:find(key, 1, true) ~= nil
end

local function load_spellings(rules, syllables, neutral_tone_aliases)
    local projections, codes, prefixes, max_length = {}, {}, {}, 0
    for _, rule in ipairs(rules) do
        local kind = rule:match("^%a+")
        local projection = Projection()
        assert(projection:load({rule}), "invalid spelling rule: " .. rule)
        projections[#projections + 1] = {
            value = projection,
            keep = kind == "derive" or kind == "fuzz" or kind == "abbrev",
            abbreviated = kind == "abbrev",
        }
    end
    local function project(original)
        local variants = {[original] = 0}
        for _, rule in ipairs(projections) do
            local next_variants = {}
            for code, penalty in pairs(variants) do
                local result = rule.value:apply(code, true)
                if rule.keep then
                    next_variants[code] = math.min(next_variants[code] or penalty, penalty)
                end
                if result ~= "" then
                    local cost = (rule.abbreviated and result ~= code) and 1 or penalty
                    next_variants[result] = math.min(next_variants[result] or cost, cost)
                end
            end
            variants = next_variants
        end
        return variants
    end
    for original, syllable in pairs(syllables) do
        local variants = project(original)
        if neutral_tone_aliases and (syllable.tone == 0 or syllable.tone == 5) then
            -- Only inherit codes shared by two tones, never their tone keys.
            local first, second = project(syllable.spelling .. "1"), project(syllable.spelling .. "2")
            for code, penalty in pairs(first) do
                if second[code] and variants[code] == nil then
                    variants[code] = math.max(penalty, second[code])
                end
            end
        end
        for code, penalty in pairs(variants) do
            local entries = codes[code] or {}
            entries[#entries + 1] = {spelling = syllable.spelling, tone = syllable.tone, id = syllable.id, penalty = penalty}
            codes[code] = entries
            max_length = math.max(max_length, #code)
        end
    end
    for code, entries in pairs(codes) do
        for length = 1, #code - 1 do
            local prefix = code:sub(1, length)
            local matches = prefixes[prefix] or {}
            prefixes[prefix] = matches
            for _, entry in ipairs(entries) do
                if entry.penalty == 0 then matches[entry.spelling .. entry.tone] = entry end
            end
        end
    end
    return codes, prefixes, max_length
end

local function syllable_options(input, start, resources, correct)
    local options = {}
    for stop = start, math.min(#input, start + resources.max_code_length - 1) do
        if contains(resources.delimiters, input:sub(stop, stop)) then break end
        local code = input:sub(start, stop)
        local next_key = input:sub(stop + 1, stop + 1)
        local separator = contains(resources.delimiters, next_key)
        if not contains(resources.finals, next_key) then
            local last = stop + (separator and 1 or 0)
            local suffix = separator and last == #input and next_key or ""
            local function add(spelling, corrected)
                local entries = resources.codes[spelling]
                if entries then
                    options[#options + 1] = {
                        entries = entries, last = last, display = spelling .. suffix, corrected = corrected,
                    }
                end
            end
            add(code, false)
            if correct then
                for i = 1, #code do
                    for _, key in ipairs(neighbors[code:sub(i, i)] or {}) do
                        add(code:sub(1, i - 1) .. key .. code:sub(i + 1), true)
                    end
                end
            end
        end
        if separator then break end
    end
    return options
end

local function word_edges(root, options, start, stable, tail, target)
    local matches, corrections = {}, {}

    local function add_words(data, node, last, preedit, reading, penalty, corrected)
        local group = corrected and corrections or matches
        for text, weight in dictionary_reader.words(data, node) do
            if target and target:sub(1, #text) ~= text then goto continue end
            local words = group[last]
            if not words then
                words = {}
                group[last] = words
            end
            local key = text .. "\0" .. reading
            local previous = words[key]
            if not previous or penalty < previous.penalty or (penalty == previous.penalty
                and (weight > previous.weight or (weight == previous.weight and (preedit < previous.preedit
                    or (preedit == previous.preedit and reading < previous.reading))))) then
                words[key] = {text = text, weight = weight, preedit = preedit, reading = reading, penalty = penalty}
            end
            ::continue::
        end
    end

    local function visit(data, node, last, preedit, reading, penalty, corrected)
        if tail then
            if last == tail.start then
                local display = preedit == "" and tail.prefix or preedit .. " " .. tail.prefix
                for _, entry in pairs(tail.entries) do
                    local child_data, child = dictionary_reader.child(root, data, node, entry.id)
                    if child then add_words(child_data, child, tail.finish, display, reading .. entry.spelling .. "'", penalty) end
                end
                return
            end
        elseif data and last > stable then
            add_words(data, node, last, preedit, reading, penalty, corrected)
        end
        for _, syllable in ipairs(options[last + 1] or {}) do
            if corrected and syllable.corrected then goto continue end
            local display = preedit == "" and syllable.display or preedit .. " " .. syllable.display
            for _, entry in ipairs(syllable.entries) do
                local child_data, child = dictionary_reader.child(root, data, node, entry.id)
                if child and (not syllable.corrected or entry.penalty == 0) then
                    visit(child_data, child, syllable.last, display, reading .. entry.spelling .. "'",
                        penalty + entry.penalty, corrected or syllable.corrected)
                end
            end
            ::continue::
        end
    end

    visit(nil, nil, start - 1, "", "", 0)
    local edges = {}
    local function append_edges(group, corrected)
        for last, words in pairs(group) do
            local entries = {}
            for _, entry in pairs(words) do entries[#entries + 1] = entry end
            table.sort(entries, function(a, b)
                if a.penalty ~= b.penalty then return a.penalty < b.penalty end
                if a.weight ~= b.weight then return a.weight > b.weight end
                if a.text ~= b.text then return a.text < b.text end
                return a.reading < b.reading
            end)
            local limit = corrected and correction_homophone_limit or homophone_limit
            for index = 1, target and #entries or math.min(limit, #entries) do
                local entry = entries[index]
                local chars = {}
                for char in entry.text:gmatch(utf8_char) do
                    chars[#chars + 1] = char
                end
                local spellings = {}
                for spelling in entry.reading:gmatch("([^']+)'") do
                    spellings[#spellings + 1] = spelling
                end
                edges[#edges + 1] = {
                    last = last, text = entry.text, chars = chars,
                    spellings = #spellings == #chars and spellings or nil,
                    preedit = entry.preedit, reading = entry.reading,
                    abbreviated = entry.penalty > 0, corrected = corrected,
                    prior = 0.35 * math.log((1 + entry.weight) / (1 + entries[1].weight)) - 1 - 4 * entry.penalty,
                }
            end
        end
    end
    append_edges(matches, false)
    append_edges(corrections, true)
    return edges
end

local function higher_score(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.text ~= b.text then return a.text < b.text end
    return a.preedit < b.preedit
end

local function score_edge(state, edge, resources)
    local model, matcher = resources.model, resources.supplement
    local a, b, c, d, count = state.a, state.b, state.c, state.d, state.count
    local match_state, reward = state.match_state, state.reward
    local score = state.score + edge.prior
    for i, char in ipairs(edge.chars) do
        if model then
            local logp
            logp, a, b, c, d, count = model.step(a, b, c, d, count, char,
                edge.spellings and edge.spellings[i])
            score = score + logp
        end
        if matcher.count > 0 then
            local bonus
            match_state, bonus = supplement.advance(matcher, match_state, char)
            score, reward = score + bonus, reward + bonus
        end
    end
    return score, match_state, reward, a, b, c, d, count
end

-- Long inputs can read and evict several model pages within one translation.
-- Leave the host GC policy intact and reclaim discarded pages between beams.
local function reclaim_decode_heap(env)
    if collectgarbage("count") <= (env.decode_heap_threshold or decode_heap_threshold_kib) then return end
    collectgarbage("collect")
    env.decode_heap_threshold = math.max(decode_heap_threshold_kib, collectgarbage("count") + decode_heap_growth_kib)
end

local function decode(input, resources, history, track_prefixes, env, correct)
    local root, model = resources.dictionary, resources.model
    local cached, live_learning = env.decode_cache, env.learning
    local learning_index = live_learning and live_learning.store.index
    local has_learning = learning_index and #learning_index.codes > 0
    local track_paths = track_prefixes or live_learning
    local stable = -1
    if cached and cached.history == history and cached.track_prefixes == track_prefixes
        and cached.learning_index == learning_index and cached.correct == correct then
        local shared = 0
        local limit = math.min(#input, #cached.input)
        while shared < limit and input:byte(shared + 1) == cached.input:byte(shared + 1) do
            shared = shared + 1
        end
        if shared == #input and shared == #cached.input then
            return cached.candidates, cached.consumed, cached
        end
        -- Leave one shared key for lookahead. A following apostrophe can
        -- move a word edge, and the display preserves a trailing apostrophe.
        stable = shared - 2
    end

    local first = math.max(0, stable + 1 - resources.max_word_span)
    local options = {}
    for position = first + 1, #input do
        options[position] = syllable_options(input, position, resources, correct)
    end

    local start = {
        text = "", preedit = "", reading = "", score = 0, match_state = 1, reward = 0,
        a = model and model.bos_id, b = 0, c = 0, d = 0, count = 1,
    }
    if history then
        for char in history:gmatch(utf8_char) do
            if model then
                local _
                _, start.a, start.b, start.c, start.d, start.count =
                    model.step(start.a, start.b, start.c, start.d, start.count, char)
            end
            start.match_state = supplement.advance(resources.supplement, start.match_state, char)
        end
    end
    local states = { [0] = { [""] = start } }
    local beams, corrected_beams = {}, {}
    local candidates, consumed = {}, 0
    if stable >= 0 then
        -- The retained beams hold original scores without the sentence-end bonus.
        for last = 0, stable do
            local beam = cached.beams[last]
            beams[last] = beam
            corrected_beams[last] = cached.corrected_beams[last]
            if beam and last > 0 then candidates, consumed = beam, last end
        end
    end
    for last = first, #input do
        local beam = beams[last]
        local corrected_beam = corrected_beams[last]
        if last > stable and states[last] then
            beam, corrected_beam = {}, {}
            for _, state in pairs(states[last]) do
                local group = state.corrected and corrected_beam or beam
                group[#group + 1] = state
            end
            states[last] = nil
            if #beam > 0 then
                table.sort(beam, higher_score)
                beams[last] = beam
            else
                beam = nil
            end
            if #corrected_beam > 0 then
                table.sort(corrected_beam, higher_score)
                if last < #input then
                    for index = #corrected_beam, correction_beam_width + 1, -1 do
                        corrected_beam[index] = nil
                    end
                end
                corrected_beams[last] = corrected_beam
            else
                corrected_beam = nil
            end
        end
        if beam and last > 0 then candidates, consumed = beam, last end
        if (beam or corrected_beam) and last < #input then
            -- Limit partial paths at each input boundary before scoring their continuations.
            local edges = word_edges(root, options, last + 1, stable)
            local function extend(group, limit)
                for index = 1, math.min(limit, #group) do
                    reclaim_decode_heap(env)
                    local state = group[index]
                    for _, edge in ipairs(edges) do
                        if edge.corrected and (state.corrected or index > correction_seed_limit) then goto continue end
                        local corrected = state.corrected or edge.corrected
                        local score, match_state, reward, a, b, c, d, count = score_edge(state, edge, resources)
                        local text = state.text .. edge.text
                        local reading = live_learning and (state.reading .. edge.reading)
                        local learned = 0
                        if edge.corrected then
                            -- Learning entries refer to exact raw spellings.
                            score = score - correction_cost - (state.learning_score or 0)
                        elseif has_learning and not corrected then
                            learned = learning.reward(learning_index, live_learning.mode, input,
                                text, edge.last, state, true, reading)
                            score = score + learned - (state.learning_score or 0)
                        end
                        local next_states = states[edge.last] or {}
                        states[edge.last] = next_states
                        local key = text
                        if model and model.joint then
                            key = text .. "\0" .. a .. ":" .. b .. ":" .. c .. ":" .. d
                        end
                        if corrected then key = key .. "\0corrected" end
                        local previous = next_states[key]
                        if not previous or score >= previous.score then
                            local preedit = state.preedit == "" and edge.preedit or state.preedit .. " " .. edge.preedit
                            if not previous or score > previous.score or preedit < previous.preedit then
                                next_states[key] = {
                                    text = text, preedit = preedit, score = score, a = a, b = b, c = c, d = d, count = count,
                                    match_state = match_state, reward = reward,
                                    raw_length = edge.last, text_length = #text,
                                    reading = reading, reading_length = reading and #reading,
                                    previous = track_paths and state or nil, learning_score = learned,
                                    abbreviated = state.abbreviated or edge.abbreviated,
                                    corrected = corrected,
                                }
                            end
                        end
                        ::continue::
                    end
                end
            end
            if beam then extend(beam, beam_width) end
            if corrected_beam then extend(corrected_beam, correction_beam_width) end
        end
    end
    local corrections = corrected_beams[#input] or {}
    local eos_scores = model and model.score_eos(consumed == #input and candidates or {}, corrections)
    local function rank(group, complete)
        if model and complete then
            local ranked = {}
            for i, state in ipairs(group) do
                ranked[i] = {
                    text = state.text, preedit = state.preedit, path = state, previous = state.previous,
                    reward = state.reward, learning_score = state.learning_score,
                    corrected = state.corrected,
                    score = state.score + eos_scores[state],
                }
            end
            table.sort(ranked, higher_score)
            group = ranked
        end
        if model and model.joint then
            local unique, seen = {}, {}
            for _, candidate in ipairs(group) do
                if not seen[candidate.text] then
                    seen[candidate.text] = true
                    unique[#unique + 1] = candidate
                end
            end
            group = unique
        end
        return group
    end
    candidates = rank(candidates, consumed == #input)
    local snapshot = {
        input = input, history = history, track_prefixes = track_prefixes, learning_index = learning_index,
        beams = beams, candidates = candidates, consumed = consumed, correct = correct,
        corrected_beams = corrected_beams, corrections = rank(corrections, true),
    }
    return candidates, consumed, snapshot
end

local function early_prefix(input, candidates, consumed, previous_evidence)
    local best = candidates[1]
    if not best then return end

    -- Require agreement on both the emitted text and the consumed input boundary.
    local best_model_score = -math.huge
    for _, candidate in ipairs(candidates) do
        if (candidate.learning_score or 0) > 0 then return end
        best_model_score = math.max(best_model_score, candidate.score - candidate.reward)
    end
    local total, prefix_mass = 0, {}
    for _, candidate in ipairs(candidates) do
        local mass = math.exp(candidate.score - candidate.reward - best_model_score)
        total = total + mass
        local prefix = candidate.previous
        while prefix and prefix.raw_length do
            local key = prefix.raw_length .. ":" .. prefix.text
            prefix_mass[key] = (prefix_mass[key] or 0) + mass
            prefix = prefix.previous
        end
    end

    local exact = consumed == #input
    local evidence = {}
    for key, mass in pairs(prefix_mass) do
        local share = mass / total
        if share >= early_stable_share then
            local previous = previous_evidence[key]
            evidence[key] = {
                count = previous and previous.count + 1 or 1,
                strong = share >= early_strong_share,
                exact = exact or (previous and previous.exact),
            }
        end
    end
    local prefix = best.previous
    while prefix and prefix.raw_length do
        local _, char_count = prefix.text:gsub(utf8_char, "")
        local key = prefix.raw_length .. ":" .. prefix.text
        local current, previous = evidence[key], previous_evidence[key]
        -- A completion can confirm an older prefix, provided its suffix has
        -- at least one fully typed syllable and the prefix had exact evidence.
        if current and previous and current.exact and not prefix.abbreviated and char_count >= 2
            and prefix.raw_length < consumed and #input - prefix.raw_length >= early_retained_keys
            and (current.count >= 3 or (current.strong and previous.strong)) then
            return prefix, evidence
        end
        prefix = prefix.previous
    end
    return nil, evidence
end

local function displayed_candidate_count(candidates, limit, check_confidence)
    local count = math.min(limit, #candidates)
    if not check_confidence or count < 2 then return count end

    -- Normalize over the full ranked menu before applying the display limit.
    -- Subtracting the top score keeps every exponent at or below zero.
    local best_score = candidates[1].score
    local total = 1
    for i = 2, #candidates do
        total = total + math.exp(candidates[i].score - best_score)
    end
    return total <= 1 / single_candidate_confidence and 1 or count
end

local function prefix_completions(dictionary, matches)
    local best = {}
    for _, match in pairs(matches) do
        local data, node = dictionary_reader.child(dictionary, nil, nil, match.id)
        for text, weight in dictionary_reader.words(data, node) do
            if text:match("^" .. utf8_char .. "$") then
                local entry = best[text]
                local tone = match.tone
                local reading = show_syllable(match.spelling, tone >= 1 and tone <= 4 and tone or nil)
                if not entry or weight > entry.weight
                    or (weight == entry.weight and reading < entry.reading) then
                    best[text] = {text = text, weight = weight, reading = reading}
                end
            end
        end
    end
    local entries = {}
    for _, entry in pairs(best) do entries[#entries + 1] = entry end
    table.sort(entries, function(a, b)
        if a.weight == b.weight then return a.text < b.text end
        return a.weight > b.weight
    end)
    return entries
end

local function complete_tail(input, consumed, snapshot, resources, env)
    local prefix = input:sub(consumed + 1)
    local entries = resources.prefixes[prefix]
    if consumed == 0 or not entries then return end

    local first = math.max(0, #input - resources.max_word_span)
    local options = {}
    for position = first + 1, consumed do
        options[position] = syllable_options(input, position, resources)
    end
    local tail = {start = consumed, finish = #input, prefix = prefix, entries = entries}
    local pending = {}
    local model = resources.model
    for position = first, consumed do
        local beam = snapshot.beams[position]
        if beam then
            local edges = word_edges(resources.dictionary, options, position + 1, consumed, tail)
            for index = 1, math.min(beam_width, #beam) do
                reclaim_decode_heap(env)
                local state = beam[index]
                for _, edge in ipairs(edges) do
                    local score, _, reward, a, b, c, d, count = score_edge(state, edge, resources)
                    local text = state.text .. edge.text
                    local preedit = state.preedit == "" and edge.preedit or state.preedit .. " " .. edge.preedit
                    pending[#pending + 1] = {
                        text = text, preedit = preedit, score = score, reward = reward,
                        learning_score = state.learning_score,
                        previous = snapshot.track_prefixes and state or nil,
                        a = a, b = b, c = c, d = d, count = count,
                    }
                end
            end
        end
    end

    local eos_scores = model and model.score_eos(pending)
    local best = {}
    for _, candidate in ipairs(pending) do
        if eos_scores then candidate.score = candidate.score + eos_scores[candidate] end
        local previous = best[candidate.text]
        if not previous or higher_score(candidate, previous) then best[candidate.text] = candidate end
    end
    local candidates = {}
    for _, candidate in pairs(best) do candidates[#candidates + 1] = candidate end
    table.sort(candidates, higher_score)
    if #candidates > 0 then return candidates end
end

-- Reuse spelling tables while a translator holds them. The shared dictionary
-- and model stay warm when switching between pinyin schemas.
local resources_by_spelling = setmetatable({}, { __mode = "v" })
local lexicons_by_directory = {}

local function spelling_config(config)
    local algebra = config:get_list("speller/algebra")
    local rules = default_algebra
    if algebra then
        rules = {}
        for index = 0, algebra.size - 1 do
            rules[#rules + 1] = algebra:get_value_at(index).value
        end
    end
    local delimiters = config:get_string("speller/delimiter") or " '"
    local finals = config:get_string("speller/finals") or ""
    local aliases = config:get_bool("pinyin_sentence/neutral_tone_aliases")
    local spelling = table.concat({delimiters, finals, aliases and "1" or "0",
        table.concat(rules, "\0")}, "\0")
    return spelling, rules, delimiters, finals, aliases
end

local function recover_reading(event, resources)
    local options, memo = {}, {}
    for pos = 1, #event.code do
        options[pos] = syllable_options(event.code, pos, resources)
    end
    -- Return a reading, false for no match, or true for multiple readings.
    local function search(raw, text)
        if raw == #event.code or text == #event.text then
            return (raw == #event.code and text == #event.text) and "" or false
        end
        local key = raw * (#event.text + 1) + text
        if memo[key] ~= nil then return memo[key] end
        local reading = false
        for _, edge in ipairs(word_edges(resources.dictionary, options, raw + 1, raw, nil, event.text:sub(text + 1))) do
            local suffix = search(edge.last, text + #edge.text)
            if suffix == true or (suffix and reading and edge.reading .. suffix ~= reading) then
                reading = true
                break
            end
            if suffix then reading = edge.reading .. suffix end
        end
        memo[key] = reading
        return reading
    end
    local reading = search(0, 0)
    return type(reading) == "string" and reading:sub(1, -2) or nil
end

local function import_legacy_learning(store, user_dir, lexicon, schema)
    store.pinyin_imports = store.pinyin_imports or {}
    for _, id in ipairs({"pinyin", "pinyin_flypy", "pinyin_17key", "pinyin_sigma", "t9"}) do
        if store.pinyin_imports[id] then goto continue end
        local name = "pinyin-learning-" .. id
        local ok, events = pcall(learning.read_journal, user_dir .. "/" .. name .. ".txt")
        if not ok then
            log.warning("pinyin_sentence: " .. events)
            goto continue
        end
        if #events > 0 then
            local config = (id == schema.schema_id and schema or Schema(id)).config
            if config:get_string("schema/schema_id") ~= id then goto continue end
            local spelling, rules, delimiters, finals, aliases = spelling_config(config)
            local mode = "拼音整句|规则版本=" .. learning.hash(spelling)
            local codes, _, max_length = load_spellings(rules, lexicon.syllables, aliases)
            local resources = {dictionary = lexicon.dictionary, codes = codes, max_code_length = max_length,
                delimiters = delimiters, finals = finals}
            local imports = {}
            for _, event in ipairs(events) do
                local import_id = name .. "-" .. learning.hash(event.id)
                if event.mode == mode and not store.seen[import_id] then
                    local reading = recover_reading(event, resources)
                    if reading and #reading <= 128 then
                        event.id, event.mode, event.code = import_id, shared_learning_mode, reading
                        imports[#imports + 1] = event
                    end
                end
            end
            if #imports > 0 then
                learning.confirm(store, imports)
                if not store.seen[imports[#imports].id] then
                    if store.error then log.warning("pinyin_sentence: " .. store.error) end
                    goto continue
                end
            end
        end
        store.pinyin_imports[id] = true
        ::continue::
    end
end

local function learn_submission(env, ctx)
    local menu = env.learning_menu
    env.learning_menu = nil
    if not menu or menu.input ~= ctx.input or ctx:get_option("ascii_mode") then return end

    local candidate = ctx:get_selected_candidate()
    if not candidate or candidate.type ~= "pinyin_sentence" or candidate.start ~= 0
        or candidate._end ~= #menu.input or ctx:get_commit_text() ~= candidate.text then return end

    local candidates = menu.candidates
    local first = candidates[1]
    if first.text == candidate.text then return end
    local live = env.learning
    local function with_path(entry)
        local path = entry.path or entry
        local offsets, node = {[0] = 0}, path
        while node and node.raw_length do
            offsets[node.raw_length] = node.reading_length
            node = node.previous
        end
        return { text = entry.text, score = entry.score, learning_score = entry.learning_score,
            path = path, reading_offsets = offsets }
    end
    for i = 2, math.min(homophone_limit, #candidates) do
        local entry = candidates[i]
        if entry.text == candidate.text then
            local before, selected = with_path(first), with_path(entry)
            local index = live.store.index
            local events = learning.selection_events(menu.input, before, selected, 0, live.mode, index,
                function(phrase) return (env.resources.supplement.known or {})[phrase] == true end)
            learning.plan_levels(index, events, menu.input, before, selected)
            if learning.confirm(live.store, events) then
                env.decode_cache = nil
                env.early_input, env.early_evidence, env.early_result = nil, nil, nil
            elseif live.store.error then
                log.warning("pinyin_sentence: " .. live.store.error)
            end
            return
        end
    end
end

function M.init(env)
    local user_dir = rime_api.get_user_data_dir()
    local shared_dir = rime_api.get_shared_data_dir()
    local config = env.engine.schema.config
    env.enable_completion = config:get_bool("translator/enable_completion") ~= false
    local limit_key = "pinyin_sentence/candidate_limit"
    env.adaptive_candidate_limit = config:get_string(limit_key) == "adaptive"
    local candidate_limit = not env.adaptive_candidate_limit and config:get_int(limit_key)
    if env.adaptive_candidate_limit then
        env.candidate_limit = 3
    elseif candidate_limit then
        env.candidate_limit = math.max(1, math.min(candidate_limit, homophone_limit))
    end
    local spelling, rules, delimiters, finals, neutral_tone_aliases = spelling_config(config)
    local directory_key = user_dir .. "\0" .. shared_dir
    local key = directory_key .. "\0" .. spelling
    local resources = resources_by_spelling[key]
    if not resources then
        local lexicon = lexicons_by_directory[directory_key]
        if not lexicon then
            local paths = reader.candidate_paths(user_dir, shared_dir)
            local model, err = reader.try_load({
                page_bytes = 12 * 1024 * 1024, index_pages = 256,
                context_entries = 4096, logp_entries = 8192, eos_entries = 65536,
            }, paths)
            if not model then
                -- script_translator supplies the dictionary candidates on its own.
                log.info("pinyin_sentence: using dictionary only: " .. err)
                return
            end
            local dictionary, syllables, max_word_syllables = dictionary_reader.load(user_dir .. "/pinyin.dict.yaml")
            if not dictionary and shared_dir ~= user_dir then
                dictionary, syllables, max_word_syllables = dictionary_reader.load(shared_dir .. "/pinyin.dict.yaml")
            end
            if not dictionary then
                model.close()
                log.error("pinyin_sentence: cannot load pinyin.dict.yaml")
                return
            end
            lexicon = {
                dictionary = dictionary, syllables = syllables, max_word_syllables = max_word_syllables,
                supplement = supplement.load_default(), model = model,
            }
            lexicons_by_directory[directory_key] = lexicon
        end
        local codes, prefixes, max_code_length = load_spellings(rules, lexicon.syllables, neutral_tone_aliases)
        resources = {
            dictionary = lexicon.dictionary, codes = codes, prefixes = prefixes, max_code_length = max_code_length,
            supplement = lexicon.supplement,
            delimiters = delimiters, finals = finals,
            max_word_span = (max_code_length + 1) * lexicon.max_word_syllables, model = lexicon.model,
        }
        resources_by_spelling[key] = resources
    end
    env.resources = resources
    local formats = config:get_list("translator/preedit_format")
    if formats then env.preedit_formatter = Projection(formats) end
    local context = env.engine.context
    if config:get_bool("pinyin_sentence/candidate_learning") ~= false and context.commit_notifier then
        local store = learning.open(shared_learning_name)
        if store.db then
            import_legacy_learning(store, user_dir, lexicons_by_directory[directory_key], env.engine.schema)
            env.learning = { store = store, mode = shared_learning_mode }
            env.commit_connection = context.commit_notifier:connect(function(ctx) learn_submission(env, ctx) end)
        else
            log.warning("pinyin_sentence: " .. store.error)
        end
    end
    env.clear_decode = context.update_notifier:connect(function(context)
        if context.input == "" then
            env.decode_cache = nil
            env.learning_menu = nil
            env.decode_heap_threshold = nil
            env.early_input, env.early_evidence, env.early_result = nil, nil, nil
        end
    end)
end

function M.fini(env)
    if env.clear_decode then env.clear_decode:disconnect() end
    if env.commit_connection then env.commit_connection:disconnect() end
end

function M.func(input, segment, env)
    if not segment:has_tag("abc") or input == "" then return end
    local resources = env.resources
    if not resources then return end
    local context = env.engine and env.engine.context
    local whole_input = context and segment.start == 0 and context.input == input
    local history = segment.start == 0 and context and context:get_property(history_property)
    local track_prefixes = whole_input and resources.model and context:get_option(early_commit_option)
    local correct = whole_input and context:get_option(correction_option) or false
    local candidates, consumed, snapshot = decode(input, resources, history, track_prefixes, env, correct)
    env.decode_cache = snapshot
    local exact_consumed = consumed
    if env.enable_completion and consumed < #input then
        if snapshot.tail_candidates == nil then
            snapshot.tail_candidates = complete_tail(input, consumed, snapshot, resources, env) or false
        end
        if snapshot.tail_candidates then
            candidates, consumed = snapshot.tail_candidates, #input
        end
    end
    local exact_candidates = candidates
    if #snapshot.corrections > 0 then
        local merged, exact_text = {}, {}
        if consumed == #input then
            for _, entry in ipairs(candidates) do
                merged[#merged + 1] = entry
                exact_text[entry.text] = true
            end
        end
        local added = false
        for _, entry in ipairs(snapshot.corrections) do
            if not exact_text[entry.text] and key_correction.has_two_han(entry.text) then
                merged[#merged + 1] = entry
                exact_text[entry.text] = true
                added = true
            end
        end
        if added then
            table.sort(merged, higher_score)
            candidates, consumed = merged, #input
        end
    end
    if whole_input then
        local corrected_first = candidates[1] and candidates[1].corrected
        env.learning_menu = env.learning and not corrected_first and exact_consumed == #input and #exact_candidates > 1
            and { input = input, candidates = exact_candidates } or nil
        if track_prefixes and not corrected_first then
            if input ~= env.early_input then
                local previous = env.early_input and input:sub(1, #env.early_input) == env.early_input
                    and env.early_evidence or {}
                local prefix, evidence
                if consumed == #input then
                    prefix, evidence = early_prefix(input, exact_candidates, exact_consumed, previous)
                end
                env.early_input, env.early_evidence, env.early_result = input, evidence, prefix
            end
        else
            env.early_input, env.early_evidence, env.early_result = nil, nil, nil
        end
        local prefix = env.early_result
        context:set_property(proposal_property, prefix and (input .. "\t" .. prefix.raw_length .. "\t" .. prefix.text) or "")
    end
    local count = displayed_candidate_count(candidates, env.candidate_limit or homophone_limit,
        env.adaptive_candidate_limit and consumed == #input)
    local completions
    -- In the combined menu, script_translator supplies spelling completions.
    if env.enable_completion and not env.candidate_limit and resources.prefixes[input]
        and (#input == 1 or #candidates == 0) then
        completions = prefix_completions(resources.dictionary, resources.prefixes[input])
    end
    reclaim_decode_heap(env)
    local raw_only = (#candidates == 0 and (not completions or #completions == 0))
        or contains(resources.finals, input:sub(consumed + 1, consumed + 1))
    if whole_input then
        local spellings = { input }
        if not raw_only then
            for i = 1, count do
                spellings[i + 1] = candidates[i].preedit
            end
        end
        context:set_property(syllables_property, table.concat(spellings, "\t"))
    end
    -- An unmatched tail stays in the composition. A pending tone belongs to its syllable.
    if raw_only then
        -- Some hosts clear a composition that has no candidate, even for
        -- a valid unfinished spelling such as "n" before "ni".
        local candidate = Candidate("pinyin_sentence_raw", segment.start, segment._end, input, "")
        -- Keep the raw fallback behind dictionary candidates.
        if env.candidate_limit then candidate.quality = -1000 end
        yield(candidate)
        return
    end
    local seen = completions and {}
    for index = 1, count do
        local entry = candidates[index]
        local kind = entry.corrected and "pinyin_sentence_correction" or "pinyin_sentence"
        local candidate = Candidate(kind, segment.start, segment.start + consumed, entry.text, entry.corrected and "🐞" or "")
        if env.candidate_limit then candidate.quality = 1000 end
        candidate.preedit = env.preedit_formatter and env.preedit_formatter:apply(entry.preedit, true) or entry.preedit
        if seen then seen[entry.text] = true end
        yield(candidate)
    end
    for _, entry in ipairs(completions or {}) do
        if count == homophone_limit then break end
        if not seen[entry.text] then
            local candidate = Candidate("pinyin_sentence_completion", segment.start, segment._end, entry.text, entry.reading)
            candidate.preedit = input
            yield(candidate)
            count = count + 1
        end
    end
end

M.processor = {}

local function update_navigation(env, input, caret)
    local navigation = env.navigation
    if not navigation or navigation.input == input then return end

    local previous = navigation.input
    local delta = #input - #previous
    for i, stop in ipairs(navigation.stops) do
        -- tone_fallback removes the previous tone before the speller inserts
        -- its replacement. Both updates must preserve the remaining stops.
        local removed = delta == -1 and contains(env.finals, previous:sub(stop, stop))
            and caret == stop - 1 and previous:sub(1, stop - 1) .. previous:sub(stop + 1) == input
        local inserted = delta == 1 and contains(env.finals, input:sub(stop + 1, stop + 1))
            and caret == stop + 1 and input:sub(1, stop) .. input:sub(stop + 2) == previous
        if removed or inserted then
            for j = i, #navigation.stops do
                navigation.stops[j] = navigation.stops[j] + delta
            end
            navigation.input = input
            navigation.tone_stop = inserted and caret or nil
            return
        end
    end
    env.navigation = nil
end

local function sync_navigation_cursor(context, env)
    local show = env.navigation and context.caret_pos < #context.input
    if show and not context:get_option("soft_cursor") then
        env.owns_soft_cursor = true
        context:set_option("soft_cursor", true)
    elseif not show and env.owns_soft_cursor then
        env.owns_soft_cursor = nil
        context:set_option("soft_cursor", false)
    end
end

function M.processor.init(env)
    local context = env.engine.context
    local config = env.engine.schema.config
    env.finals = config:get_string("speller/finals") or ""
    env.delimiters = config:get_string("speller/delimiter") or " '"
    env.alphabet = config:get_string("speller/alphabet") or "abcdefghijklmnopqrstuvwxyz"
    env.update_connection = context.update_notifier:connect(function(ctx)
        update_navigation(env, ctx.input, ctx.caret_pos)
        sync_navigation_cursor(ctx, env)
        if ctx.input == "" then
            env.edited = false
            ctx:set_property(history_property, "")
            ctx:set_property(proposal_property, "")
            ctx:set_property(syllables_property, "")
        end
    end)
end

local function syllable_stops(context, env, input)
    local spellings = context:get_property(syllables_property) or ""
    local raw, entries = spellings:match("^([^\t]+)\t(.+)$")
    if raw ~= input or context.composition:empty() then return end
    local segment = context.composition:back()
    local selected = context:get_selected_candidate()
    if not selected or selected.type ~= "pinyin_sentence" or segment.start ~= 0 then return end

    local i, preedit = 0, nil
    for spelling in entries:gmatch("[^\t]+") do
        if i == segment.selected_index then preedit = spelling; break end
        i = i + 1
    end
    if not preedit then return end

    -- The model's unformatted spelling uses the original bytes. Display
    -- spaces and tone marks may have different offsets.
    local position, stops = 0, {0}
    for syllable in preedit:gmatch("%S+") do
        while contains(env.delimiters, input:sub(position + 1, position + 1)) do
            position = position + 1
        end
        if input:sub(position + 1, position + #syllable) ~= syllable then return end
        position = position + #syllable
        stops[#stops + 1] = position
    end
    if position < #input then stops[#stops + 1] = #input end
    return stops
end

local function jump_syllable(context, env, input, left)
    local caret = context.caret_pos
    local navigation = env.navigation
    if caret == #input or not navigation then
        local stops = syllable_stops(context, env, input)
        if not stops then return false end
        navigation = { input = input, stops = stops }
        env.navigation = navigation
    end

    -- The first right movement after adding a tone finishes that syllable.
    -- Rime already places its raw caret after the tone when inserting it.
    local tone_stop = navigation.tone_stop
    navigation.tone_stop = nil
    local destination = left and 0 or #input
    if not left and tone_stop == caret then
        destination = caret
    else
        for _, stop in ipairs(navigation.stops) do
            if left then
                if stop >= caret then break end
                destination = stop
            elseif stop > caret then
                destination = stop
                break
            end
        end
    end
    env.edited = true
    if destination ~= caret then context.caret_pos = destination end
    sync_navigation_cursor(context, env)
    return true
end

function M.processor.func(key, env)
    if key:release() then return 2 end
    local context = env.engine.context
    if context:get_option("ascii_mode") then return 2 end
    local input = context.input
    if input == "" then return 2 end

    local code = key.keycode
    if key:ctrl() and not key:shift() and not key:alt() and not key:super()
        and (code == 0xff51 or code == 0xff53) and jump_syllable(context, env, input, code == 0xff51) then
        return 1
    end
    if not context:get_option(early_commit_option) then return 2 end

    local letter = code >= 32 and code <= 126 and string.char(code) or ""
    if key:ctrl() or key:alt() or key:super() then
        env.edited = true
        return 2
    end
    if not contains(env.alphabet, letter) or contains(env.finals, letter) or contains(env.delimiters, letter) then
        if not contains(env.finals, letter) and not contains(env.delimiters, letter) then env.edited = true end
        return 2
    end
    if env.edited or context.caret_pos ~= #input or context.composition:empty() then return 2 end
    local segment = context.composition:back()
    if segment.start ~= 0 or segment.selected_index ~= 0 then return 2 end

    local raw, boundary, text = (context:get_property(proposal_property) or ""):match("^([^\t]+)\t(%d+)\t(.+)$")
    if raw ~= input then return 2 end
    local selected = context:get_selected_candidate()
    if not selected or selected.text:sub(1, #text) ~= text then return 2 end

    local history = (context:get_property(history_property) or "") .. text
    local chars = {}
    for char in history:gmatch(utf8_char) do chars[#chars + 1] = char end
    context:set_property(history_property, table.concat(chars, "", math.max(1, #chars - 3)))
    env.engine:commit_text(text)
    context.input = input:sub(tonumber(boundary) + 1) .. letter
    return 1
end

function M.processor.fini(env)
    env.update_connection:disconnect()
    env.navigation = nil
    sync_navigation_cursor(env.engine.context, env)
end

return M
