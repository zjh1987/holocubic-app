-- 配置读写、路径与时间工具。
local C = {}

local DEFAULTS = {
  server = "http://192.168.110.14:8000",
  fallback_server = "",
  username = "",
  cookie = "",
  cookie_host = "",
  trust_self_signed = false,
  ca_pem = "",
  remember = true,
  project = "",
  template = "",
  title = "",
  audio_source = "internal",
  bt_name = "",
  bt_addr = "",
  bt_addr_type = 0,
  bt_paired = false,
  voiceprint_name = "",
  tap_enabled = false,
  tap_threshold_mg = 15,
  tap_window_ms = 1800,
  tap_settle_ms = 400,
}

local FIELD_TYPES = {
  server = "string",
  fallback_server = "string",
  username = "string",
  cookie = "string",
  cookie_host = "string",
  trust_self_signed = "boolean",
  ca_pem = "string",
  remember = "boolean",
  project = "string",
  template = "string",
  title = "string",
  audio_source = "string",
  bt_name = "string",
  bt_addr = "string",
  bt_addr_type = "number",
  bt_paired = "boolean",
  voiceprint_name = "string",
  tap_enabled = "boolean",
  tap_threshold_mg = "number",
  tap_window_ms = "number",
  tap_settle_ms = "number",
}

local function encode_json(value)
  if json and json.encode then
    local ok, raw = pcall(json.encode, value)
    if ok and type(raw) == "string" then return raw end
  end
  if sjson and sjson.encode then
    local ok, raw = pcall(sjson.encode, value)
    if ok and type(raw) == "string" then return raw end
  end
  return nil
end

local function decode_json(raw)
  if type(raw) ~= "string" or raw == "" then return nil end
  if json and json.decode then
    local ok, value = pcall(json.decode, raw)
    if ok and type(value) == "table" then return value end
  end
  if sjson and sjson.decode then
    local ok, value = pcall(sjson.decode, raw)
    if ok and type(value) == "table" then return value end
  end
  return nil
end

function C.normalize_url(raw)
  local value = tostring(raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if value == "" then return "" end
  if not value:lower():match("^https?://") then
    local host = value:match("^([^/]+)") or ""
    local public = host:find("%.") ~= nil and host:find(":") == nil
      and not host:match("^%d+%.%d+%.%d+%.%d+$")
    value = (public and "https://" or "http://") .. value
  end
  return (value:gsub("/+$", ""))
end

function C.join_url(base, path)
  base = tostring(base or ""):gsub("/+$", "")
  if path == nil or path == "" then return base end
  if path:sub(1, 1) ~= "/" then path = "/" .. path end
  return base .. path
end

function C.url_host(base)
  local rest = tostring(base or ""):match("^%a+://([^/]+)") or ""
  rest = rest:gsub(":%d+$", "")
  return rest:lower()
end

function C.urlencode(value)
  return (tostring(value or ""):gsub("[^%w%-_%.~]", function(ch)
    return string.format("%%%02X", string.byte(ch))
  end))
end

function C.now_table()
  if time and time.getlocal then
    local ok, t = pcall(time.getlocal)
    if ok and type(t) == "table" and tonumber(t.year) and tonumber(t.year) >= 2020 then
      return {
        year = tonumber(t.year),
        mon = tonumber(t.mon) or 1,
        day = tonumber(t.day) or 1,
        hour = tonumber(t.hour) or 0,
        min = tonumber(t.min) or 0,
        sec = tonumber(t.sec) or 0,
      }
    end
  end
  return nil
end

function C.now_string()
  local t = C.now_table()
  if not t then return "" end
  return string.format("%04d-%02d-%02d %02d:%02d:%02d",
    t.year, t.mon, t.day, t.hour, t.min, t.sec)
end

function C.filename_stamp()
  local t = C.now_table()
  if not t then
    local sec = 0
    if time and time.get then
      local ok, v = pcall(time.get)
      if ok and tonumber(v) then sec = math.floor(v) end
    end
    return "t" .. tostring(sec)
  end
  return string.format("%04d%02d%02d-%02d%02d%02d",
    t.year, t.mon, t.day, t.hour, t.min, t.sec)
end

function C.safe_name(name)
  local base = tostring(name or ""):gsub("^.*[\\/]", "")
  base = base:gsub("[^%w%._%-]", "_")
  if base == "" then base = "file" end
  return base
end

function C.new(dir)
  local cfg = {}
  for k, v in pairs(DEFAULTS) do cfg[k] = v end
  cfg.dir = dir
  cfg.config_path = dir .. "config.json"
  cfg.recordings_dir = dir .. "recordings/"
  cfg.uploader_path = dir .. "modules/mm_upload.so"

  function cfg:load()
    if not (file and file.exists and file.exists(self.config_path)) then return self end
    local raw = file.getcontents and file.getcontents(self.config_path)
    local data = decode_json(raw)
    if type(data) == "table" then
      for key, kind in pairs(FIELD_TYPES) do
        local value = data[key]
        if value ~= nil then
          if kind == "string" and type(value) == "string" then
            self[key] = value
          elseif kind == "boolean" and type(value) == "boolean" then
            self[key] = value
          elseif kind == "number" and tonumber(value) then
            self[key] = math.floor(tonumber(value))
          end
        end
      end
    end
    self.server = C.normalize_url(self.server)
    if self.server == "" then self.server = DEFAULTS.server end
    self.fallback_server = C.normalize_url(self.fallback_server)
    if self.audio_source ~= "ble" then self.audio_source = "internal" end
    if self.bt_addr_type ~= 0 and self.bt_addr_type ~= 1 then self.bt_addr_type = 0 end
    self.tap_threshold_mg = math.max(8, math.min(2000, math.floor(tonumber(self.tap_threshold_mg) or 15)))
    self.tap_window_ms = math.max(600, math.min(4000, math.floor(tonumber(self.tap_window_ms) or 1800)))
    self.tap_settle_ms = math.max(200, math.min(1200, math.floor(tonumber(self.tap_settle_ms) or 400)))
    return self
  end

  function cfg:data()
    local out = {}
    for key in pairs(FIELD_TYPES) do out[key] = self[key] end
    return out
  end

  function cfg:save()
    local raw = encode_json(self:data())
    if not raw then return false, "json encode failed" end
    if not (file and file.putcontents) then return false, "file API unavailable" end
    -- SD 卡上直接覆盖写入小配置文件，避免 rename 覆盖已存在文件时的平台差异。
    local ok = pcall(file.putcontents, self.config_path, raw)
    return ok and true or false, ok and nil or "write config failed"
  end

  function cfg:apply(doc)
    if type(doc) ~= "table" then return end
    local function str(key, max_len)
      local v = doc[key]
      if type(v) == "string" then
        if max_len and #v > max_len then v = v:sub(1, max_len) end
        self[key] = v
      end
    end
    local function bool(key)
      local v = doc[key]
      if type(v) == "boolean" then self[key] = v end
    end
    local function num(key, min, max)
      local v = tonumber(doc[key])
      if v then
        if v < min then v = min elseif v > max then v = max end
        self[key] = math.floor(v)
      end
    end
    str("server", 512); self.server = C.normalize_url(self.server)
    if self.server == "" then self.server = DEFAULTS.server end
    str("fallback_server", 512); self.fallback_server = C.normalize_url(self.fallback_server)
    str("username", 128)
    str("ca_pem", 8192)
    bool("trust_self_signed")
    bool("remember")
    str("project", 128)
    str("template", 96)
    str("title", 120)
    str("voiceprint_name", 64)
    str("audio_source", 16)
    if self.audio_source ~= "internal" and self.audio_source ~= "ble" then self.audio_source = "internal" end
    bool("tap_enabled")
    num("tap_threshold_mg", 8, 2000)
    num("tap_window_ms", 600, 4000)
    num("tap_settle_ms", 200, 1200)
  end

  return cfg
end

return C
