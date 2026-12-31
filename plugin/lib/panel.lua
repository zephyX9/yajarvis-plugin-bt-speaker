-- Клиент панели самой колонки: вход по паролю и /api/bluetooth.
-- sync = true нужен там, где ответ требуется сразу (кнопки и страница настроек).
local M = {}
local PORTS = { 8080, 8088, 8081, 8090 }
local base, cookie
local bad_password = false

function M.reset()
  base, cookie, bad_password = nil, nil, false
end

local function decode(body)
  local ok, v = pcall(jarvis.json.decode, body or "")
  if ok and type(v) == "table" then return v end
  return nil
end

local function http(url, opts, sync, cb)
  if sync then
    local ok, res = pcall(jarvis.fetch, url, opts)
    if not ok then res = { ok = false, status = 0 } end
    return cb(res)
  end
  local ok = pcall(jarvis.fetch_async, url, opts, cb)
  if not ok then cb({ ok = false, status = 0 }) end
end

-- Пароль уходит только туда, где отвечает это же ядро: если сеть плагинов
-- пущена через VPN, на 127.0.0.1 окажется чужой компьютер.
local function find_base(sync, cb)
  if base then return cb(base) end
  local fixed = math.floor(tonumber(jarvis.settings.panel_port) or 0)
  local ports = fixed > 0 and { fixed } or PORTS
  local function try(i)
    if not ports[i] then return cb(nil) end
    local url = "http://127.0.0.1:" .. ports[i]
    http(url .. "/healthz", { timeout_ms = 3000 }, sync, function(res)
      local v = res.ok and decode(res.body)
      if v and v.ready and v.version == jarvis.version then
        base = url
        return cb(base)
      end
      try(i + 1)
    end)
  end
  try(1)
end

local function login(sync, cb)
  local password = jarvis.settings.panel_password
  if type(password) ~= "string" or password == "" then
    return cb("Укажите пароль панели в настройках плагина Блютуз-колонка.")
  end
  if bad_password then return cb("Пароль панели не подошёл. Проверьте его в настройках плагина.") end
  http(base .. "/api/login", {
    method = "POST", timeout_ms = 8000,
    headers = { ["x-jarvis"] = "1", ["content-type"] = "application/json" },
    body = jarvis.json.encode({ password = password }),
  }, sync, function(res)
    if res.ok then
      local set = res.headers and res.headers["set-cookie"]
      cookie = type(set) == "string" and set:match("jarvis_session[%w_]*=[^;\n]+") or nil
      if cookie then return cb(nil) end
      return cb("Панель не выдала вход.")
    end
    if res.status == 401 then
      bad_password = true
      return cb("Пароль панели не подошёл. Проверьте его в настройках плагина.")
    end
    if res.status == 429 then return cb("Панель временно не пускает после неудачных входов. Попробуйте позже.") end
    if res.status == 426 then return cb("В панели включён режим только HTTPS, плагин с ним не работает.") end
    cb("Не удалось войти в панель колонки.")
  end)
end

-- cb(data, err, status). status == 0: ответа не дождались, дело могло выполниться.
local function call(path, method, body, sync, cb, again, wait)
  find_base(sync, function(url)
    if not url then return cb(nil, "Не нашёл панель колонки. Проверьте порт и что сеть плагинов идёт не через VPN.", -1) end
    local function send()
      local opts = {
        method = method, timeout_ms = wait or 25000,
        headers = { ["x-jarvis"] = "1", ["content-type"] = "application/json", cookie = cookie },
      }
      if body then opts.body = jarvis.json.encode(body) end
      http(url .. path, opts, sync, function(res)
        if res.status == 401 and not again then
          cookie = nil
          return call(path, method, body, sync, cb, true, wait)
        end
        local v = decode(res.body)
        if res.ok and v then return cb(v, nil, res.status) end
        if res.status == 0 then
          base = nil
          return cb(nil, "Панель колонки не ответила вовремя.", 0)
        end
        cb(nil, v and type(v.error) == "string" and v.error or ("Панель ответила ошибкой " .. tostring(res.status) .. "."), res.status)
      end)
    end
    if cookie then return send() end
    login(sync, function(err)
      if err then return cb(nil, err, -1) end
      send()
    end)
  end)
end

function M.status(cb, sync) call("/api/bluetooth", "GET", nil, sync, cb) end
function M.act(body, cb, sync, wait) call("/api/bluetooth", "POST", body, sync, cb, false, wait) end

-- Громкость музыки Джарвиса (ползунок «Динамик» в панели), 10..100.
function M.music_volume(cb)
  call("/api/state", "GET", nil, false, function(data)
    local s = data and data.settings
    cb(type(s) == "table" and tonumber(s.music_volume) or nil)
  end)
end
function M.set_music_volume(v, cb)
  call("/api/settings", "PUT", { music_volume = v }, false, function(data) cb(data ~= nil) end)
end

return M
