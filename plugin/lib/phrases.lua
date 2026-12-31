-- Разбор голосовых фраз. Чужие фразы должны давать nil.
local M = {}

local ORDINALS = {
  { "один", "первый", "первое", "первую", "первая", "первой" },
  { "два", "второй", "второе", "вторую", "вторая" },
  { "три", "третий", "третье", "третью", "третья" },
  { "четыре", "четвертый", "четвертое", "четвертую", "четвертая" },
  { "пять", "пятый", "пятое", "пятую", "пятая" },
  { "шесть", "шестой", "шестое", "шестую", "шестая" },
  { "семь", "седьмой", "седьмое", "седьмую", "седьмая" },
  { "восемь", "восьмой", "восьмое", "восьмую", "восьмая" },
}
local NUMBER = {}
for n, forms in ipairs(ORDINALS) do
  for _, w in ipairs(forms) do NUMBER[w] = n end
  NUMBER[tostring(n)] = n
end

local BRANDS = {
  ["джбл"] = "jbl", ["жбл"] = "jbl", ["джибиэль"] = "jbl", ["сони"] = "sony", ["маршал"] = "marshall",
  ["маршалл"] = "marshall", ["харман"] = "harman", ["сяоми"] = "xiaomi", ["ксяоми"] = "xiaomi",
  ["самсунг"] = "samsung", ["боуз"] = "bose", ["босе"] = "bose", ["анкер"] = "anker",
  ["саундкор"] = "soundcore", ["хуавей"] = "huawei", ["сберпортал"] = "sberportal",
}

local SKIP = {}
for w in ([[к ко на через от с со в мою мой моей моим внешнюю внешней внешний номер звук музыку музыка
  пожалуйста все всю всех устройство устройства устройств технику техники блютуз давай ну а слушай
  мне по себя еще обратно подключена подключен подключено сейчас]]):gmatch("%S+") do SKIP[w] = true end

local function split(s)
  local out = {}
  for w in s:gmatch("%S+") do out[#out + 1] = w end
  return out
end

local function starts(w, list)
  for _, p in ipairs(list) do
    if w:sub(1, #p) == p then return true end
  end
  return false
end

local function prepare(text)
  text = jarvis.norm(text or "")
  text = text:gsub("блю туз", "блютуз"):gsub("блю тус", "блютуз"):gsub("блютус", "блютуз"):gsub("bluetooth", "блютуз")
  local words = split(text)
  while words[1] and ({ ["пожалуйста"] = 1, ["давай"] = 1, ["ну"] = 1, ["а"] = 1, ["слушай"] = 1, ["джарвис"] = 1 })[words[1]] do
    table.remove(words, 1)
  end
  return words
end

local function compact(s) return (s:gsub("[%s%-_%.]", "")) end

-- Подходит ли сказанное к названию устройства.
function M.matches(query, name)
  local q, n = jarvis.norm(query), jarvis.norm(name)
  if q == "" or n == "" then return false end
  local mapped = {}
  for _, w in ipairs(split(q)) do mapped[#mapped + 1] = BRANDS[w] or w end
  local a, b = compact(table.concat(mapped)), compact(n)
  if #a < 3 then return a == b end
  return b:find(a, 1, true) ~= nil or (#b >= 3 and a:find(b, 1, true) ~= nil)
end

-- Выбор по номеру, своему названию или имени. devices = { {mac, name} }.
function M.pick(target, devices, aliases)
  local words = split(jarvis.norm(target))
  if #words == 1 and NUMBER[words[1]] then return nil, NUMBER[words[1]] end
  for _, a in ipairs(aliases or {}) do
    if jarvis.norm(a.say or "") == jarvis.norm(target) and (a.name or "") ~= "" then
      for _, d in ipairs(devices) do
        if d.mac:lower() == a.name:lower() or M.matches(a.name, d.name) then return d end
      end
    end
  end
  for _, d in ipairs(devices) do
    if d.mac:lower() == target:lower() or M.matches(target, d.name) then return d end
  end
  return nil
end

-- known(target) говорит, знакомо ли название; recent — был ли недавно поиск.
function M.parse(text, known, recent)
  local words = prepare(text)
  if #words == 0 then return nil end
  local bt, spk, things, delayed = false, false, false, false
  for _, w in ipairs(words) do
    if starts(w, { "блютуз" }) then bt = true end
    if starts(w, { "колонк", "наушник", "саундбар", "гарнитур" }) then spk = true end
    if starts(w, { "техник", "устройств" }) then things = true end
    if w == "не" or w == "если" or w == "когда" or w == "после" or w == "потом" or w == "позже" or w == "завтра"
      or starts(w, { "минут", "секунд", "стерео", "мультирум" }) or w == "пару" or w == "час" then delayed = true end
  end
  if delayed then return nil end
  local verb = words[1]
  local joined = " " .. table.concat(words, " ") .. " "

  local rest = {}
  for i = 2, #words do
    local w = words[i]
    if not SKIP[w] and not starts(w, { "блютуз", "колонк", "наушник", "саундбар", "гарнитур", "беспроводн" }) then
      rest[#rest + 1] = w
    end
  end
  local target = table.concat(rest, " ")
  local number = #rest == 1 and NUMBER[rest[1]] ~= nil
  local is_known = target ~= "" and ((number and recent) or (not number and known(target)))

  local outer = bt or joined:find(" внешн")
  local has_music = joined:find(" музык") ~= nil

  -- громкость: только со словом «блютуз» или «внешняя», иначе это громкость самого Джарвиса
  if outer and spk then
    if joined:find("громче") or joined:find(" прибавь") then return { action = "volume", step = 10 } end
    if joined:find("тише") or joined:find(" убавь") then return { action = "volume", step = -10 } end
    if joined:find(" громкост") then
      local n = tonumber(joined:match(" (%d+) ")) or NUMBER[words[#words]]
        or ({ ["десять"] = 10, ["двадцать"] = 20, ["тридцать"] = 30, ["сорок"] = 40, ["пятьдесят"] = 50,
          ["шестьдесят"] = 60, ["семьдесят"] = 70, ["восемьдесят"] = 80, ["девяносто"] = 90, ["сто"] = 100 })[words[#words]]
      if n then
        if n <= 10 then n = n * 10 end
        return { action = "volume", value = math.max(10, math.min(100, n)) }
      end
      return nil
    end
  end

  -- что идёт на внешнюю колонку
  if bt or spk then
    local answers = joined:find(" ответ") or joined:find(" отвеча") or joined:find(" голос")
    local myself = joined:find(" отвечай сам ") or joined:find(" отвечай на себе ") or joined:find(" отвечай на джарвис")
    local only = joined:find(" только ")
    if (myself or (only and has_music and not answers)) then return { action = "routes", music = true, voice = false } end
    if only and answers and not has_music then return { action = "routes", music = false, voice = true } end
    if joined:find(" все ") and (starts(verb, { "выведи", "переключи", "играй", "все", "пусти" }))
      and not starts(words[2] or "", { "устройств", "техник" }) then
      return { action = "routes", music = true, voice = true }
    end
  end

  if starts(verb, { "найди", "поищи", "ищи", "поиск", "просканируй" }) then
    if (bt or spk) and (target == "" or things) then return { action = "scan", all = things } end
    return nil
  end

  if joined:find(" играй на себе ", 1, true) or joined:find(" играй через себя ", 1, true)
    or joined:find(" верни звук на себя ", 1, true) or joined:find(" верни звук на джарвис", 1, true) then
    return { action = "disconnect" }
  end

  local connect = starts(verb, { "подключ", "присоедин", "соедин" })
  if not connect and (bt or spk) and starts(verb, { "выведи", "переключи", "играй" }) then
    connect = joined:find(" на колонк") or joined:find(" на блютуз") or joined:find(" через блютуз")
      or joined:find(" на наушник") or joined:find(" через колонк") or joined:find(" через наушник")
  end
  -- «включи музыку на колонке» и «включи радио» не наши
  if not connect and bt and spk and not has_music and (target == "" or is_known)
    and starts(verb, { "включи", "вруби" }) then connect = true end
  if connect then
    -- без слова «блютуз» и с незнакомым хвостом это может быть чужая команда
    if is_known then return { action = "connect", target = target } end
    if target == "" and (bt or spk) then return { action = "connect" } end
    if bt then return { action = "connect", target = target } end
    return nil
  end

  if starts(verb, { "отключ", "отсоедин" }) or (bt and spk and starts(verb, { "выключи", "выруби" })) then
    if (spk and (target == "" or is_known)) or is_known then
      return { action = "disconnect", target = target ~= "" and target or nil }
    end
    return nil
  end

  if starts(verb, { "забудь", "удали" }) then
    if (bt and spk) or is_known or (spk and target == "") then
      return { action = "forget", target = target ~= "" and target or nil }
    end
    return nil
  end

  if (verb == "какая" or verb == "какие") and spk and joined:find("подключ") then return { action = "status" } end
  if (verb == "статус" or verb == "что") and spk and (bt or joined:find("внешн")) then return { action = "status" } end
  return nil
end

return M
