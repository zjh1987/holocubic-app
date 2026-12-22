-- 会议记忆服务端 API 客户端与流式上传封装。
local C = nil

local Api = {}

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

local function header_lines(headers, name)
  local out = {}
  if type(headers) ~= "table" then return out end
  name = name:lower()
  for k, v in pairs(headers) do
    if tostring(k):lower() == name then
      if type(v) == "table" then
        for _, item in ipairs(v) do
          for line in tostring(item):gmatch("[^\r\n]+") do out[#out + 1] = line end
        end
      else
        for line in tostring(v):gmatch("[^\r\n]+") do out[#out + 1] = line end
      end
    end
  end
  return out
end

local function extract_cookie(headers)
  for _, line in ipairs(header_lines(headers, "set-cookie")) do
    local value = line:match("^%s*mm_session=([^;,%s]+)")
    if value and value ~= "" then return value end
  end
  return nil
end

local function body_error(body)
  local data = decode_json(body)
  if type(data) == "table" and type(data.error) == "table"
    and type(data.error.message) == "string" then
    return data.error.message
  end
  return nil
end

local function friendly_net_error(body)
  local text = tostring(body or "")
  local lower = text:lower()
  if lower:find("timeout") or lower:find("timed out") then
    return "连接服务器超时，请检查地址、端口和网络"
  end
  if lower:find("errno=104") or lower:find("reset") or lower:find("connect") then
    return "无法连接服务器，请检查服务器是否运行以及网络是否可达"
  end
  if lower:find("ssl") or lower:find("cert") or lower:find("tls") then
    return "HTTPS 证书校验失败；自签证书请勾选并粘贴服务器证书 PEM"
  end
  if text == "" then return "网络请求失败" end
  return "网络请求失败：" .. text:sub(1, 90)
end

local function trim(value)
  return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function Api.new(APP, config_module)
  C = config_module
  local A = {
    app = APP,
    cfg = APP.cfg,
    active_base = APP.cfg.server,
    user = nil,
    logged_in = false,
    projects = {},
    templates = {},
    last_error = "",
    memory_cookie = "",
    uploader = nil,
    uploader_error = "",
    passage_data = nil,
  }

  function A:cookie()
    if self.cfg.cookie ~= "" then return self.cfg.cookie end
    return self.memory_cookie or ""
  end

  function A:set_cookie(value)
    if value and value ~= "" then
      if self.cfg.remember then
        self.cfg.cookie = value
      else
        self.cfg.cookie = ""
        self.memory_cookie = value
      end
    else
      self.cfg.cookie = ""
      self.memory_cookie = ""
    end
  end

  function A:clear_session(silent)
    self:set_cookie("")
    self.cfg.cookie_host = ""
    self.logged_in = false
    self.user = nil
    self.projects = {}
    self.templates = {}
    self.passage_data = nil
    if not silent then self.cfg:save() end
  end

  function A:build_headers(extra, include_cookie)
    local headers = { ["Accept"] = "application/json" }
    if include_cookie ~= false then
      local cookie = self:cookie()
      if cookie ~= "" then headers["Cookie"] = "mm_session=" .. cookie end
    end
    for k, v in pairs(extra or {}) do headers[k] = v end
    return headers
  end

  function A:cert_option()
    if self.cfg.trust_self_signed and self.cfg.ca_pem and self.cfg.ca_pem ~= "" then
      return self.cfg.ca_pem
    end
    return nil
  end

  function A:request_once(base, method, path, opts)
    local url = C.join_url(base, path)
    local options = {
      headers = self:build_headers(opts and opts.headers, not (opts and opts.no_cookie)),
      timeout = (opts and opts.timeout) or 8000,
      max_redirects = (opts and opts.max_redirects) or 0,
    }
    local cert = self:cert_option()
    if cert then options.cert = cert end
    local ok, code, body, headers
    if method == "GET" then
      ok, code, body, headers = pcall(http.get, url, options)
    elseif method == "POST" then
      ok, code, body, headers = pcall(http.post, url, options, (opts and opts.body) or "")
    else
      ok, code, body, headers = pcall(http.request, url, method, options, (opts and opts.body) or "")
    end
    if not ok then
      return -1, tostring(code), {}, url
    end
    code = tonumber(code) or -1
    if type(body) ~= "string" then body = body == nil and "" or tostring(body) end
    return code, body, headers or {}, url
  end

  function A:candidates(prefer_primary)
    local list = {}
    local function add(base)
      if not base or base == "" then return end
      for _, item in ipairs(list) do if item == base then return end end
      list[#list + 1] = base
    end
    if not prefer_primary then add(self.active_base) end
    add(self.cfg.server)
    add(self.cfg.fallback_server)
    if prefer_primary then add(self.active_base) end
    return list
  end

  function A:api_call(method, path, opts)
    opts = opts or {}
    local list = opts.no_failover and { self.active_base } or self:candidates(false)
    local last_err, last_status = "请求失败", 0
    for _, base in ipairs(list) do
      local code, body = self:request_once(base, method, path, opts)
      if code > 0 then
        local message = body_error(body)
        if code == 401 then
          last_status = 401
          last_err = message or "登录已过期，请重新登录"
        elseif code == 429 then
          last_status = 429
          last_err = message or "请求过于频繁，请稍后再试"
        elseif code >= 500 then
          last_status = code
          last_err = message or ("服务器错误（" .. tostring(code) .. "）")
        elseif code >= 400 then
          return false, nil, message or ("服务器返回 " .. tostring(code)), code
        else
          self.active_base = base
          return true, decode_json(body), nil, code
        end
      else
        last_status = 0
        last_err = friendly_net_error(body)
        if opts.no_failover then break end
      end
    end
    return false, nil, last_err, last_status
  end

  function A:login(username, password)
    username = trim(username)
    password = tostring(password or "")
    if username == "" then return false, "请填写账号" end
    if password == "" then return false, "请填写密码" end
    local form = "username=" .. C.urlencode(username) .. "&password=" .. C.urlencode(password)
    local failures = {}
    local auth_failed = false
    local rate_limited = false
    local bases = {}
    local function add_base(base)
      if base and base ~= "" then
        for _, item in ipairs(bases) do if item == base then return end end
        bases[#bases + 1] = base
      end
    end
    add_base(self.cfg.server)
    add_base(self.cfg.fallback_server)

    local index = 1
    local tried_redirect = {}
    while index <= #bases do
      local base = bases[index]
      index = index + 1
      local options = {
        headers = {
          ["Content-Type"] = "application/x-www-form-urlencoded",
          ["Accept"] = "*/*",
        },
        timeout = 10000,
        max_redirects = 0,
      }
      local cert = self:cert_option()
      if cert then options.cert = cert end
      local ok, code, body, headers = pcall(http.post, C.join_url(base, "/login"), options, form)
      if not ok then
        failures[#failures + 1] = friendly_net_error(code)
      else
        code = tonumber(code) or -1
        local cookie = extract_cookie(headers)
        if cookie then
          self:set_cookie(cookie)
          self.cfg.cookie_host = C.url_host(base)
          self.active_base = base
          local me_ok, me_data, _, me_status = self:me_once(base)
          if me_ok and type(me_data) == "table" then
            self.user = me_data
            self.logged_in = true
            self.cfg.username = tostring(me_data.username or username)
            self:set_cookie(cookie)
            self.cfg.cookie_host = C.url_host(base)
            self.cfg:save()
            local wok, werr = self:load_workspace()
            if not wok then
              self.last_error = tostring(werr or "")
            end
            return true
          end
          self:clear_session(true)
          failures[#failures + 1] = (me_status == 401) and "登录后校验失败" or "登录后无法读取账号信息"
        elseif code == 401 then
          auth_failed = true
          failures[#failures + 1] = "账号或密码不正确"
        elseif code == 429 then
          rate_limited = true
          failures[#failures + 1] = "登录尝试过于频繁，请稍后再试"
        elseif code >= 300 and code < 400 then
          local location = header_lines(headers, "location")[1]
          if location then
            local origin = location:match("^(https?://[^/]+)")
            if origin then
              origin = (origin:gsub("/+$", ""))
              if origin ~= base and not tried_redirect[origin] then
                tried_redirect[origin] = true
                add_base(origin)
                failures[#failures + 1] = "服务器重定向到 " .. origin
              else
                failures[#failures + 1] = "服务器重定向异常"
              end
            else
              failures[#failures + 1] = "登录失败：服务器未返回登录会话"
            end
          else
            failures[#failures + 1] = "登录失败：服务器未返回登录会话"
          end
        elseif code > 0 then
          failures[#failures + 1] = body_error(body) or ("登录失败（" .. tostring(code) .. "）")
        else
          failures[#failures + 1] = friendly_net_error(body)
        end
      end
    end

    local message
    if auth_failed then
      message = "账号或密码不正确"
    elseif rate_limited then
      message = "登录过于频繁，请稍后再试"
    else
      message = table.concat(failures, "；")
      if message == "" then message = "无法连接服务器" end
    end
    self.last_error = message
    return false, message
  end

  function A:me_once(base)
    local code, body = self:request_once(base, "GET", "/api/me", { timeout = 6000 })
    if code == 200 then
      local data = decode_json(body)
      if type(data) == "table" then return true, data, nil, 200 end
      return false, nil, "服务器返回了无法识别的内容", 200
    elseif code == 401 then
      return false, nil, "登录已过期，请重新登录", 401
    elseif code > 0 then
      return false, nil, body_error(body) or ("服务器返回 " .. tostring(code)), code
    end
    return false, nil, friendly_net_error(body), 0
  end

  function A:refresh_session(silent)
    if self:cookie() == "" then
      self.logged_in = false
      return false, "尚未登录"
    end
    local list = self:candidates(false)
    local last_err, last_status = "无法连接服务器", 0
    for _, base in ipairs(list) do
      local ok, data, err, status = self:me_once(base)
      if ok then
        self.active_base = base
        self.user = data
        self.logged_in = true
        self.last_error = ""
        local wok, werr = self:load_workspace()
        if not wok then return false, werr end
        return true
      end
      last_err, last_status = err, status
      if status == 401 then
        self:clear_session()
        return false, "登录状态已过期，请重新登录"
      end
    end
    self.logged_in = false
    self.last_error = last_err or "无法连接服务器"
    return false, self.last_error
  end

  function A:me()
    local ok, data, err, status = self:api_call("GET", "/api/me")
    if ok and type(data) == "table" then
      self.user = data
      self.logged_in = true
      return true, data
    end
    if status == 401 then self:clear_session() end
    return false, err or "无法读取账号信息"
  end

  function A:load_workspace()
    local ok_p, pdata, err_p, status_p = self:api_call("GET", "/api/projects")
    if not ok_p or type(pdata) ~= "table" or type(pdata.items) ~= "table" then
      if status_p == 401 then self:clear_session() end
      return false, err_p or "读取项目失败"
    end
    local ok_t, tdata, err_t, status_t = self:api_call("GET", "/api/templates")
    if not ok_t or type(tdata) ~= "table" or type(tdata.items) ~= "table" then
      if status_t == 401 then self:clear_session() end
      return false, err_t or "读取模板失败"
    end
    local projects, templates = {}, {}
    for _, item in ipairs(pdata.items) do
      if type(item) == "table" and type(item.name) == "string" and item.name ~= "" then
        projects[#projects + 1] = { name = item.name }
      end
    end
    for _, item in ipairs(tdata.items) do
      if type(item) == "table" and type(item.key) == "string" and item.key ~= "" then
        templates[#templates + 1] = {
          key = item.key,
          name = tostring(item.name or item.key),
          scene = tostring(item.scene or ""),
        }
      end
    end
    self.projects = projects
    self.templates = templates

    local project_ok = false
    for _, item in ipairs(projects) do
      if item.name == self.cfg.project then project_ok = true break end
    end
    if not project_ok then
      self.cfg.project = projects[1] and projects[1].name or ""
    end
    local template_ok = false
    for _, item in ipairs(templates) do
      if item.key == self.cfg.template then template_ok = true break end
    end
    if not template_ok then
      self.cfg.template = templates[1] and templates[1].key or ""
    end
    self.cfg:save()
    return true
  end

  function A:cycle_project(step)
    if #self.projects == 0 then return end
    local index = 1
    for i, item in ipairs(self.projects) do
      if item.name == self.cfg.project then index = i break end
    end
    index = ((index - 1 + step) % #self.projects) + 1
    self.cfg.project = self.projects[index].name
    self.cfg:save()
  end

  function A:select_project(name)
    for _, item in ipairs(self.projects) do
      if item.name == name then self.cfg.project = name; self.cfg:save(); return true end
    end
    return false
  end

  function A:select_template(key)
    for _, item in ipairs(self.templates) do
      if item.key == key then self.cfg.template = key; self.cfg:save(); return true end
    end
    return false
  end

  function A:template_label()
    for _, item in ipairs(self.templates) do
      if item.key == self.cfg.template then
        if item.scene ~= "" and item.scene ~= item.name then
          return item.name .. " · " .. item.scene
        end
        return item.name
      end
    end
    return self.cfg.template or "默认模板"
  end

  function A:logout()
    if self:cookie() ~= "" then
      pcall(function()
        self:request_once(self.active_base, "POST", "/logout", {
          headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
          body = "",
          timeout = 4000,
          no_failover = true,
        })
      end)
    end
    self:clear_session()
    return true
  end

  function A:meeting_status(uid)
    if type(uid) ~= "string" or uid == "" then return false, nil, "缺少会议编号" end
    local path = "/api/meetings/" .. C.urlencode(uid) .. "/status"
    local ok, data, err, status = self:api_call("GET", path, { timeout = 6000 })
    if ok and type(data) == "table" then return true, data end
    return false, nil, err or "查询状态失败", status
  end

  function A:passage(force)
    if self.passage_data and not force then return self.passage_data end
    local ok, data, err, status = self:api_call("GET", "/api/speakers/passage", { timeout = 6000 })
    if ok and type(data) == "table" then
      self.passage_data = data
      return data
    end
    return nil, err, status
  end

  function A:ensure_uploader()
    if self.uploader then return self.uploader end
    local ok, mod = pcall(require, self.cfg.uploader_path)
    if ok and type(mod) == "table" and type(mod.start) == "function"
      and type(mod.status) == "function" then
      self.uploader = mod
      self.uploader_error = ""
      return mod
    end
    self.uploader_error = tostring(mod)
    return nil, self.uploader_error
  end

  local function sanitize_filename(name)
    local base = tostring(name or "audio.wav"):gsub("^.*[\\/]", "")
    base = base:gsub('["\r\n]', "_")
    if base == "" then base = "audio.wav" end
    return base
  end

  local function make_preamble(boundary, fields, file_field, filename, mime)
    local parts = {}
    for _, entry in ipairs(fields) do
      local key, value = entry[1], tostring(entry[2] or "")
      parts[#parts + 1] = "--" .. boundary .. "\r\n"
      parts[#parts + 1] = 'Content-Disposition: form-data; name="' .. key .. '"\r\n\r\n'
      parts[#parts + 1] = value .. "\r\n"
    end
    parts[#parts + 1] = "--" .. boundary .. "\r\n"
    parts[#parts + 1] = 'Content-Disposition: form-data; name="' .. file_field
      .. '"; filename="' .. sanitize_filename(filename) .. '"\r\n'
    parts[#parts + 1] = "Content-Type: " .. mime .. "\r\n\r\n"
    return table.concat(parts)
  end

  function A:start_upload(kind, file_path, fields, base_override)
    if self:cookie() == "" or not self.logged_in then
      return false, "登录已过期，请先登录"
    end
    local uploader, uerr = self:ensure_uploader()
    if not uploader then return false, "上传模块不可用：" .. tostring(uerr) end
    local base = base_override or self.active_base or self.cfg.server
    local url, file_field, ordered, filename
    filename = sanitize_filename(file_path)
    if kind == "meeting" then
      url = C.join_url(base, "/api/meetings")
      file_field = "file"
      ordered = {
        { "title", fields.title or "" },
        { "project_name", fields.project_name or "" },
        { "template_key", fields.template_key or "" },
        { "recorded_at", fields.recorded_at or "" },
      }
    elseif kind == "voiceprint" then
      url = C.join_url(base, "/api/speakers")
      file_field = "samples"
      ordered = { { "name", fields.name or "" } }
    else
      return false, "未知的上传类型"
    end
    if base:lower():match("^https://") and self.cfg.trust_self_signed
      and (not self.cfg.ca_pem or self.cfg.ca_pem == "") then
      return false, "已勾选信任自签证书，请粘贴服务器证书 PEM"
    end
    local boundary = "----HoloCubicMM" .. tostring(math.floor((millis and millis() or 0) % 100000000))
      .. tostring(math.random(1000, 9999))
    local preamble = make_preamble(boundary, ordered, file_field, filename, "audio/wav")
    local epilogue = "\r\n--" .. boundary .. "--\r\n"
    local cookie = "mm_session=" .. self:cookie()
    local ca_pem = self.cfg.trust_self_signed and (self.cfg.ca_pem or "") or ""
    local ok, started, start_err = pcall(uploader.start, {
      url = url,
      content_type = "multipart/form-data; boundary=" .. boundary,
      preamble = preamble,
      file_path = file_path,
      epilogue = epilogue,
      cookie = cookie,
      ca_pem = ca_pem,
      timeout_ms = 15000,
    })
    if not ok then return false, tostring(started) end
    if started == false then return false, tostring(start_err or "无法启动上传任务") end
    return true
  end

  function A:upload_status()
    if not self.uploader then return { state = "idle" } end
    local ok, status = pcall(self.uploader.status)
    if ok and type(status) == "table" then return status end
    return { state = "error", error = "upload status failed" }
  end

  function A:cancel_upload()
    if self.uploader and self.uploader.cancel then pcall(self.uploader.cancel) end
  end

  function A:reset_uploader()
    if self.uploader and self.uploader.reset then pcall(self.uploader.reset) end
  end

  return A
end

return Api
