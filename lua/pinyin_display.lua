local tone_vowels = {
    a = {"ā", "á", "ǎ", "à"}, e = {"ē", "é", "ě", "è"},
    i = {"ī", "í", "ǐ", "ì"}, o = {"ō", "ó", "ǒ", "ò"},
    u = {"ū", "ú", "ǔ", "ù"}, v = {"ǖ", "ǘ", "ǚ", "ǜ"},
}
local tone_marks = {"ˉ", "ˊ", "ˇ", "ˋ"}

local function show_syllable(spelling, tone)
    if spelling == "eh" then
        return "ê" .. (tone and tone_marks[tone] or "")
    end
    local mark_at = spelling:find("a", 1, true) or spelling:find("e", 1, true)
        or spelling:find("ou", 1, true) or spelling:match(".*()[iouv]")
    if tone and mark_at then
        local vowel = spelling:sub(mark_at, mark_at)
        spelling = spelling:sub(1, mark_at - 1) .. tone_vowels[vowel][tone] .. spelling:sub(mark_at + 1)
    elseif tone then
        spelling = spelling .. tone_marks[tone]
    end
    return (spelling:gsub("v", "ü"))
end

return show_syllable
