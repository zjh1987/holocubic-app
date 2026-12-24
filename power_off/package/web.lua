-- 一键关机 Web 控制页：http://<设备IP>/ 或 http://<设备IP>/<route_base>/
local Web = {}
Web.__index = Web

local function codec()
  return rawget(_G, "json") or rawget(_G, "sjson")
end

local function encode(doc)
  local lib = codec()
  if lib and lib.encode then
    local ok, raw = pcall(lib.encode, doc)
    if ok and type(raw) == "string" then return raw end
  end
  return '{"ok":false,"error":"encode_failed"}'
end

local function decode(raw)
  if type(raw) ~= "string" or raw == "" or #raw > 2048 then return nil end
  local lib = codec()
  if not lib or not lib.decode then return nil end
  local ok, value = pcall(lib.decode, raw)
  if ok and type(value) == "table" then return value end
  return nil
end

local function device_ip()
  if wifi and wifi.sta and wifi.sta.getip then
    local ok, value = pcall(wifi.sta.getip)
    if ok and type(value) == "string" then return value end
  end
  return ""
end

local function response(doc, status)
  return {
    status = status or "200 OK",
    type = "application/json; charset=utf-8",
    headers = {
      ["Cache-Control"] = "no-store",
      ["X-Content-Type-Options"] = "nosniff",
    },
    body = encode(doc),
  }
end

local function fail(message, status)
  return response({ ok = false, error = tostring(message or "操作失败") }, status)
end

function Web.new(APP, directory)
  local base = (app and app.route_base and app.route_base()) or "/power_off"
  base = tostring(base):gsub("/+$", "")
  if base == "" then base = "/power_off" end
  return setmetatable({
    APP = APP,
    dir = directory,
    base = base,
    routes = {},
    token = tostring(tmr.now and tmr.now() or 0) .. "-" .. tostring(math.random(100000, 999999)),
    started = false,
  }, Web)
end

function Web:public_url()
  local ip = device_ip()
  if ip == "" then return "" end
  return "http://" .. ip .. self.base .. "/"
end

function Web:snapshot(extra)
  local A = self.APP
  local phase = A.phase or "unknown"
  local module_ready = type(A.power) == "table" and type(A.power.off) == "function"
  local can_shutdown = A.running == true and phase == "ready" and module_ready
  local snap = {
    ok = true,
    version = A.version or "",
    phase = phase,
    running = A.running == true,
    module_ready = module_ready,
    module_error = A.module_error or "",
    can_shutdown = can_shutdown,
    busy = phase == "going" or phase == "stopping",
    led_off = A.led_off == true,
    source = A.shutdown_source or "",
    uptime_ms = (A.started_ms and A.started_ms > 0) and math.max(0, (A.now and A.now() or 0) - A.started_ms) or 0,
    device_ip = device_ip(),
    web_url = self:public_url(),
    token = self.token,
  }
  if type(extra) == "table" then
    for k, v in pairs(extra) do snap[k] = v end
  end
  return snap
end

function Web:serve_control()
  local path = self.dir .. "control.html"
  local body = nil
  if file and file.getcontents then
    local ok, raw = pcall(file.getcontents, path)
    if ok and type(raw) == "string" then body = raw end
  end
  if not body then
    body = "<!doctype html><meta charset='utf-8'><title>一键关机</title>"
      .. "<h1>一键关机</h1><p>control.html 缺失，请重新上传应用文件。</p>"
  end
  body = body:gsub("__POWER_OFF_BASE__", self.base)
  body = body:gsub("__POWER_OFF_URL__", self:public_url())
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

function Web:start()
  if self.started then return true end
  if not (httpd and httpd.dynamic) then return false end
  if httpd.start then
    pcall(function()
      httpd.start({
        webroot = self.dir,
        auto_index = httpd.INDEX_NONE or 0,
        max_handlers = 40,
      })
    end)
  end
  local GET, POST = httpd.GET, httpd.POST
  local function route(method, suffix, handler)
    local path = self.base .. suffix
    local ok, err = pcall(function() return httpd.dynamic(method, path, handler) end)
    if ok and not err then
      self.routes[#self.routes + 1] = { method = method, path = path }
    elseif print then
      print("[PowerOff] route failed " .. tostring(path) .. ": " .. tostring(err))
    end
  end

  route(GET, "", function()
    return {
      status = "302 Found",
      type = "text/plain; charset=utf-8",
      headers = { ["Location"] = self.base .. "/", ["Cache-Control"] = "no-store" },
      body = "",
    }
  end)
  route(GET, "/", function() return self:serve_control() end)
  route(GET, "/control.html", function() return self:serve_control() end)

  route(GET, "/api/state", function()
    local ok, snap = pcall(function() return self:snapshot() end)
    if not ok then return fail("状态生成失败：" .. tostring(snap), "500 Internal Server Error") end
    return response(snap)
  end)

  route(POST, "/api/poweroff", function(req)
    local raw = ""
    if req and req.getbody then raw = req.getbody() or "" end
    local doc = decode(raw) or {}
    if doc.token ~= self.token then
      return fail("页面已过期，请刷新网页后重试", "403 Forbidden")
    end
    local ok, reason = self.APP.request_shutdown("web")
    if not ok then
      if reason == "already" then
        return response({ ok = true, accepted = true, already = true, state = self:snapshot() })
      end
      local message = reason == "module_unavailable" and "关机模块不可用，请检查应用文件"
        or (reason == "exited" and "应用已退出" or ("无法启动关机：" .. tostring(reason or "未知错误")))
      return fail(message, "409 Conflict")
    end
    return response({ ok = true, accepted = true, state = self:snapshot() })
  end)

  self.started = #self.routes > 0
  return self.started
end

function Web:stop()
  if httpd and httpd.unregister then
    for i = #self.routes, 1, -1 do
      local route = self.routes[i]
      pcall(httpd.unregister, route.method, route.path)
    end
  end
  self.routes = {}
  self.started = false
end

return Web
