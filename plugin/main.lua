local panel = require("lib.panel")
local phrases = require("lib.phrases")

local SCAN_MEMORY = 3 * 60 * 1000 -- сколько помним номера из поиска
local SESSION_GAP = 20 * 1000     -- короче этой тишины музыка та же самая

local op = nil        -- идущая долгая операция { id, at }
local op_id = 0
local found = {}      -- результат последнего поиска
local scanning = false
local scan_note = nil -- чем кончился последний поиск
local found_at = 0
local last_playing = nil
local last_fail = nil
local last_always = 0

local function now() return jarvis.now() end
local function setting(key, default)
  local v = jarvis.settings[key]
  if v == nil then return default end
  return v
end
local function minutes(key, default) return (tonumber(setting(key, default)) or default) * 60000 end
local function get(key) return jarvis.store.get(key) end
local function set(key, v) jarvis.store.set(key, v) end

local function report(text, speak)
  jarvis.status(text)
  if speak then jarvis.say(text) end
end

local function saved_list()
  local v = get("saved")
  return type(v) == "table" and v or {}
end

local function remember(data)
  local list = {}
  for _, d in ipairs(type(data.saved) == "table" and data.saved or {}) do
    if type(d.mac) == "string" then
      list[#list + 1] = { mac = d.mac:upper(), name = type(d.name) == "string" and d.name ~= "" and d.name or d.mac }
    end
  end
  set("saved", #list > 0 and list or nil)
  return list
end

local function source_ready(data)
  return data.mode == "source" and type(data.active_profile) == "string" and data.active_profile:find("A2DP") ~= nil
end

local function phone_connected(data)
  return data.mode == "sink" and type(data.connected) == "table" and #data.connected > 0
end

local function name_of(mac, ...)
  for _, list in ipairs({ ... }) do
    for _, d in ipairs(list) do
      if d.mac == mac then return d.name end
    end
  end
  return "колонка"
end

local function begin()
  -- зависшая операция не должна блокировать плагин навсегда
  if op and now() - op.at < 120000 then return nil end
  op_id = op_id + 1
  op = { id = op_id, at = now() }
  return op_id
end
local function alive(id) return op and op.id == id end
local function finish(id) if alive(id) then op = nil end end

-- Подключить одно устройство. Если ответ не успел прийти, повторяем один раз:
-- панель сохраняет выбор только когда дожидается конца запроса.
local function connect_one(id, dev, done)
  local function try(attempt)
    panel.act({ action = "connect", mac = dev.mac, name = dev.name }, function(data, err, status)
      if not alive(id) then return end
      if data then return done(true, data) end
      if status == 0 and attempt == 1 then
        jarvis.timers.after(5000, function() if alive(id) then try(2) end end)
        return
      end
      done(false, nil, err, status)
    end)
  end
  try(1)
end

local release -- объявлена ниже

-- ---------- громкость музыки для каждой колонки ----------
local function volumes()
  local v = get("volumes")
  return type(v) == "table" and v or {}
end

local function keep_volume(mac, v)
  local all = volumes()
  all[mac] = v
  set("volumes", all)
end

-- Колонку подключили: запоминаем прежнюю громкость и ставим нужную для колонки.
local function apply_volume(mac)
  panel.music_volume(function(current)
    if not current then return end
    if not get("vol_before") then set("vol_before", current) end
    set("vol_mac", mac)
    -- громкость из настроек главнее запомненной; тише 10 ядро не умеет
    local fixed = math.floor(tonumber(setting("connect_volume", 0)) or 0)
    local own = fixed > 0 and math.max(10, math.min(100, fixed)) or volumes()[mac]
    if own and own ~= current then panel.set_music_volume(own, function() end) end
  end)
end

-- Колонку отпустили: то, что выставили на ней, помним, а Джарвису возвращаем его громкость.
local function restore_volume()
  local before, mac = get("vol_before"), get("vol_mac")
  if not before then return end
  panel.music_volume(function(current)
    if not current then return end
    if mac then keep_volume(mac, current) end
    panel.set_music_volume(before, function(ok)
      if ok then
        set("vol_before", nil)
        set("vol_mac", nil)
      end
    end)
  end)
end

-- Пока подключались, попросили отключиться: возвращаем всё назад.
local function cancelled(id, data)
  if not (op and op.id == id and op.cancel) then return false end
  release(id, data, function(ok)
    report(ok and "Отключил. Звук снова на мне." or "Не получилось отключить.", true)
  end)
  return true
end

local function connect_list(id, list, how)
  op.connecting = true
  local first_error
  local function step(i)
    if cancelled(id, {}) then return end
    local dev = list[i]
    if not dev or i > 3 then
      finish(id)
      last_fail = now()
      if how == "auto" then
        report("Блютуз-колонка не отвечает, играю на себе.", setting("announce", true))
      else
        report("Не получилось подключить. " .. (first_error or ""), true)
      end
      return
    end
    connect_one(id, dev, function(ok, data, err, status)
      if ok then
        if cancelled(id, type(data.status) == "table" and data.status or { active_mac = dev.mac }) then return end
        finish(id)
        last_fail = nil
        set("ours", true)
        set("last_mac", dev.mac)
        set("hold_until", nil)
        apply_volume(dev.mac)
        local list_now = type(data.status) == "table" and remember(data.status) or {}
        local name = name_of(dev.mac, list_now, list)
        report("Подключил: " .. name .. ".", how == "voice" or setting("announce", true))
        return
      end
      first_error = first_error or err
      if status == -1 then -- нет связи с панелью, другие устройства не помогут
        finish(id)
        last_fail = now()
        report(err, how == "voice")
        return
      end
      step(i + 1)
    end)
  end
  step(1)
end

-- Порядок кандидатов: основная, последняя, остальные.
local function candidates(list)
  local rank = {}
  local preferred, last = setting("preferred", ""), get("last_mac")
  for i, d in ipairs(list) do
    rank[d.mac] = (d.mac == preferred and 0) or (d.mac == last and 1) or (1 + i)
  end
  local out = {}
  for _, d in ipairs(list) do out[#out + 1] = d end
  table.sort(out, function(a, b) return rank[a.mac] < rank[b.mac] end)
  return out
end

local function is_audio(d)
  return d.a2dp_sink == true or (type(d.icon) == "string" and d.icon:sub(1, 5) == "audio")
end

local function scan_result(data, all)
  local audio, other = {}, {}
  for _, d in ipairs(type(data.devices) == "table" and data.devices or {}) do
    if type(d.mac) == "string" and type(d.name) == "string" and d.name ~= "" and d.name:upper() ~= d.mac:upper() then
      local item = { mac = d.mac:upper(), name = d.name, audio = is_audio(d) }
      if item.audio then audio[#audio + 1] = item else other[#other + 1] = item end
    end
  end
  if all then
    for _, d in ipairs(other) do audio[#audio + 1] = d end
  end
  found, found_at = {}, now()
  local parts = {}
  for i = 1, math.min(#audio, 8) do
    found[i] = audio[i]
    parts[i] = i .. ", " .. audio[i].name .. (audio[i].audio and "" or ", не колонка")
  end
  if #found == 0 then
    return "Ничего не нашёл. Включите на колонке режим сопряжения и повторите поиск."
  end
  return "Нашёл: " .. table.concat(parts, ". ") .. ". Скажите: подключи номер один."
end

local function scan(id, done)
  local polls = 0
  local function poll()
    panel.status(function(data, err)
      if not alive(id) then return end
      if not data then return done(nil, err) end
      polls = polls + 1
      if data.scanning and polls < 10 then
        jarvis.timers.after(4000, poll)
        return
      end
      done(data)
    end)
  end
  panel.act({ action = "scan" }, function(data, err, status)
    if not alive(id) then return end
    if data then return done(data.status or {}) end
    if status == 0 then
      jarvis.timers.after(5000, poll)
      return
    end
    done(nil, err)
  end)
end

local function do_scan(all, speak)
  local id = begin()
  if not id then return "Секунду, я ещё занят колонкой." end
  scanning, scan_note = true, nil
  jarvis.status("Ищу устройства...")
  -- поиск не должен висеть вечно, что бы ни случилось с панелью
  jarvis.timers.after(90000, function()
    if not (alive(id) and scanning) then return end
    finish(id)
    scanning, scan_note = false, "Поиск не завершился за полторы минуты. Перезагрузите колонку и повторите."
    report(scan_note, speak)
  end)
  scan(id, function(data, err)
    if not scanning then return end
    finish(id)
    scanning = false
    scan_note = data and scan_result(data, all) or err
    report(scan_note, speak)
  end)
  return "Ищу блютуз-устройства, это до полуминуты."
end

local function connect(target)
  local id = begin()
  if not id then return "Секунду, я ещё занят колонкой." end
  local recent = now() - found_at < SCAN_MEMORY
  local aliases = setting("aliases", {})
  if target then
    local pool = {}
    for _, d in ipairs(saved_list()) do pool[#pool + 1] = d end
    for _, d in ipairs(recent and found or {}) do pool[#pool + 1] = d end
    local dev, number = phrases.pick(target, pool, aliases)
    if number then dev = recent and found[number] or nil end
    if dev then
      connect_list(id, { dev }, "voice")
      return "Подключаю: " .. dev.name .. "."
    end
    if number then
      finish(id)
      return "Такого номера нет. Скажите: найди блютуз устройства."
    end
  end
  panel.status(function(data, err)
    if not alive(id) then return end
    if not data then
      finish(id)
      return report(err, true)
    end
    local list = remember(data)
    if target then
      local dev = phrases.pick(target, data.devices or {}, aliases)
      if dev then return connect_list(id, { dev }, "voice") end
    elseif source_ready(data) then
      finish(id)
      set("ours", true)
      return report("Уже подключено: " .. name_of(data.active_mac, list) .. ".", true)
    elseif #list > 0 then
      return connect_list(id, candidates(list), "voice")
    end
    -- незнакомое устройство: ищем
    scan(id, function(result, scan_err)
      if not result then
        finish(id)
        return report(scan_err, true)
      end
      local answer = scan_result(result, false)
      local dev = target and phrases.pick(target, found, aliases) or (not target and #found == 1 and found[1]) or nil
      if dev then return connect_list(id, { dev }, "voice") end
      finish(id)
      report(answer, true)
    end)
  end)
  return "Подключаю колонку."
end

-- Вернуть Bluetooth в обычный режим. Без смены режима ядро подключило бы колонку снова.
function release(id, data, done)
  local function to_sink()
    panel.act({ action = "mode", mode = "sink" }, function(ok, err)
      if not alive(id) then return end
      finish(id)
      if ok then
        set("ours", nil)
        restore_volume()
      end
      done(ok ~= nil, err)
    end)
  end
  local mac = type(data.active_mac) == "string" and data.active_mac ~= "" and data.active_mac or nil
  if not mac then return to_sink() end
  panel.act({ action = "disconnect", mac = mac }, function()
    if alive(id) then to_sink() end
  end)
end

local function disconnect(speak)
  if minutes("hold_minutes", 30) > 0 then set("hold_until", now() + minutes("hold_minutes", 30)) end
  -- запрос на подключение уже ушёл в панель, прервать его нельзя: отменим, когда ответит
  if op and op.connecting then
    op.cancel = true
    return "Отменяю подключение."
  end
  op, scanning = nil, false
  local id = begin()
  panel.status(function(data, err)
    if not alive(id) then return end
    if not data then
      finish(id)
      return report(err, speak)
    end
    if data.mode ~= "source" then
      finish(id)
      return report("Внешняя колонка не подключена.", speak)
    end
    release(id, data, function(ok, why)
      report(ok and "Отключил. Звук снова на мне." or ("Не получилось отключить. " .. (why or "")), speak)
    end)
  end)
  return "Отключаю колонку."
end

local function forget(target)
  if op and op.connecting then return "Сначала дождусь подключения, потом повторите." end
  local list = saved_list()
  local dev, number
  if target then
    dev, number = phrases.pick(target, list, setting("aliases", {}))
    if number then dev = now() - found_at < SCAN_MEMORY and found[number] or list[number] end
  elseif #list == 1 then
    dev = list[1]
  end
  if not dev then
    if #list == 0 then return "Запомненных колонок нет." end
    local names = {}
    for i, d in ipairs(list) do names[i] = d.name end
    return "Какую забыть? Запомнены: " .. table.concat(names, ", ") .. "."
  end
  op, scanning = nil, false
  local id = begin()
  panel.act({ action = "forget", mac = dev.mac }, function(data, err)
    if not alive(id) then return end
    finish(id)
    if not data then return report(err, true) end
    if type(data.status) == "table" then remember(data.status) end
    if get("last_mac") == dev.mac then set("last_mac", nil) end
    report("Забыл: " .. dev.name .. ".", true)
  end)
  return "Удаляю: " .. dev.name .. "."
end

local function describe(data)
  local list = remember(data)
  if source_ready(data) then return "Звук идёт на: " .. name_of(data.active_mac, list) .. "." end
  local names = {}
  for i, d in ipairs(list) do names[i] = d.name end
  if #names == 0 then return "Внешняя колонка не подключена и ни одной не запомнено." end
  return "Внешняя колонка не подключена. Запомнены: " .. table.concat(names, ", ") .. "."
end

local function status_text()
  local answer
  panel.status(function(data, err)
    answer = data and describe(data) or err
  end, true)
  return answer
end

local function check_text()
  local answer
  panel.status(function(data, err)
    if not data then answer = err return end
    answer = "Связь есть, пароль подошёл. " .. describe(data)
    if #saved_list() == 0 then
      answer = answer .. " Переведите колонку в режим сопряжения, нажмите «Найти устройства»: список появится под кнопками."
    end
  end, true)
  return answer
end

-- Список для кнопок панели: всё, у чего есть имя, колонки первыми.
local function device_prompt(data)
  local audio, other = {}, {}
  for _, d in ipairs(type(data.devices) == "table" and data.devices or {}) do
    if type(d.mac) == "string" and type(d.name) == "string" and d.name ~= "" and d.name:upper() ~= d.mac:upper() then
      local item = { mac = d.mac:upper(), name = d.name, audio = is_audio(d) }
      if item.audio then audio[#audio + 1] = item else other[#other + 1] = item end
    end
  end
  for _, d in ipairs(other) do audio[#audio + 1] = d end
  local options = {}
  found, found_at = {}, now()
  for i = 1, math.min(#audio, 99) do
    local d = audio[i]
    if i <= 8 then found[i] = d end
    local label = d.audio and d.name or (d.name:sub(1, 150) .. " (не колонка)")
    options[i] = { value = d.mac, label = label }
  end
  local count = #options
  options[count + 1] = { value = "again", label = "Искать ещё раз" }
  local message
  if count == 0 then
    message = "Пока ничего не видно. Включите на колонке режим сопряжения, оставьте «Искать ещё раз» и нажмите «Продолжить»."
  else
    message = "Выберите устройство и нажмите «Продолжить», подключу. Нет нужной колонки: выберите «Искать ещё раз»."
  end
  if data.scanning then message = message .. " Поиск ещё идёт." end
  return { message = message, prompt = { step = "device", type = "select", label = "Найденные устройства", options = options } }
end

-- Кнопка не может ждать весь поиск (панель даёт ей 21 секунду, поиск идёт дольше),
-- поэтому ждём 14 секунд и показываем то, что уже видно. Поиск на колонке продолжается.
local function search_button()
  if op and op.connecting then return { message = "Сейчас подключаюсь, повторите чуть позже." } end
  local data, err
  local function read() panel.status(function(d, why) data, err = d, why end, true) end
  read()
  if not data then return { message = err } end
  if not data.scanning and not scanning then
    local failed
    panel.act({ action = "scan" }, function(result, why, status)
      if result then data = result.status or data
      elseif status ~= 0 then failed = why
      else data = nil end
    end, true, 14000)
    if failed then return { message = failed } end
    if not data then read() end
    if not data then return { message = err } end
  end
  remember(data)
  return device_prompt(data)
end

-- «Подключить»: сразу тот же список из сохранённых и найденных.
local function pick_button(req)
  if req.step == "device" and req.value == "again" then return search_button() end
  local data, err
  panel.status(function(d, why) data, err = d, why end, true)
  if not data then return { message = err } end
  remember(data)
  if req.step ~= "device" then return device_prompt(data) end
  local mac, name = tostring(req.value or ""), nil
  for _, d in ipairs(type(data.devices) == "table" and data.devices or {}) do
    if type(d.mac) == "string" and d.mac:upper() == mac then name = d.name end
  end
  if not name then return { message = "Этого устройства уже не видно. Нажмите «Найти устройства»." } end
  local id = begin()
  if not id then return { message = "Ещё занят колонкой, повторите чуть позже." } end
  connect_list(id, { { mac = mac, name = name } }, "voice")
  return { message = "Подключаю: " .. name .. ". Это до минуты." }
end

local function known(target)
  local aliases = setting("aliases", {})
  for _, a in ipairs(aliases) do
    if jarvis.norm(a.say or "") == jarvis.norm(target) then return true end
  end
  local pool = {}
  for _, d in ipairs(saved_list()) do pool[#pool + 1] = d end
  for _, d in ipairs(now() - found_at < SCAN_MEMORY and found or {}) do pool[#pool + 1] = d end
  local dev = phrases.pick(target, pool, aliases)
  return dev ~= nil
end

local function volume(intent)
  local id = begin()
  if not id then return "Секунду, я ещё занят колонкой." end
  panel.status(function(data, err)
    if not alive(id) then return end
    if not data then
      finish(id)
      return report(err, true)
    end
    if not source_ready(data) then
      finish(id)
      return report("Внешняя колонка не подключена.", true)
    end
    panel.music_volume(function(current)
      if not alive(id) then return end
      finish(id)
      if not current then return report("Не удалось узнать громкость.", true) end
      local v = intent.value or math.max(10, math.min(100, current + intent.step))
      if not get("vol_before") then set("vol_before", current) end
      set("vol_mac", data.active_mac)
      panel.set_music_volume(v, function(ok)
        if not ok then return report("Не удалось изменить громкость.", true) end
        keep_volume(data.active_mac, v)
        report("Громкость музыки на колонке: " .. v .. " процентов.", true)
      end)
    end)
  end)
  return "Меняю громкость."
end

local function routes(intent)
  local id = begin()
  if not id then return "Секунду, я ещё занят колонкой." end
  panel.act({ action = "routes", music = intent.music, voice = intent.voice, sounds = intent.voice }, function(data, err)
    if not alive(id) then return end
    finish(id)
    if not data then return report(err, true) end
    local text = intent.music and intent.voice and "Теперь всё идёт на колонку."
      or intent.music and "Музыка на колонке, отвечаю сам."
      or "Отвечаю через колонку, музыка на мне."
    report(text, true)
  end)
  return "Переключаю."
end

local function run(intent)
  if intent.action == "volume" then return volume(intent) end
  if intent.action == "routes" then return routes(intent) end
  if intent.action == "scan" then return do_scan(intent.all, true) end
  if intent.action == "connect" then return connect(intent.target) end
  if intent.action == "disconnect" then return disconnect(true) end
  if intent.action == "forget" then return forget(intent.target) end
  if intent.action == "status" then return status_text() end
end

-- ---------- автоматика ----------

local function night()
  if not setting("quiet", false) then return false end
  local function parse(s)
    local h, m = tostring(s or ""):match("^(%d%d?):(%d%d)$")
    return h and tonumber(h) * 60 + tonumber(m) or nil
  end
  local from, to = parse(setting("quiet_from", "23:00")), parse(setting("quiet_to", "08:00"))
  if not from or not to then return false end
  local d = jarvis.date()
  local t = d.hour * 60 + d.min
  if from <= to then return from == to or (t >= from and t < to) end
  return t >= from or t < to
end

local function held()
  local until_ = get("hold_until")
  return type(until_) == "number" and now() < until_
end

local function auto_allowed()
  if held() or night() or op then return false end
  if last_fail and now() - last_fail < minutes("retry_minutes", 5) then return false end
  local password = jarvis.settings.panel_password
  return type(password) == "string" and password ~= ""
end

local function on_music_start()
  if not auto_allowed() then return end
  local id = begin()
  panel.status(function(data, err)
    if not alive(id) then return end
    if not data then
      finish(id)
      last_fail = now()
      return jarvis.status(err)
    end
    local list = remember(data)
    if source_ready(data) then return finish(id) end
    -- телефон играет через Джарвиса: не отбираем у него Bluetooth
    if phone_connected(data) or #list == 0 then return finish(id) end
    connect_list(id, candidates(list), "auto")
  end)
end

local function keep_always()
  if now() - last_always < 60000 or not auto_allowed() then return end
  last_always = now()
  local id = begin()
  panel.status(function(data)
    if not alive(id) then return end
    if not data or data.mode == "source" or phone_connected(data) then return finish(id) end
    local list = remember(data)
    if #list == 0 then return finish(id) end
    if data.auto_connect == false then
      panel.act({ action = "routes", auto_connect = true }, function() end)
    end
    connect_list(id, candidates(list), "auto")
  end)
end

local function idle_release()
  if op or not get("ours") then return end
  local limit = minutes("idle_minutes", 10)
  local quiet_since = get("quiet_since")
  if limit <= 0 or not quiet_since or now() - quiet_since < limit then return end
  local id = begin()
  set("quiet_since", now()) -- при ошибке повторим через тот же срок
  panel.status(function(data)
    if not alive(id) then return end
    if not data then return finish(id) end
    if data.mode ~= "source" then
      finish(id)
      return set("ours", nil)
    end
    release(id, data, function(ok)
      if ok then jarvis.status("Музыки давно нет, отпустил колонку.") end
    end)
  end)
end

local last_check = 0

-- Колонку выключили или отключили в панели: вернуть громкость.
local function watch_volume()
  if op or not get("vol_before") or now() - last_check < 30000 then return end
  last_check = now()
  panel.status(function(data)
    if data and not op and not source_ready(data) then restore_volume() end
  end)
end

local function tick()
  watch_volume()
  local ok, s = pcall(jarvis.music.spectrum)
  if not ok or type(s) ~= "table" then return end
  local playing = s.playing == true or (type(s.track) == "table" and s.track.playing == true)
  local mode = setting("auto_mode", "music")
  if playing then
    local fresh = not last_playing or now() - last_playing > SESSION_GAP
    last_playing = now()
    if get("quiet_since") then set("quiet_since", nil) end
    if fresh and mode == "music" then on_music_start() end
  else
    if not get("quiet_since") then set("quiet_since", now()) end
    if mode == "music" then idle_release() end
  end
  if mode == "always" then keep_always() end
end

local function start()
  jarvis.status(type(jarvis.settings.panel_password) == "string" and jarvis.settings.panel_password ~= ""
    and "Готов" or "Укажите пароль панели в настройках")
end

return {
  init = function()
    set("quiet_since", nil)
    start()
    jarvis.timers.every(2000, tick)
  end,

  configure = function()
    panel.reset()
    op, scanning, last_fail, last_always = nil, false, nil, 0
    set("hold_until", nil)
    start()
  end,

  command = function(text)
    local intent = phrases.parse(text, known, now() - found_at < SCAN_MEMORY)
    if not intent then return nil end
    return run(intent)
  end,

  tools = {
    {
      name = "bt_speaker",
      description = "Внешняя Bluetooth-колонка или наушники, на которые колонка выводит звук: поиск, подключение, отключение, состояние. Не для подключения телефона к этой колонке.",
      parameters = {
        type = "object",
        properties = {
          action = { type = "string", enum = { "scan", "connect", "disconnect", "status", "forget", "volume", "routes" } },
          value = { type = "integer", description = "volume: громкость музыки на колонке 10..100" },
          music = { type = "boolean", description = "routes: выводить музыку на колонку" },
          voice = { type = "boolean", description = "routes: выводить ответы на колонку" },
          device = { type = "string", description = "Название или номер из поиска, если пользователь его назвал" },
        },
        required = { "action" },
      },
      handler = function(args)
        args = type(args) == "table" and args or {}
        local target = type(args.device) == "string" and args.device ~= "" and args.device or nil
        local intent = { action = args.action, target = target, all = true }
        if args.action == "volume" then
          if not tonumber(args.value) then return "Укажите громкость от 10 до 100." end
          intent.value = math.floor(math.max(10, math.min(100, tonumber(args.value))))
        elseif args.action == "routes" then
          intent.music, intent.voice = args.music ~= false, args.voice ~= false
        end
        return run(intent) or "Неизвестное действие."
      end,
    },
  },

  panel_action = function(req)
    if req.action == "check" then return { message = check_text() } end
    if req.action == "scan" and req.step ~= "device" then return search_button() end
    if req.action == "connect" or req.action == "scan" then return pick_button(req) end
    if req.action == "disconnect" then return { message = disconnect(false) } end
    return { message = "Неизвестная кнопка." }
  end,

  page_render = function()
    local options = { { value = "", label = "Последняя подключённая" } }
    panel.status(function(data)
      if data then remember(data) end
    end, true)
    for _, d in ipairs(saved_list()) do options[#options + 1] = { value = d.mac, label = d.name } end
    return { fields = { preferred = { options = options } } }
  end,
}
