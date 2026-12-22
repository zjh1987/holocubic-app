-- 会议记忆 · HoloCubic 录音端
-- 参考 meeting-memory Windows 客户端：登录、项目/模板、16 kHz WAV 录音（暂停/继续）、
-- 自动上传、处理状态跟踪、待上传重试、崩溃恢复、BLE 外置拾音器管理、声纹登记与 Web 配置页。
local APP_KEY = "APP_MEETING_MEMORY"
local VERSION = "1.1.1"
local TILT_HOLD_MS = 1000 -- 倾斜需持续保持 1 秒才切换标签

local old = rawget(_G, APP_KEY)
if old and old.shutdown then pcall(old.shutdown, "reload") end

local function resolve_dir()
  if app and type(app.current) == "function" then
    local ok, cur = pcall(app.current)
    if ok and type(cur) == "table" and type(cur.entry) == "string" then
      local dir = cur.entry:match("^(.*/)[^/]+$")
      if dir then return dir end
    end
  end
  return "/sd/apps/meeting_memory/"
end

local DIR = resolve_dir()
local Cfg = dofile(DIR .. "config.lua")
local ApiMod = dofile(DIR .. "api.lua")
local RecMod = dofile(DIR .. "recorder.lua")
local BleMod = dofile(DIR .. "bluetooth.lua")
local GestureMod = dofile(DIR .. "gesture.lua")

local function now_ms()
  if millis then
    local ok, v = pcall(millis)
    if ok and tonumber(v) then return tonumber(v) end
  end
  if tmr and tmr.now then
    local ok, v = pcall(tmr.now)
    if ok and type(v) == "number" then return math.floor(v / 1000) end
  end
  return 0
end

local function elapsed(now, then_ms)
  return (now - then_ms) % 4294967296
end

local cfg = Cfg.new(DIR)
cfg:load()

local APP = {
  running = true,
  version = VERSION,
  dir = DIR,
  cfg = cfg,
  page = 1,
  pending_index = 1,
  timers = {},
  upload = nil,
  upload_active = false,
  upload_percent = 0,
  upload_error = "",
  processing = nil,
  processing_timer = nil,
  voice = {
    state = "idle", -- idle | recording | ready | uploading | done | error
    path = nil,
    duration = 0,
    name = "",
    error = "",
    message = "",
  },
  status_message = "",
  status_kind = "muted",
  status_ts = 0,
  session_retry_at = 0,
  login_busy = false,
  next_auto_upload_ms = 0,
  ui = nil,
  web = nil,
  last_tick = 0,
  imu_bound = false,
  gesture = {
    armed = false,
    neutral_since = nil,
    last_ms = nil,
    candidate = nil,
    candidate_since = 0,
    last_trigger_ms = 0,
  },
}

APP.api = ApiMod.new(APP, Cfg)
APP.rec = RecMod.new(APP, Cfg)
APP.ble = BleMod.new(APP, Cfg)
APP.gesture_mod = GestureMod.new(APP)
APP.gesture_mod.on_taps = function(count) APP:on_tap_gesture(count) end
APP.pending = APP.rec:scan_pending()
_G[APP_KEY] = APP

-- ---------- 状态提示与页面 ----------
function APP:set_status(text, kind)
  self.status_message = tostring(text or "")
  self.status_kind = kind or "info"
  self.status_ts = now_ms()
  if self.ui then self.ui:mark_dirty() end
end

function APP:mark_dirty()
  if self.ui then self.ui:mark_dirty() end
end

function APP:clamp_pending_index()
  local count = #(self.pending or {})
  if count == 0 then
    self.pending_index = 1
  elseif self.pending_index < 1 then
    self.pending_index = 1
  elseif self.pending_index > count then
    self.pending_index = count
  end
end

function APP:refresh_pending()
  self.pending = self.rec:scan_pending()
  self:clamp_pending_index()
  self:mark_dirty()
end

function APP:set_page(page)
  if page < 1 then page = 2 elseif page > 2 then page = 1 end
  if self.page == page then return end
  self.page = page
  self:mark_dirty()
end

function APP:page_allowed()
  if self.rec:is_active() then return false end
  if self.voice.state == "recording" then return false end
  if self.upload_active then return false end
  return true
end

-- 录音设备标识：当前固件只有内置 I2S 麦克风可采集音频；后续接入 BLE 音频协议后在这里返回“外置拾音器”。
function APP:audio_device()
  return { kind = "internal", label = "内置麦克风" }
end

-- ---------- 登录与配置 ----------
function APP:after_login()
  if self.api.reset_uploader then self.api:reset_uploader() end
  self:refresh_pending()
  self.next_auto_upload_ms = 0
  self.session_retry_at = 0
  self:set_status("登录成功", "ok")
end

function APP:login(username, password)
  if self.login_busy then return false, "正在登录，请稍候" end
  self.login_busy = true
  self.api:clear_session(true)
  self.cfg.username = tostring(username or self.cfg.username or "")
  local ok, err = self.api:login(self.cfg.username, password)
  self.login_busy = false
  if ok then
    self.cfg:save()
    self:after_login()
    return true
  end
  self.api.logged_in = false
  self.api.last_error = err or "登录失败"
  self:set_status(tostring(err or "登录失败"), "error")
  self:mark_dirty()
  return false, err or "登录失败"
end

function APP:logout()
  self.api:logout()
  self.cfg:save()
  self.next_auto_upload_ms = 0
  self.processing = nil
  self:stop_processing_poll()
  self:set_status("已退出登录", "muted")
  self:mark_dirty()
  return true
end

function APP:save_config(doc)
  self.cfg:apply(doc or {})
  self.cfg:save()
  -- 手动改了敲击参数后，清掉上一次标定结果，避免网页显示过期建议
  if doc and (doc.tap_threshold_mg ~= nil or doc.tap_window_ms ~= nil or doc.tap_settle_ms ~= nil) then
    if self.gesture_mod and not self.gesture_mod.calib.active then
      self.gesture_mod.calib = { active = false }
    end
  end
  -- 关闭敲击手势时：停止检测、取消标定，并清掉屏幕上遗留的敲击提示
  if not self.cfg.tap_enabled and self.gesture_mod then
    self.gesture_mod.calib = { active = false }
    self.gesture_mod:reset()
    local text = tostring(self.status_message or "")
    if text:find("敲击") or text:find("三击") or text:find("双击") or text:find("标定") then
      self.status_message = ""
      self.status_kind = "muted"
    end
  end
  if self.ui then self.ui:mark_dirty() end
  return true
end

function APP:refresh_workspace()
  if not self.api.logged_in then return false, "请先登录" end
  local ok, err = self.api:load_workspace()
  if ok then
    self.api:passage(true)
    self:set_status("已刷新项目与模板", "ok")
  else
    self:set_status(tostring(err or "刷新失败"), "error")
  end
  self:mark_dirty()
  return ok, err
end

-- ---------- 会议录音 ----------
function APP:start_recording()
  if self.rec:is_active() or self.voice.state == "recording" then
    self:set_status("已有录音正在进行", "warn")
    return false, "已有录音正在进行"
  end
  if self.upload_active then
    self:set_status("正在上传，请稍候…", "warn")
    return false, "正在上传，请稍候"
  end
  if not self.api.logged_in then
    self:set_status("请先在网页配置服务器并登录", "warn")
    return false, "请先登录"
  end
  if not (i2s and i2s.start) then
    self:set_status("设备不支持 I2S 录音", "error")
    return false, "I2S 不可用"
  end
  if self.cfg.project == "" then
    if #self.api.projects > 0 then
      self.cfg.project = self.api.projects[1].name
    else
      self.api:load_workspace()
    end
  end
  if self.cfg.project == "" then
    self:set_status("请先在网页选择项目", "warn")
    return false, "请先选择项目"
  end
  if self.cfg.template == "" and #self.api.templates > 0 then
    self.cfg.template = self.api.templates[1].key
  end
  local ok, err = self.rec:start({
    title = self.cfg.title or "",
    project = self.cfg.project,
    template_key = self.cfg.template or "",
  })
  if not ok then
    self:set_status(tostring(err or "录音启动失败"), "error")
    return false, err
  end
  self:set_status("正在录音，结束后会自动上传", "ok")
  self:mark_dirty()
  return true
end

function APP:toggle_pause()
  if self.rec.state == "recording" then
    local ok, err = self.rec:pause()
    if ok then self:set_status("录音已暂停", "warn") else self:set_status(err or "暂停失败", "error") end
    self:mark_dirty()
    return ok
  elseif self.rec.state == "paused" then
    local ok, err = self.rec:resume()
    if ok then self:set_status("正在录音，结束后会自动上传", "ok") else self:set_status(err or "恢复失败", "error") end
    self:mark_dirty()
    return ok
  end
  return false
end

local function make_meeting_job(item)
  local sc = item.sidecar or {}
  return {
    kind = "meeting",
    path = item.path,
    item = item,
    fields = {
      title = tostring(sc.title or ""),
      project_name = tostring(sc.project ~= "" and sc.project or (item.sidecar and item.sidecar.project) or APP.cfg.project or "未归类"),
      template_key = tostring(sc.template_key or ""),
      recorded_at = tostring(sc.recorded_at or ""),
    },
    retry_done = false,
  }
end
APP.make_meeting_job = make_meeting_job

function APP:finish_recording_and_upload()
  if not self.rec:is_active() then return false end
  if self.rec.mode == "voiceprint" then
    return self:stop_voice_recording()
  end
  local result, err = self.rec:stop()
  if not result then
    self.rec:scan_pending()
    self.pending = self.rec.pending
    self:set_status(tostring(err or "录音结束"), "warn")
    self:mark_dirty()
    return false, err
  end
  self:refresh_pending()
  local item = self.rec:find_pending(result.path)
  if not item then
    -- 重新扫描后再找一次
    self:refresh_pending()
    item = self.rec:find_pending(result.path)
  end
  if item then
    self.next_auto_upload_ms = 0
    self:set_status("录音已保存，正在上传…", "ok")
    if self.api.logged_in and not self.upload_active then
      local job = make_meeting_job(item)
      local ok, uerr = self:_start_upload_job(job)
      if not ok then
        self:set_status("录音已保存；" .. tostring(uerr or "稍后自动上传"), "warn")
      end
    else
      self:set_status("录音已保存到待上传列表", "warn")
    end
    self:mark_dirty()
    return true
  end
  self:set_status("录音已保存", "ok")
  self:mark_dirty()
  return true
end

function APP:retry_pending(item)
  if self.rec:is_active() or self.voice.state == "recording" then
    return false, "录音进行中，请先结束录音"
  end
  if not self.api.logged_in then
    return false, "请先登录"
  end
  if self.upload_active then
    return false, "正在上传，请稍候"
  end
  item = item or self.pending[self.pending_index] or self.pending[1]
  if not item then return false, "暂无待上传录音" end
  local job = make_meeting_job(item)
  local ok, err = self:_start_upload_job(job)
  if not ok then
    self:set_status("上传失败：" .. tostring(err or "未知错误"), "error")
    return false, err
  end
  return true
end

function APP:delete_pending(item)
  if not item then return false, "未选择录音" end
  if self.upload and self.upload.path == item.path then
    return false, "该录音正在上传，无法删除"
  end
  self.rec:delete_pending(item)
  self:refresh_pending()
  self:set_status("已删除本地录音", "muted")
  return true
end

function APP:move_pending_index(step)
  local count = #(self.pending or {})
  if count == 0 then return end
  local index = ((self.pending_index - 1 + step) % count) + 1
  self.pending_index = index
  self:mark_dirty()
end

-- ---------- 声纹登记 ----------
function APP:start_voice_recording()
  if self.rec:is_active() or self.voice.state == "recording" then
    return false, "录音进行中，请先结束当前录音"
  end
  if self.upload_active then
    return false, "正在上传，请稍候"
  end
  if not self.api.logged_in then return false, "请先登录" end
  local name = (self.cfg.voiceprint_name or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if name == "" then return false, "请先在网页填写声纹姓名" end
  if self.voice.state == "uploading" then return false, "声纹样本正在上传" end
  if self.voice.path then
    pcall(file.remove, self.voice.path)
    self.voice.path = nil
  end
  self.cfg.voiceprint_name = name
  local passage, perr = self.api:passage()
  local max_seconds = 45
  if passage and tonumber(passage.max_seconds) then
    max_seconds = math.max(10, math.min(120, tonumber(passage.max_seconds)))
  end
  local ok, err = self.rec:start_voice(max_seconds)
  if not ok then
    self.voice.state = "error"; self.voice.error = tostring(err or "声纹录音启动失败")
    self:set_status(self.voice.error, "error")
    return false, self.voice.error
  end
  self.voice.state = "recording"
  self.voice.path = nil
  self.voice.duration = 0
  self.voice.error = ""
  self.voice.message = ""
  self.voice.name = name
  self:set_status("声纹样本录音中，请照网页文本朗读", "info")
  self:mark_dirty()
  return true
end

function APP:on_voice_result(result, err)
  if result and result.kind == "voiceprint" then
    self.voice.state = "ready"
    self.voice.path = result.path
    self.voice.duration = result.duration or 0
    self.voice.error = ""
    self.voice.message = ""
    self:set_status(string.format("声纹样本已录制 %.1f 秒，请在网页上传登记", self.voice.duration), "ok")
  else
    self.voice.state = "error"
    self.voice.path = nil
    self.voice.error = tostring(err or "声纹录音失败")
    self:set_status(self.voice.error, "warn")
  end
  self:mark_dirty()
end

function APP:stop_voice_recording()
  if self.rec.mode ~= "voiceprint" or not self.rec:is_active() then
    -- Voice auto-stopped already; nothing to stop.
    if self.voice.state ~= "recording" then return false, "没有正在进行的声纹录音" end
    return false, "没有正在进行的声纹录音"
  end
  local result, err = self.rec:stop()
  self:on_voice_result(result, err)
  return result ~= nil, err
end

function APP:discard_voice_sample()
  if self.voice.path then pcall(file.remove, self.voice.path) end
  self.voice.state = "idle"
  self.voice.path = nil
  self.voice.duration = 0
  self.voice.error = ""
  self.voice.message = ""
  self:set_status("已丢弃声纹样本", "muted")
  self:mark_dirty()
  return true
end

function APP:upload_voice_sample()
  if self.voice.state == "uploading" then return false, "声纹样本正在上传" end
  if self.voice.state ~= "ready" or not self.voice.path then
    return false, "请先录制声纹样本"
  end
  local name = (self.cfg.voiceprint_name or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if name == "" then return false, "请先填写声纹姓名" end
  self.cfg.voiceprint_name = name
  self.voice.name = name
  local job = {
    kind = "voiceprint",
    path = self.voice.path,
    fields = { name = name },
    retry_done = false,
  }
  local ok, err = self:_start_upload_job(job)
  if ok then
    self.voice.state = "uploading"
    self.voice.error = ""
    self.voice.message = ""
    self:mark_dirty()
  end
  return ok, err
end

-- ---------- 上传调度 ----------
local function parse_error_body(body)
  if type(body) ~= "string" or body == "" then return nil end
  local ok, data = pcall(json.decode, body)
  if not ok then
    local ok2, data2 = pcall(sjson.decode, body)
    if ok2 then data = data2 end
  end
  if type(data) == "table" then
    if type(data.error) == "table" and data.error.message then return tostring(data.error.message) end
    if type(data.error) == "string" then return data.error end
  end
  return nil
end
APP.parse_error_body = parse_error_body

function APP:stop_upload_poll()
  local t = self.timers.upload_poll
  if t then
    pcall(function() t:stop() end)
    pcall(function() t:unregister() end)
    self.timers.upload_poll = nil
  end
end

function APP:ensure_upload_poll()
  if self.timers.upload_poll then return end
  local t = tmr.create()
  self.timers.upload_poll = t
  t:alarm(200, tmr.ALARM_AUTO, function()
    if self.running then self:_upload_tick() end
  end)
end

function APP:_start_upload_job(job)
  if self.upload_active then return false, "正在上传，请稍候" end
  if not self.api.logged_in then return false, "请先登录" end
  if self.rec:is_active() or self.voice.state == "recording" then
    return false, "录音进行中，请先结束录音"
  end
  local ok, err = self.api:start_upload(job.kind, job.path, job.fields, job.base_override)
  if not ok then
    return false, err or "无法启动上传"
  end
  job.sent = 0
  job.total = 0
  self.upload = job
  self.upload_active = true
  self.upload_percent = 0
  self.upload_error = ""
  self.upload_started_ms = now_ms()
  self:ensure_upload_poll()
  self:set_status("正在上传…", "info")
  self:mark_dirty()
  return true
end

function APP:_fail_upload(job, message, status_code)
  local msg = tostring(message or "上传失败")
  self:stop_upload_poll()
  if job.kind == "meeting" then
    local item = job.item or self.rec:find_pending(job.path)
    if item then
      self.rec:update_sidecar(item, { uploaded = false, last_error = msg, duration_sec = item.sidecar.duration_sec })
    end
    self.pending = self.rec.pending
    self.next_auto_upload_ms = now_ms() + 30000
    self:set_status("上传失败：" .. msg .. "（已保留在待上传列表）", "error")
  elseif job.kind == "voiceprint" then
    if self.voice.path == job.path then
      self.voice.state = "ready"
      self.voice.error = msg
      self.voice.message = ""
    end
    self:set_status("声纹上传失败：" .. msg, "error")
  end
  self.upload = nil
  self.upload_active = false
  self.upload_percent = 0
  self.upload_error = msg
  self:mark_dirty()
end

function APP:_succeed_upload(job, data)
  self:stop_upload_poll()
  local uid = data and tostring(data.uid or "") or ""
  if job.kind == "meeting" then
    if uid == "" then
      return self:_fail_upload(job, "服务器没有返回会议编号", 200)
    end
    local item = job.item or self.rec:find_pending(job.path)
    if item then
      self.rec:update_sidecar(item, { uploaded = true, uid = uid, last_error = "" })
    end
    self:refresh_pending()
    self.upload = nil
    self.upload_active = false
    self.upload_percent = 100
    self.upload_error = ""
    self.processing = {
      uid = uid,
      status = "uploading",
      label = "接收中",
      progress = 0,
      error = "",
      done = false,
      failed = false,
      updated_ms = now_ms(),
    }
    self:set_status("上传完成，服务器正在处理…", "ok")
    self:start_processing_poll(true)
    self.next_auto_upload_ms = 0
    self:mark_dirty()
  elseif job.kind == "voiceprint" then
    local matched = self.voice.path == job.path
    pcall(file.remove, job.path)
    if matched then
      self.voice.path = nil
      self.voice.state = "done"
      self.voice.message = "声纹登记成功"
      self.voice.error = ""
    end
    self.upload = nil
    self.upload_active = false
    self.upload_percent = 100
    self.upload_error = ""
    self:set_status("声纹登记成功", "ok")
    self:mark_dirty()
  end
end

function APP:_upload_tick()
  if not self.upload_active or not self.upload then
    self:stop_upload_poll()
    return
  end
  local job = self.upload
  local st = self.api:upload_status()
  local state = st.state or "idle"
  if state == "running" then
    job.sent = tonumber(st.sent) or 0
    job.total = tonumber(st.total) or 0
    if job.total and job.total > 0 then
      self.upload_percent = math.floor(job.sent * 100 / job.total)
    end
    -- UI tick updates the progress bar directly; avoid rebuilding the page every 200 ms.
    return
  end
  if state == "done" then
    local http_status = tonumber(st.http_status) or 0
    local body = st.body or ""
    local err_msg = parse_error_body(body)
    if http_status >= 200 and http_status < 300 then
      local data = nil
      pcall(function()
        local okj, v = pcall(json.decode, body)
        if okj and type(v) == "table" then data = v else
          local ok2, v2 = pcall(sjson.decode, body)
          if ok2 and type(v2) == "table" then data = v2 end
        end
      end)
      if not data then
        return self:_fail_upload(job, "服务器返回了无法识别的内容", http_status)
      end
      return self:_succeed_upload(job, data)
    elseif http_status == 401 then
      self.api:clear_session()
      return self:_fail_upload(job, err_msg or "登录已过期，请重新登录", 401)
    else
      local message = err_msg or (http_status > 0 and ("服务器返回 " .. tostring(http_status)) or "上传失败")
      -- 5xx/网络类错误尝试备用地址一次
      local alt = nil
      if not job.retry_done and self.cfg.fallback_server and self.cfg.fallback_server ~= "" then
        local current = job.base_override or self.api.active_base
        if current == self.cfg.server then alt = self.cfg.fallback_server
        elseif current == self.cfg.fallback_server then alt = self.cfg.server end
      end
      if alt and alt ~= "" and (http_status >= 500 or http_status == 0) then
        job.retry_done = true
        job.base_override = alt
        self:stop_upload_poll()
        self.upload = nil
        self.upload_active = false
        local ok, serr = self:_start_upload_job(job)
        if ok then
          self:set_status("正在切换线路重试上传…", "warn")
          return
        end
        message = serr or message
      end
      return self:_fail_upload(job, message, http_status)
    end
  elseif state == "error" then
    local message = tostring(st.error or "网络错误")
    local alt = nil
    if not job.retry_done and self.cfg.fallback_server and self.cfg.fallback_server ~= "" then
      local current = job.base_override or self.api.active_base
      if current == self.cfg.server then alt = self.cfg.fallback_server
      elseif current == self.cfg.fallback_server then alt = self.cfg.server end
    end
    if alt and alt ~= "" then
      job.retry_done = true
      job.base_override = alt
      self:stop_upload_poll()
      self.upload = nil
      self.upload_active = false
      local ok, serr = self:_start_upload_job(job)
      if ok then
        self:set_status("正在切换线路重试上传…", "warn")
        return
      end
    end
    return self:_fail_upload(job, message, 0)
  elseif state == "idle" then
    return self:_fail_upload(job, "上传已取消", 0)
  end
end

-- ---------- 处理状态轮询 ----------
function APP:stop_processing_poll()
  if self.processing_timer then
    pcall(function() self.processing_timer:stop() end)
    pcall(function() self.processing_timer:unregister() end)
    self.processing_timer = nil
  end
end

function APP:start_processing_poll(immediate)
  self:stop_processing_poll()
  if not self.processing then return end
  local t = tmr.create()
  self.processing_timer = t
  t:alarm(3000, tmr.ALARM_AUTO, function()
    if self.running then self:_processing_tick() end
  end)
  if immediate then self:_processing_tick() end
end

local STATUS_TEXT = {
  uploading = "接收中",
  pending = "排队中",
  transcribing = "转写中",
  minuting = "生成纪要中",
  relating = "关联中",
  done = "已完成",
  failed = "处理失败",
}
local FAILURE_HINTS = {
  audio_too_long = "录音超过服务器允许的最长时长，请缩短单次录音或联系管理员调整",
  file_missing = "服务器上找不到音频文件，请联系管理员重新上传",
  asr_unavailable = "语音识别失败，录音已保留在服务器，请联系管理员处理",
  llm_bad_json = "纪要生成结果格式异常，请联系管理员重新生成",
  relation_failed = "纪要已生成，但关联归档失败，可联系管理员查看",
}
APP.STATUS_TEXT = STATUS_TEXT

function APP:_processing_tick()
  local p = self.processing
  if not p or p.done or p.failed then
    self:stop_processing_poll()
    return
  end
  if not self.api.logged_in then
    p.error = "登录已过期，请重新登录"
    self:stop_processing_poll()
    self:mark_dirty()
    return
  end
  local ok, data, err, status = self.api:meeting_status(p.uid)
  if not ok or type(data) ~= "table" then
    if status == 401 then
      self.api:clear_session()
      p.error = "登录已过期，请重新登录"
      self:stop_processing_poll()
      self:set_status(p.error, "error")
    elseif status == 404 then
      p.failed = true
      p.label = "已忽略"
      p.error = "录音内容过短，已忽略（未生成纪要）"
      self:stop_processing_poll()
      self:set_status(p.error, "warn")
    elseif status and status >= 400 then
      p.failed = true
      p.error = tostring(err or "查询处理状态失败")
      self:stop_processing_poll()
      self:set_status(p.error, "error")
    else
      p.net_fail = (p.net_fail or 0) + 1
      if p.net_fail <= 2 then
        self:set_status("查询处理状态失败，稍后重试", "warn")
      end
    end
    self:mark_dirty()
    return
  end
  p.net_fail = 0
  local state = tostring(data.status or "")
  local label = tostring(data.status_label or STATUS_TEXT[state] or state)
  p.status = state
  p.label = label
  p.progress = tonumber(data.progress) or p.progress or 0
  if state == "done" then
    p.done = true
    p.progress = 100
    p.label = "已完成"
    self:stop_processing_poll()
    self:set_status("纪要已生成，可在网页端或手机 App 查看", "ok")
  elseif state == "failed" then
    p.failed = true
    local code = tostring(data.error_code or "")
    local msg = tostring(data.error_msg or "")
    p.error = FAILURE_HINTS[code] or (msg ~= "" and msg or code) or "未知原因"
    p.label = "处理失败"
    self:stop_processing_poll()
    self:set_status("处理失败：" .. p.error, "error")
  else
    -- 进行中的阶段与进度由界面实时更新，不重复整页刷新，避免闪烁。
  end
end

-- ---------- 自动任务 ----------
function APP:auto_upload_tick()
  if not self.api.logged_in or self.upload_active then return end
  if self.rec:is_active() or self.voice.state == "recording" or self.voice.state == "uploading" then return end
  if #(self.pending or {}) == 0 then return end
  local now = now_ms()
  local next_at = self.next_auto_upload_ms or 0
  if next_at > 0 then
    local wait = (next_at - now) % 4294967296
    if wait > 0 and wait < 3600000 then return end
  end
  local item = self.pending[#self.pending]
  if not item then return end
  local job = make_meeting_job(item)
  local ok, err = self:_start_upload_job(job)
  if not ok then
    self.next_auto_upload_ms = now + 15000
  end
end

function APP:housekeeping()
  if not self.running then return end
  if app and app.exiting and app.exiting() then
    self:shutdown("app.exiting")
    return
  end
  -- 会话恢复重试
  if not self.api.logged_in and self.api:cookie() ~= "" and not self.login_busy then
    local now = now_ms()
    if (self.session_retry_at == 0 or now >= self.session_retry_at) then
      self.login_busy = true
      local ok, err = self.api:refresh_session(true)
      self.login_busy = false
      if ok then
        self:after_login()
        self:set_status("已恢复登录会话", "ok")
      else
        if self.api:cookie() == "" then
          self:set_status("登录状态已过期，请重新登录", "warn")
        else
          self.next_auto_upload_ms = now_ms() + 20000
        end
        self.session_retry_at = now_ms() + 20000
      end
    end
  end
  self:auto_upload_tick()
  if self.ui and self.ui.housekeeping then self.ui:housekeeping() end
end

function APP:ui_tick()
  if not self.running then return end
  if self.gesture_mod then self.gesture_mod:update(now_ms()) end
  if self.ui then self.ui:tick() end
end

-- ---------- 敲击手势（后台开关，作为 HOME/网页之外的第三种方式） ----------
-- 三击：空闲时开始录音；录音中结束并上传；声纹录音中结束样本。
-- 双击：录音中暂停，暂停中继续。
function APP:on_tap_gesture(count)
  count = tonumber(count) or 0
  if not self.running or not self.cfg.tap_enabled then return end
  if count < 2 then
    if not self.rec:is_active() and self.voice.state ~= "recording" then
      self:set_status("敲击 1 下 · 再敲两下开始录音", "muted")
    end
    return
  end
  if self.upload_active then
    self:set_status("正在上传，敲击已忽略", "warn")
    return
  end
  if self.rec:is_active() then
    if self.rec.mode == "voiceprint" then
      if count >= 3 then
        self:set_status("敲击：结束声纹样本", "info")
        self:stop_voice_recording()
      end
      return
    end
    if count >= 3 then
      self:finish_recording_and_upload()
    else
      self:toggle_pause()
    end
    return
  end
  if self.voice.state == "recording" then
    if count >= 3 then self:stop_voice_recording() end
    return
  end
  if count >= 3 then
    if self.page ~= 1 then self:set_page(1) end
    if self:start_recording() then
      self:set_status("敲击：开始录音", "ok")
    end
  else
    self:set_status("已识别 2 下 · 再敲 1 下开始录音", "info")
  end
end

function APP:tap_is_idle()
  return not self.rec:is_active() and self.voice.state ~= "recording" and not self.upload_active
end

function APP:start_tap_calibration()
  if not self.gesture_mod then return false, "手势模块不可用" end
  if not self.gesture_mod:start_calibration(12000) then return false, "无法开始标定" end
  -- 未启用敲击时只在网页显示标定进度，小电视屏幕不出现敲击提示
  if self.cfg.tap_enabled then
    self:set_status("敲击标定中：请连续敲击 3 下", "info")
  end
  self:mark_dirty()
  return true
end

function APP:on_tap_calibration_failed(msg)
  if self.cfg.tap_enabled then
    self:set_status("敲击标定失败：" .. tostring(msg or "未检测到敲击"), "warn")
  end
  self:mark_dirty()
end

function APP:apply_tap_calibration(mg, max_gap)
  mg = tonumber(mg)
  if not mg then return end
  self.cfg.tap_threshold_mg = math.max(8, math.min(2000, math.floor(mg)))
  -- 根据实际敲击节奏调整结算静默与计数窗口，避免三击被提前判成双击或超时
  max_gap = tonumber(max_gap)
  if max_gap and max_gap >= 120 then
    local settle = math.floor(max_gap + 180)
    if settle < 300 then settle = 300 elseif settle > 1000 then settle = 1000 end
    local window = math.floor(max_gap * 3 + 500)
    if window < 1200 then window = 1200 elseif window > 3000 then window = 3000 end
    self.cfg.tap_settle_ms = settle
    self.cfg.tap_window_ms = window
  end
  self.cfg:save()
  if self.cfg.tap_enabled then
    self:set_status(string.format("敲击标定完成，阈值 %.2f g", self.cfg.tap_threshold_mg / 1000), "ok")
  end
  self:mark_dirty()
end

function APP:tap_state()
  if not self.gesture_mod then return nil end
  return self.gesture_mod:snapshot()
end

-- ---------- 倾斜手势翻页 ----------
-- 与专注计时一致的姿态约定：pitch 为左右倾斜轴，pitch > 0 左倾（上一页），pitch < 0 右倾（下一页）。
-- 触发前需短暂回正并保持倾斜片刻；一次倾斜只翻一页，忙碌状态（录音/上传/声纹）下忽略。
function APP:_on_imu_sample(roll, pitch)
  if not self.running then return end
  roll = tonumber(roll) or 0
  pitch = tonumber(pitch) or 0
  if math.abs(roll) > 180 or math.abs(pitch) > 180 then return end

  local g = self.gesture
  local now = now_ms()
  -- 刚识别到敲击时屏蔽倾斜翻页，避免敲击带动机身晃动误切标签。
  if self.gesture_mod and self.gesture_mod:blocking_tilt(now) then
    g.neutral_since = nil
    g.candidate = nil
    g.armed = false
    g.last_ms = now
    return
  end
  if g.last_ms and elapsed(now, g.last_ms) > 1500 then
    g.neutral_since = nil
    g.candidate = nil
  end
  g.last_ms = now

  if g.neutral_since and elapsed(now, g.neutral_since) >= 80 then
    g.armed = true
  end

  local ap = math.abs(pitch)
  if math.abs(roll) <= 10 and ap <= 10 then
    g.neutral_since = g.neutral_since or now
    g.candidate = nil
    return
  end
  g.neutral_since = nil

  local direction = nil
  if ap >= 16 and ap >= 1.4 * math.abs(roll) then
    direction = pitch > 0 and "left" or "right"
  end
  if not direction then
    g.candidate = nil
    return
  end
  if not g.armed then return end

  if g.candidate ~= direction then
    g.candidate = direction
    g.candidate_since = now
  end
  -- 保持同一方向倾斜满 1 秒才翻页，避免轻微晃动误切标签。
  if elapsed(now, g.candidate_since) < TILT_HOLD_MS then return end

  g.armed = false
  g.candidate = nil
  g.neutral_since = nil
  if elapsed(now, g.last_trigger_ms or 0) < 300 then return end
  g.last_trigger_ms = now

  if not self:page_allowed() then return end
  if direction == "left" then
    self:set_page(self.page - 1)
  else
    self:set_page(self.page + 1)
  end
end

function APP:bind_imu()
  if not (app and app.on) then return end
  local ok = pcall(function()
    app.on("imu", function(_, roll, pitch)
      if not self.running then return end
      if self.gesture_mod then self.gesture_mod:on_imu(roll, pitch) end
      self:_on_imu_sample(roll, pitch)
    end)
  end)
  self.imu_bound = ok
end

-- ---------- 按键 ----------
function APP:on_home_short()
  if self.rec:is_active() then
    if self.rec.mode == "voiceprint" then
      self:stop_voice_recording()
    else
      self:toggle_pause()
    end
    return
  end
  if self.voice.state == "recording" then
    self:stop_voice_recording()
    return
  end
  if self.page == 1 then
    if not self.api.logged_in then
      self:set_status("请先在网页配置服务器并登录", "warn")
      return
    end
    self:start_recording()
  elseif self.page == 2 then
    if #(self.pending or {}) == 0 then
      self:set_status("暂无待上传录音", "muted")
      return
    end
    local item = self.pending[self.pending_index] or self.pending[1]
    local ok, err = self:retry_pending(item)
    if ok then self:set_status("正在重试上传…", "info") else self:set_status(tostring(err), "warn") end
    self:mark_dirty()
  end
end

function APP:on_home_long()
  if self.rec:is_active() then
    if self.rec.mode == "voiceprint" then
      self:stop_voice_recording()
    else
      self:finish_recording_and_upload()
    end
    return
  end
  if self.voice.state == "recording" then
    self:stop_voice_recording()
    return
  end
  if self.upload_active then
    self:set_status("正在上传，请稍候…", "warn")
    return
  end
  self:exit_app("home-long")
end

function APP:exit_app(reason)
  if not self.running then return end
  self:shutdown(reason or "exit")
  if app and app.exit then pcall(app.exit) end
end

function APP:bind_keys()
  if not (key and key.on and key.HOME) then return end
  if app and app.set_home_exit then pcall(app.set_home_exit, false) end
  key.on(key.HOME, function(evt)
    if not self.running then return end
    if evt == key.SHORT then
      self:on_home_short()
    elseif evt == key.LONG_START then
      self:on_home_long()
    end
  end)
  local function move_key(evt, step)
    if evt ~= key.SHORT and evt ~= key.LONG_REPEAT then return end
    if not self.running then return end
    if self.rec:is_active() or self.voice.state == "recording" then return end
    if self.page == 1 then
      if self.api.logged_in and not self.upload_active then
        self.api:cycle_project(step)
        self:mark_dirty()
      end
    elseif self.page == 2 then
      self:move_pending_index(step)
    end
  end
  key.on(key.UP, function(evt) move_key(evt, -1) end)
  key.on(key.DOWN, function(evt) move_key(evt, 1) end)
  key.on(key.LEFT, function(evt)
    if evt ~= key.SHORT then return end
    if not self:page_allowed() then
      if self.upload_active then self:set_status("正在上传，请稍候…", "warn") end
      return
    end
    self:set_page(self.page - 1)
  end)
  key.on(key.RIGHT, function(evt)
    if evt ~= key.SHORT then return end
    if not self:page_allowed() then
      if self.upload_active then self:set_status("正在上传，请稍候…", "warn") end
      return
    end
    self:set_page(self.page + 1)
  end)
end

-- ---------- 生命周期 ----------
function APP:shutdown(reason)
  if not self.running then return end
  self.running = false
  for _, t in pairs(self.timers) do
    pcall(function() t:stop() end)
    pcall(function() t:unregister() end)
  end
  self.timers = {}
  self:stop_processing_poll()

  if self.upload_active then
    self.api:cancel_upload()
    self.upload_active = false
    self.upload = nil
  end
  if self.rec:is_active() then
    if self.rec.mode == "voiceprint" then
      local result = self.rec:stop()
      if result and result.path then pcall(file.remove, result.path) end
    else
      local result = self.rec:stop()
      if result then
        local item = self.rec:find_pending(result.path)
        if item then self.rec:update_sidecar(item, { last_error = "录音中断（应用已退出）" }) end
      end
    end
  end
  if self.voice.path then pcall(file.remove, self.voice.path) end
  self.voice.path = nil
  self.rec:scan_pending()
  self.pending = self.rec.pending

  if self.ble then self.ble:shutdown() end
  if app and app.on then pcall(app.on, "imu", nil) end
  self.imu_bound = false
  if self.web then pcall(function() self.web:stop() end) end
  if self.ui then pcall(function() self.ui:destroy() end) end
  if key and key.off then pcall(key.off) end
  if app and app.set_home_exit then pcall(app.set_home_exit, true) end
  if rawget(_G, APP_KEY) == self then _G[APP_KEY] = nil end
end
APP.stop = APP.shutdown

-- ---------- 启动 ----------
math.randomseed((now_ms() + 12345) % 2147483647)
if file and file.mkdir then
  pcall(file.mkdir, DIR)
  pcall(file.mkdir, cfg.recordings_dir)
end

local UIMod = dofile(DIR .. "ui.lua")
APP.ui = UIMod.new(APP, Cfg, BleMod)

local WebMod = dofile(DIR .. "web.lua")
APP.web = WebMod.new(APP, Cfg)
pcall(function() APP.web:start() end)

APP.rec.on_error = function(message)
  APP.rec:scan_pending()
  APP.pending = APP.rec.pending
  APP:set_status("录音出错：" .. tostring(message), "error")
  APP:refresh_pending()
end
APP.rec.on_voice_complete = function(result, err)
  APP:on_voice_result(result, err)
end

APP.ble:init()

if #APP.pending > 0 then
  APP:set_status("发现 " .. tostring(#APP.pending) .. " 条待上传录音", "warn")
elseif APP.api:cookie() == "" then
  APP:set_status("请在网页配置服务器并登录", "info")
else
  APP:set_status("正在恢复登录会话…", "info")
  APP.session_retry_at = now_ms() + 800
end

APP:bind_keys()
APP:bind_imu()

local ui_timer = tmr.create()
APP.timers.ui = ui_timer
ui_timer:alarm(120, tmr.ALARM_AUTO, function()
  if APP.running then APP:ui_tick() end
end)
local house_timer = tmr.create()
APP.timers.house = house_timer
house_timer:alarm(1000, tmr.ALARM_AUTO, function()
  if APP.running then APP:housekeeping() end
end)

APP:mark_dirty()
if print then
  print("[meeting_memory] started, dir=" .. DIR .. ", ip=" .. tostring(wifi and wifi.sta and wifi.sta.getip and wifi.sta.getip() or ""))
end
