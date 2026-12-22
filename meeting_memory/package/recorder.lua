-- 16 kHz 单声道 WAV 录音器：内置麦克风 (I2S 32-bit -> 16-bit)、暂停/继续、
-- 录音文件头修复与待上传队列扫描。
local C = nil

local Recorder = {}

local RATE = 16000
local CHUNK_RAW = 2048 -- 512 个 32-bit I2S 采样
local GAIN = 4         -- 与 xiaozhi 默认 tx_gain_shift=2 一致
local MIN_FREE_BYTES = 30 * 1024 * 1024
local MIN_DURATION_SEC = 1.0

local function now_ms()
  if millis then
    local ok, value = pcall(millis)
    if ok and tonumber(value) then return tonumber(value) end
  end
  if tmr and tmr.now then
    local ok, value = pcall(tmr.now)
    if ok and type(value) == "number" then return math.floor(value / 1000) end
  end
  return 0
end

local function elapsed_since(now, then_ms)
  return (now - then_ms) % 4294967296
end

local function le16(v)
  v = math.floor(tonumber(v) or 0) % 65536
  return string.char(v % 256, math.floor(v / 256) % 256)
end

local function le32(v)
  v = math.floor(tonumber(v) or 0) % 4294967296
  return string.char(v % 256, math.floor(v / 256) % 256,
    math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end

local function wav_header(data_len)
  data_len = math.floor(data_len or 0)
  return "RIFF" .. le32(36 + data_len) .. "WAVE"
    .. "fmt " .. le32(16) .. le16(1) .. le16(1) .. le32(RATE)
    .. le32(RATE * 2) .. le16(2) .. le16(16)
    .. "data" .. le32(data_len)
end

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

function Recorder.new(APP, config_module)
  C = config_module
  local R = {
    app = APP,
    cfg = APP.cfg,
    dir = APP.cfg.recordings_dir,
    state = "idle", -- idle | recording | paused
    mode = "meeting", -- meeting | voiceprint
    path = nil,
    sidecar_path = nil,
    sidecar = nil,
    fd = nil,
    timer = nil,
    frames = 0,
    level = 0,
    raw_pending = "",
    empty_reads = 0,
    started_ms = 0,
    last_flush_ms = 0,
    error = "",
    max_seconds = 45,
    pending = {},
  }
  local RATE_LOCAL = RATE

  local function ensure_dirs()
    if file and file.mkdir then
      pcall(file.mkdir, APP.cfg.dir)
      pcall(file.mkdir, R.dir)
    end
  end

  function R:basename(path)
    return tostring(path or ""):match("([^/]+)$") or tostring(path or "")
  end

  function R:sidecar_path_for(wav_path)
    return (tostring(wav_path):gsub("%.wav$", ".json"))
  end

  function R:repair_wav(path)
    if not (file and file.open and file.exists and file.exists(path)) then return false end
    local st = file.stat and file.stat(path)
    local size = st and tonumber(st.size) or 0
    if size <= 44 then return false end
    local ok = pcall(function()
      local fd = file.open(path, "r+b")
      if not fd then error("open failed") end
      local head = fd:read(44) or ""
      if head:sub(1, 4) ~= "RIFF" or head:sub(9, 12) ~= "WAVE"
        or head:sub(37, 40) ~= "data" then
        fd:close()
        error("bad wav header")
      end
      fd:seek("set", 4)
      fd:write(le32(size - 8))
      fd:seek("set", 40)
      fd:write(le32(size - 44))
      fd:flush()
      fd:close()
    end)
    return ok
  end

  function R:unique_path(prefix)
    ensure_dirs()
    local stamp = C.filename_stamp()
    for i = 1, 50 do
      local suffix = string.format("%03d", math.random(0, 999))
      local name = prefix .. "_" .. stamp .. "_" .. suffix .. ".wav"
      local path = R.dir .. name
      if not (file.exists and file.exists(path)) then return path end
    end
    return R.dir .. prefix .. "_" .. tostring(now_ms()) .. ".wav"
  end

  local function write_sidecar_file(path, data)
    local raw = encode_json(data)
    if raw and file and file.putcontents then
      return pcall(file.putcontents, path, raw)
    end
    return false
  end
  R.write_sidecar_file = write_sidecar_file

  local function read_json_file(path)
    if not (file and file.exists and file.exists(path)) then return nil end
    local raw = file.getcontents(path)
    return decode_json(raw)
  end
  R.read_json_file = read_json_file

  local function start_i2s()
    if not (i2s and i2s.start) then return false, "I2S 不可用" end
    pcall(function() i2s.stop(0) end)
    local ok, result = pcall(i2s.start, 0, {
      mode = i2s.MODE_MASTER | i2s.MODE_RX,
      rate = RATE_LOCAL,
      bits = 32,
      channel = i2s.CHANNEL_ONLY_LEFT,
      format = i2s.FORMAT_I2S,
      buffer_count = 8,
      buffer_len = 512,
    })
    if not ok then return false, tostring(result) end
    return true
  end

  local function stop_i2s()
    if i2s and i2s.stop then pcall(function() i2s.stop(0) end) end
  end

  local function stop_timer()
    if R.timer then
      pcall(function() R.timer:stop() end)
      pcall(function() R.timer:unregister() end)
      R.timer = nil
    end
  end

  local function safe_call(fn)
    local ok, err = pcall(fn)
    return ok, err
  end

  -- 32-bit I2S 采样（左声道，b23 高 16 位）转 16-bit 单声道 PCM，并做 ×4 增益与限幅。
  local function convert_samples(raw)
    local parts, n, peak = {}, 0, 0
    for i = 1, #raw - 3, 4 do
      local lo = string.byte(raw, i + 2) or 0
      local hi = string.byte(raw, i + 3) or 0
      local v = lo + hi * 256
      if v >= 32768 then v = v - 65536 end
      v = v * GAIN
      if v > 32767 then v = 32767 elseif v < -32768 then v = -32768 end
      local av = v < 0 and -v or v
      if av > peak then peak = av end
      if v < 0 then v = v + 65536 end
      n = n + 1
      parts[n] = string.char(v % 256, (v // 256) % 256)
    end
    return table.concat(parts), n, peak
  end

  function R:_finish_stream(update_header)
    stop_timer()
    stop_i2s()
    if R.fd then
      local fd = R.fd
      R.fd = nil
      if update_header then
        safe_call(function()
          fd:seek("set", 0)
          fd:write(wav_header(R.frames * 2))
        end)
      end
      pcall(function() fd:flush() end)
      pcall(function() fd:close() end)
    end
    R.raw_pending = ""
  end

  function R:_fail(message)
    if R.state == "idle" then return end
    local keep = R.frames > 0
    R:_finish_stream(keep)
    R.state = "idle"
    self.error = tostring(message or "录音失败")
    R.level = 0
    if R.on_error then pcall(R.on_error, R.error) end
  end

  local function start_capture_timer()
    stop_timer()
    local timer = tmr.create()
    R.timer = timer
    timer:alarm(10, tmr.ALARM_AUTO, function()
      if R.state ~= "recording" then return end
      local ok, chunk = pcall(i2s.read, 0, CHUNK_RAW, 12)
      if ok and type(chunk) == "string" and #chunk > 0 then
        R.empty_reads = 0
        R.raw_pending = R.raw_pending .. chunk
        while #R.raw_pending >= CHUNK_RAW and R.state == "recording" do
          local raw = R.raw_pending:sub(1, CHUNK_RAW)
          R.raw_pending = R.raw_pending:sub(CHUNK_RAW + 1)
          local pcm, n, peak = convert_samples(raw)
          if not R.fd then
            R:_fail("录音文件已关闭")
            return
          end
          local wok, wres = pcall(function() return R.fd:write(pcm) end)
          if not wok or wres == false or wres == nil then
            R:_fail("写入录音文件失败")
            return
          end
          R.frames = R.frames + n
          R.level = peak / 32768
        end
      else
        R.empty_reads = R.empty_reads + 1
        if R.empty_reads > 400 then
          R:_fail("麦克风没有返回数据")
          return
        end
      end

      local now = now_ms()
      if R.fd and elapsed_since(now, R.last_flush_ms) >= 1000 then
        pcall(function() R.fd:flush() end)
        R.last_flush_ms = now
      end

      if R.mode == "voiceprint" and R.max_seconds and R.max_seconds > 0
        and (R.frames / RATE_LOCAL) >= R.max_seconds and R.state == "recording" then
        local result, err = R:stop()
        if R.on_voice_complete then pcall(R.on_voice_complete, result, err) end
      end
    end)
  end
  R.start_capture_timer = start_capture_timer

  function R:is_active()
    return self.state == "recording" or self.state == "paused"
  end

  function R:is_recording()
    return self.state == "recording"
  end

  function R:elapsed()
    return self.frames / RATE_LOCAL
  end

  function R:start(meta)
    if self.state ~= "idle" then return false, "已有录音正在进行" end
    meta = meta or {}
    if not (i2s and i2s.start and tmr and tmr.create) then
      return false, "音频接口不可用"
    end
    ensure_dirs()
    if file and file.fsinfo then
      local remain = file.fsinfo()
      if tonumber(remain) and tonumber(remain) < MIN_FREE_BYTES then
        return false, "SD 卡剩余空间不足"
      end
    end
    local path = self:unique_path("record")
    local fd = file.open(path, "w+b")
    if not fd then return false, "无法创建录音文件" end
    local header_ok = pcall(function()
      fd:write(wav_header(0))
      fd:flush()
    end)
    if not header_ok then
      pcall(function() fd:close() end)
      pcall(file.remove, path)
      return false, "无法写入录音文件"
    end
    local recorded_at = C.now_string()
    local sidecar = {
      title = tostring(meta.title or ""),
      project = tostring(meta.project or ""),
      template_key = tostring(meta.template_key or ""),
      recorded_at = recorded_at,
      uploaded = false,
      uid = "",
      last_error = "",
      duration_sec = 0,
      source = "internal",
    }
    local sidecar_path = self:sidecar_path_for(path)
    write_sidecar_file(sidecar_path, sidecar)
    local ok_i2s, err_i2s = start_i2s()
    if not ok_i2s then
      pcall(function() fd:close() end)
      pcall(file.remove, path)
      pcall(file.remove, sidecar_path)
      return false, err_i2s or "麦克风初始化失败"
    end
    self.mode = "meeting"
    self.path = path
    self.sidecar_path = sidecar_path
    self.sidecar = sidecar
    self.fd = fd
    self.frames = 0
    self.level = 0
    self.raw_pending = ""
    self.empty_reads = 0
    self.error = ""
    self.started_ms = now_ms()
    self.last_flush_ms = self.started_ms
    self.state = "recording"
    start_capture_timer()
    return true
  end

  function R:start_voice(max_seconds)
    if self.state ~= "idle" then return false, "已有录音正在进行" end
    if not (i2s and i2s.start and tmr and tmr.create) then
      return false, "音频接口不可用"
    end
    ensure_dirs()
    local path = self:unique_path("voice")
    local fd = file.open(path, "w+b")
    if not fd then return false, "无法创建声纹样本文件" end
    local ok_header = pcall(function()
      fd:write(wav_header(0))
      fd:flush()
    end)
    if not ok_header then
      pcall(function() fd:close() end)
      pcall(file.remove, path)
      return false, "无法写入声纹样本文件"
    end
    local ok_i2s, err_i2s = start_i2s()
    if not ok_i2s then
      pcall(function() fd:close() end)
      pcall(file.remove, path)
      return false, err_i2s or "麦克风初始化失败"
    end
    self.mode = "voiceprint"
    self.path = path
    self.sidecar_path = nil
    self.sidecar = nil
    self.fd = fd
    self.frames = 0
    self.level = 0
    self.raw_pending = ""
    self.empty_reads = 0
    self.error = ""
    self.max_seconds = math.max(10, math.min(120, tonumber(max_seconds) or 45))
    self.started_ms = now_ms()
    self.last_flush_ms = self.started_ms
    self.state = "recording"
    start_capture_timer()
    return true
  end

  function R:pause()
    if self.state ~= "recording" then return false, "当前没有正在进行的录音" end
    stop_timer()
    stop_i2s()
    if self.fd then pcall(function() self.fd:flush() end) end
    self.state = "paused"
    self.level = 0
    return true
  end

  function R:resume()
    if self.state ~= "paused" then return false, "当前不在暂停状态" end
    local ok, err = start_i2s()
    if not ok then
      self.error = err or "麦克风恢复失败"
      return false, self.error
    end
    self.raw_pending = ""
    self.empty_reads = 0
    self.last_flush_ms = now_ms()
    self.state = "recording"
    start_capture_timer()
    return true
  end

  function R:stop()
    if self.state == "idle" then return nil, "没有正在进行的录音" end
    local mode = self.mode
    local path = self.path
    local sidecar_path = self.sidecar_path
    local sidecar = self.sidecar
    local frames = self.frames
    self:_finish_stream(true)
    local duration = frames / RATE_LOCAL
    self.state = "idle"
    self.mode = "meeting"
    self.path = nil
    self.sidecar_path = nil
    self.sidecar = nil
    self.frames = 0
    self.level = 0
    self.max_seconds = 45
    if not path then return nil, "录音文件丢失" end
    if frames == 0 or duration < MIN_DURATION_SEC then
      pcall(file.remove, path)
      if sidecar_path then pcall(file.remove, sidecar_path) end
      self.error = "录音时间太短，已丢弃"
      return nil, self.error, { short = true, mode = mode }
    end
    if mode == "meeting" then
      sidecar = sidecar or {}
      sidecar.duration_sec = math.floor(duration * 10 + 0.5) / 10
      if sidecar_path then write_sidecar_file(sidecar_path, sidecar) end
      return {
        kind = "meeting",
        path = path,
        sidecar_path = sidecar_path,
        sidecar = sidecar,
        duration = duration,
        frames = frames,
      }
    end
    return {
      kind = "voiceprint",
      path = path,
      duration = duration,
      frames = frames,
    }
  end

  function R:scan_pending()
    ensure_dirs()
    local items = {}
    local entries = {}
    if file and file.listdir then
      local ok, list = pcall(file.listdir, R.dir)
      if ok and type(list) == "table" then entries = list end
    end
    for _, entry in ipairs(entries) do
      local name = type(entry) == "table" and entry.name or tostring(entry)
      if type(name) == "string" and name:lower():match("%.wav$") then
        local path = R.dir .. name
        if name:lower():match("^voice_") then
          pcall(file.remove, path)
        else
          local ok_repair = self:repair_wav(path)
          local st = file.stat and file.stat(path)
          local repaired = ok_repair == true
          local size = st and tonumber(st.size) or 0
          local json_path = self:sidecar_path_for(path)
          local sidecar = read_json_file(json_path)
          if not sidecar then
            local recorded_at = C.now_string()
            sidecar = {
              title = "",
              project = self.cfg.project ~= "" and self.cfg.project or "未归类",
              template_key = self.cfg.template or "",
              recorded_at = recorded_at,
              uploaded = false,
              uid = "",
              last_error = "",
              duration_sec = math.floor((size > 44 and (size - 44) / (RATE_LOCAL * 2) or 0) * 10) / 10,
              recovered = true,
              source = "internal",
            }
            write_sidecar_file(json_path, sidecar)
          end
          if sidecar.uploaded then
            pcall(file.remove, path)
            pcall(file.remove, json_path)
          elseif size > 44 and repaired then
            if not tonumber(sidecar.duration_sec) or tonumber(sidecar.duration_sec) <= 0 then
              sidecar.duration_sec = math.floor(((size - 44) / (RATE_LOCAL * 2)) * 10 + 0.5) / 10
            end
            items[#items + 1] = {
              name = name,
              path = path,
              json_path = json_path,
              sidecar = sidecar,
              size = size,
            }
          else
            pcall(file.remove, path)
            pcall(file.remove, json_path)
          end
        end
      end
    end
    table.sort(items, function(a, b)
      local ra = tostring(a.sidecar.recorded_at or "")
      local rb = tostring(b.sidecar.recorded_at or "")
      if ra == rb then return tostring(a.name) > tostring(b.name) end
      return ra > rb
    end)
    self.pending = items
    return items
  end

  function R:update_sidecar(item, changes)
    if not item then return false end
    for k, v in pairs(changes or {}) do item.sidecar[k] = v end
    if item.json_path and item.sidecar then
      return write_sidecar_file(item.json_path, item.sidecar)
    end
    return false
  end

  function R:delete_pending(item)
    if not item then return false end
    if item.path then pcall(file.remove, item.path) end
    if item.json_path then pcall(file.remove, item.json_path) end
    return true
  end

  function R:find_pending(path)
    for _, item in ipairs(self.pending or {}) do
      if item.path == path then return item end
    end
    return nil
  end

  ensure_dirs()
  return R
end

return Recorder
