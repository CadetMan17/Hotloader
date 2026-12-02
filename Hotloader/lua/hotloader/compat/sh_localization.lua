-- Workshop localization loader (resource/localization/*.properties -> language.GetPhrase detour).

local string_match = string.match
local string_sub   = string.sub

TBH.PropertiesTranslations = TBH.PropertiesTranslations or {}

function TBH.ParsePropertiesFile(filename)
    local body = file.Read(filename, "GAME")
    if not body then return end

    local lang = string_match(filename, "resource/localization/([%w_%-]+)/")
    if not lang then return end

    local translations = TBH.PropertiesTranslations[lang]
    if not translations then
        translations = {}
        TBH.PropertiesTranslations[lang] = translations
    end

    for line in string.gmatch(body, "[^\r\n]+") do
        local _, endpos, key = string.find(line, "^%s*([%w%-%._]+)%s*=%s*")
        if key then
            local value = string.Trim(string_sub(line, endpos + 1))
            if value ~= "" then
                translations[key] = value
            end
        end
    end
end

if CLIENT then
    if not TBH.LanguageDetoured then
        TBH.LanguageDetoured = true

        local language_GetPhrase = language.GetPhrase
        local gmod_language = GetConVar("gmod_language")

        function language.GetPhrase(phrase, ...)
            if isstring(phrase) and string_sub(phrase, 1, 1) == "#" then
                local lang = gmod_language and gmod_language:GetString() or "en"
                local translations = TBH.PropertiesTranslations[lang] or TBH.PropertiesTranslations["en"]

                if translations then
                    local translation = translations[string_sub(phrase, 2)]
                    if isstring(translation) then
                        translation = string.Trim(translation)
                        if translation ~= "" then
                            return translation
                        end
                    end
                end
            end

            return language_GetPhrase(phrase, ...)
        end
    end
end
