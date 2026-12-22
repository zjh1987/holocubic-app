-- 应用内 Web 配置/控制页：http://<设备IP>/<route_base>/
local Web = {}

local function json_encode(value)
  if json and json.encode then
    local ok, raw = pcall(json.encode, value)
    if ok and type(raw) == "string" then return raw end
  end
  if sjson and sjson.encode then
    local ok, raw = pcall(sjson.encode, value)
    if ok and type(raw) == "string" then return raw end
  end
  return "{}"
end

local function json_decode(raw)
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

local function trim(value)
  return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function Web.new(APP, Cfg)
  local W = {
    app = APP,
    cfg = APP.cfg,
    dir = APP.dir,
    routes = {},
    token = tostring(tmr.now and tmr.now() or 0) .. "-" .. tostring(math.random(100000, 999999)),
    started = false,
  }
  local base = (app and app.route_base and app.route_base()) or "/meeting_memory"
  base = tostring(base):gsub("/+$", "")
  if base == "" then base = "/meeting_memory" end
  W.base = base

  function W:public_url()
    local ip = nil
    if wifi and wifi.sta and wifi.sta.getip then
      local ok, value = pcall(wifi.sta.getip)
      if ok and type(value) == "string" then ip = value end
    end
    if not ip or ip == "" then ip = "192.168.110.58" end
    return "http://" .. ip .. self.base .. "/"
  end

  local function response(doc, status)
    return {
      status = status or "200 OK",
      type = "application/json; charset=utf-8",
      headers = {
        ["Cache-Control"] = "no-store",
        ["X-Content-Type-Options"] = "nosniff",
      },
      body = json_encode(doc),
    }
  end

  local function fail(message, status)
    return response({ ok = false, error = tostring(message or "操作失败") }, status)
  end

  local function read_body(req, limit)
    if not req or not req.getbody then return "" end
    local raw = req.getbody()
    if type(raw) ~= "string" then return "" end
    if #raw > (limit or 65536) then return nil, "请求过大" end
    return raw
  end

  local function parse_doc(req, require_token)
    local raw, err = read_body(req)
    if not raw then return nil, err end
    if raw == "" then return {} end
    local doc = json_decode(raw)
    if type(doc) ~= "table" then return nil, "无效的 JSON 请求" end
    if require_token and doc.token ~= W.token then
      return nil, "页面已过期，请刷新网页后重试"
    end
    return doc
  end

  function W:snapshot(extra)
    local app = self.app
    local cfg = self.cfg
    local api = app.api
    local rec = app.rec
    local pending = {}
    for _, item in ipairs(app.pending or {}) do
      local sc = item.sidecar or {}
      pending[#pending + 1] = {
        name = item.name,
        path = item.path,
        title = tostring(sc.title or ""),
        project = tostring(sc.project or ""),
        recorded_at = tostring(sc.recorded_at or ""),
        duration_sec = tonumber(sc.duration_sec) or 0,
        last_error = tostring(sc.last_error or ""),
        size = tonumber(item.size) or 0,
        uploaded = sc.uploaded == true,
      }
    end
    local passage = api.passage_data
    if not passage and api.logged_in then
      local p = api:passage()
      if p then passage = p end
    end
    local processing = nil
    if app.processing then
      local p = app.processing
      processing = {
        uid = p.uid,
        status = p.status,
        status_label = p.label,
        progress = tonumber(p.progress) or 0,
        error = p.error or "",
        done = p.done == true,
        failed = p.failed == true,
      }
    end
    local upload = {
      active = app.upload_active == true,
      kind = app.upload and app.upload.kind or "",
      percent = tonumber(app.upload_percent) or 0,
      sent = tonumber(app.upload and app.upload.sent) or 0,
      total = tonumber(app.upload and app.upload.total) or 0,
      error = tostring(app.upload_error or ""),
    }
    local ip = nil
    if wifi and wifi.sta and wifi.sta.getip then
      local ok, v = pcall(wifi.sta.getip)
      if ok and type(v) == "string" then ip = v end
    end
    local snap = {
      ok = true,
      version = app.version,
      base = self.base,
      web_url = self:public_url(),
      device_ip = ip or "",
      token = self.token,
      server = cfg.server,
      fallback_server = cfg.fallback_server,
      username = cfg.username,
      remember = cfg.remember == true,
      trust_self_signed = cfg.trust_self_signed == true,
      ca_pem = cfg.ca_pem or "",
      logged_in = api.logged_in == true,
      login_busy = app.login_busy == true,
      user = api.user and { username = api.user.username, role = api.user.role } or nil,
      active_base = api.active_base,
      last_error = api.last_error or "",
      projects = api.projects or {},
      templates = api.templates or {},
      project = cfg.project or "",
      template = cfg.template or "",
      template_label = api:template_label(),
      title = cfg.title or "",
      voiceprint_name = cfg.voiceprint_name or "",
      passage = passage,
      audio_device = (app.audio_device and app:audio_device()) or { kind = "internal", label = "内置麦克风" },
      tap = (app.tap_state and app:tap_state()) or {
        enabled = cfg.tap_enabled == true,
        threshold_mg = tonumber(cfg.tap_threshold_mg) or 15,
        window_ms = tonumber(cfg.tap_window_ms) or 1800,
        settle_ms = tonumber(cfg.tap_settle_ms) or 400,
        calibrating = false,
      },
      recorder = {
        state = rec.state,
        mode = rec.mode,
        elapsed = rec:elapsed(),
        level = tonumber(rec.level) or 0,
        project = cfg.project or "",
        template = cfg.template or "",
        title = cfg.title or "",
      },
      upload = upload,
      processing = processing,
      pending = pending,
      pending_count = #pending,
      pending_index = app.pending_index or 1,
      status_message = tostring(app.status_message or ""),
      status_kind = tostring(app.status_kind or "muted"),
      voice = {
        state = app.voice.state,
        duration = tonumber(app.voice.duration) or 0,
        name = tostring(app.voice.name or cfg.voiceprint_name or ""),
        error = tostring(app.voice.error or ""),
        message = tostring(app.voice.message or ""),
      },
      ble = app.ble:snapshot(),
      page = app.page,
    }
    if extra then
      for k, v in pairs(extra) do snap[k] = v end
    end
    return snap
  end

  local function find_pending(app, doc)
    local name = doc and tostring(doc.name or "")
    local path = doc and tostring(doc.path or "")
    for _, item in ipairs(app.pending or {}) do
      if (name ~= "" and item.name == name) or (path ~= "" and item.path == path) then
        return item
      end
    end
    if doc and tonumber(doc.index) then
      return app.pending[tonumber(doc.index)]
    end
    return nil
  end

  local function serve_control()
    local path = W.dir .. "control.html"
    local body = nil
    if file and file.getcontents then
      local ok, raw = pcall(file.getcontents, path)
      if ok and type(raw) == "string" then body = raw end
    end
    if not body then
      body = "<!doctype html><meta charset='utf-8'><h1>Meeting Memory</h1><p>control.html 缺失</p>"
    end
    return {
      status = "200 OK",
      type = "text/html; charset=utf-8",
      headers = {
        ["Cache-Control"] = "no-store",
        ["X-Content-Type-Options"] = "nosniff",
      },
      body = body,
    }
  end

  function W:start()
    if self.started then return true end
    if not (httpd and httpd.dynamic) then return false end
    if httpd.start then
      pcall(function()
        httpd.start({
          webroot = "/sd",
          auto_index = httpd.INDEX_NONE or 0,
          max_handlers = 40,
        })
      end)
    end
    local GET, POST = httpd.GET, httpd.POST
    local function route(method, path, handler)
      local ok, err = pcall(function() return httpd.dynamic(method, path, handler) end)
      if ok and not err then
        self.routes[#self.routes + 1] = { method = method, path = path }
      elseif print then
        print("[meeting_memory] route failed " .. tostring(path) .. ": " .. tostring(err))
      end
    end

    route(GET, self.base, function()
      return {
        status = "302 Found",
        type = "text/plain; charset=utf-8",
        headers = { ["Location"] = self.base .. "/", ["Cache-Control"] = "no-store" },
        body = "",
      }
    end)
    route(GET, self.base .. "/", function() return serve_control() end)
    route(GET, self.base .. "/control.html", function() return serve_control() end)

    route(GET, self.base .. "/api/state", function()
      local snap_ok, snap = pcall(function() return self:snapshot() end)
      if not snap_ok then return fail("状态生成失败：" .. tostring(snap), "500 Internal Server Error") end
      local raw_ok, payload = pcall(json.encode, snap)
      if not raw_ok or type(payload) ~= "string" then
        local bad = {}
        for k, v in pairs(snap) do
          local a, b = pcall(json.encode, v)
          if not a or type(b) ~= "string" then bad[#bad + 1] = tostring(k) .. ":" .. tostring(b) end
        end
        return fail("状态序列化失败：" .. tostring(payload) .. " bad=" .. table.concat(bad, ","), "500 Internal Server Error")
      end
      return { status = "200 OK", type = "application/json; charset=utf-8",
        headers = { ["Cache-Control"] = "no-store" }, body = payload }
    end)

    route(POST, self.base .. "/api/config", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      self.app:save_config({
        server = doc.server,
        fallback_server = doc.fallback_server,
        username = doc.username,
        trust_self_signed = doc.trust_self_signed,
        ca_pem = doc.ca_pem,
        remember = doc.remember,
        project = doc.project,
        template = doc.template,
        title = doc.title,
        voiceprint_name = doc.voiceprint_name,
        tap_enabled = doc.tap_enabled,
        tap_threshold_mg = doc.tap_threshold_mg,
        tap_window_ms = doc.tap_window_ms,
        tap_settle_ms = doc.tap_settle_ms,
      })
      if type(doc.project) == "string" and doc.project ~= "" then
        self.app.api:select_project(doc.project)
      end
      if type(doc.template) == "string" and doc.template ~= "" then
        self.app.api:select_template(doc.template)
      end
      local message = "配置已保存"
      local ok = true
      if type(doc.password) == "string" and doc.password ~= "" then
        ok, message = self.app:login(doc.username, doc.password)
        if not ok then message = tostring(message or "登录失败") end
      elseif self.app.api.logged_in and (doc.server ~= nil or doc.fallback_server ~= nil
        or doc.trust_self_signed ~= nil or doc.ca_pem ~= nil) then
        -- 服务器设置可能变化，尝试刷新工作区
        self.app.api.active_base = self.app.cfg.server
        local rok, rerr = self.app.api:load_workspace()
        if not rok then ok = false; message = tostring(rerr or "刷新项目失败") end
      end
      return response(self:snapshot({ ok = ok, message = message }))
    end)

    route(POST, self.base .. "/api/login", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      self.app:save_config({
        server = doc.server, fallback_server = doc.fallback_server,
        username = doc.username, trust_self_signed = doc.trust_self_signed,
        ca_pem = doc.ca_pem, remember = doc.remember,
      })
      local ok, message = self.app:login(doc.username, doc.password)
      return response(self:snapshot({ ok = ok, message = ok and "登录成功" or tostring(message or "登录失败") }))
    end)

    route(POST, self.base .. "/api/logout", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      self.app:logout()
      return response(self:snapshot({ ok = true, message = "已退出登录" }))
    end)

    route(POST, self.base .. "/api/workspace/refresh", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg = self.app:refresh_workspace()
      return response(self:snapshot({ ok = ok, message = ok and "已刷新" or tostring(msg or "刷新失败") }))
    end)

    route(POST, self.base .. "/api/record/start", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg = self.app:start_recording()
      return response(self:snapshot({ ok = ok, message = ok and "已开始录音" or tostring(msg or "无法开始录音") }))
    end)

    route(POST, self.base .. "/api/record/pause", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg
      if self.app.rec.state == "recording" then ok, msg = self.app:toggle_pause()
      elseif self.app.rec.state == "paused" then ok, msg = true, nil
      else ok, msg = false, "当前没有正在进行的录音" end
      return response(self:snapshot({ ok = ok, message = ok and "已暂停" or tostring(msg or "暂停失败") }))
    end)

    route(POST, self.base .. "/api/record/resume", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg
      if self.app.rec.state == "paused" then ok, msg = self.app:toggle_pause()
      elseif self.app.rec.state == "recording" then ok, msg = true, nil
      else ok, msg = false, "当前没有暂停的录音" end
      return response(self:snapshot({ ok = ok, message = ok and "已继续" or tostring(msg or "继续失败") }))
    end)

    route(POST, self.base .. "/api/record/stop", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg = self.app:finish_recording_and_upload()
      return response(self:snapshot({ ok = ok, message = ok and "录音已结束" or tostring(msg or "结束失败") }))
    end)

    route(POST, self.base .. "/api/pending/retry", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local item = find_pending(self.app, doc)
      local ok, msg = self.app:retry_pending(item)
      return response(self:snapshot({ ok = ok, message = ok and "已开始上传" or tostring(msg or "重试失败") }))
    end)

    route(POST, self.base .. "/api/pending/delete", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local item = find_pending(self.app, doc)
      local ok, msg = self.app:delete_pending(item)
      return response(self:snapshot({ ok = ok, message = ok and "已删除" or tostring(msg or "删除失败") }))
    end)

    route(POST, self.base .. "/api/ble/scan", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg = self.app.ble:start_scan()
      return response(self:snapshot({ ok = ok, message = ok and "正在扫描蓝牙设备" or tostring(msg or "扫描失败") }))
    end)

    route(POST, self.base .. "/api/ble/connect", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local dev = {
        addr = tostring(doc.addr or ""),
        addr_type = tonumber(doc.addr_type) or 0,
        name = tostring(doc.name or ""),
      }
      if dev.addr == "" then return fail("缺少蓝牙设备地址", "400 Bad Request") end
      local ok, msg = self.app.ble:connect_device(dev)
      return response(self:snapshot({ ok = ok, message = ok and ("正在连接 " .. dev.name) or tostring(msg or "连接失败") }))
    end)

    route(POST, self.base .. "/api/ble/disconnect", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      self.app.ble:disconnect()
      return response(self:snapshot({ ok = true, message = "已断开蓝牙连接" }))
    end)

    route(POST, self.base .. "/api/ble/forget", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      self.app.ble:forget()
      return response(self:snapshot({ ok = true, message = "已忘记外置拾音器" }))
    end)

    route(POST, self.base .. "/api/tap/calibrate", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg = self.app:start_tap_calibration()
      return response(self:snapshot({ ok = ok, message = ok and "标定中：请连续敲击 3 下" or tostring(msg or "无法开始标定") }))
    end)

    route(POST, self.base .. "/api/voiceprint/start", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      if type(doc.name) == "string" then
        self.cfg.voiceprint_name = trim(doc.name)
        self.cfg:save()
      end
      local ok, msg = self.app:start_voice_recording()
      return response(self:snapshot({ ok = ok, message = ok and "声纹样本录音中" or tostring(msg or "无法开始声纹录音") }))
    end)

    route(POST, self.base .. "/api/voiceprint/stop", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      local ok, msg = self.app:stop_voice_recording()
      return response(self:snapshot({ ok = ok, message = ok and "声纹样本已停止" or tostring(msg or "停止失败") }))
    end)

    route(POST, self.base .. "/api/voiceprint/upload", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      if type(doc.name) == "string" then
        self.cfg.voiceprint_name = trim(doc.name)
        self.cfg:save()
      end
      local ok, msg = self.app:upload_voice_sample()
      return response(self:snapshot({ ok = ok, message = ok and "正在上传声纹样本" or tostring(msg or "上传失败") }))
    end)

    route(POST, self.base .. "/api/voiceprint/discard", function(req)
      local doc, err = parse_doc(req, true)
      if not doc then return fail(err, "400 Bad Request") end
      self.app:discard_voice_sample()
      return response(self:snapshot({ ok = true, message = "已丢弃声纹样本" }))
    end)

    self.started = #self.routes > 0
    if self.started and print then
      print("[meeting_memory] web: " .. self:public_url())
    end
    return self.started
  end

  function W:stop()
    if httpd and httpd.unregister then
      for i = #self.routes, 1, -1 do
        local r = self.routes[i]
        pcall(function() httpd.unregister(r.method, r.path) end)
      end
    end
    self.routes = {}
    self.started = false
  end

  return W
end

return Web
