-- 蓝牙外置拾音器管理：BLE 被动扫描、连接、配对/绑定与保存设备。
-- 说明：ESP32-S3 仅支持 BLE，不支持经典蓝牙音频；当前录音仍使用内置麦克风，
-- 本模块负责配对/连接管理，并为后续 BLE 音频协议接入预留。
local Bluetooth = {}

local MAX_DEVICES = 48
local SCAN_MS = 6000
local CONNECT_TIMEOUT_MS = 10000
local PAIR_TIMEOUT_MS = 8000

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

local function ev(data, names, index)
  if type(data) ~= "table" then return nil end
  for _, name in ipairs(names) do
    local v = data[name]
    if v ~= nil then return v end
  end
  if index then return data[index] end
  return nil
end

local function printable_name_fallback(adv)
  local best, cur = "", {}
  local function flush()
    if #cur >= 5 then
      local s = table.concat(cur)
      local letters = select(2, s:gsub("%a", ""))
      s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
      local long_enough = #s >= 6 or (s:find(" ") ~= nil and #s >= 5)
      if letters >= 3 and long_enough and s:match("^[%w%s%-_%.]+$") and #s > #best then
        best = s
      end
    end
    cur = {}
  end
  for i = 1, #adv do
    local b = adv:byte(i)
    if b >= 32 and b < 127 then
      cur[#cur + 1] = string.char(b)
    else
      flush()
    end
  end
  flush()
  if #best < 5 then return nil end
  if #best > 24 then best = best:sub(1, 24) end
  if best:sub(-1) == " " then best = best:gsub("%s+$", "") end
  return best
end

local function parse_adv_name(adv)
  if type(adv) ~= "string" then return nil end
  local i, name = 1, nil
  while i <= #adv do
    local len = string.byte(adv, i) or 0
    if len == 0 then break end
    local typ = string.byte(adv, i + 1)
    if typ == 0x09 or typ == 0x08 then
      local s = adv:sub(i + 2, i + len)
      s = s:gsub("[%z\1-\31\127]", "")
      if #s > 0 then name = s end
    end
    i = i + 1 + len
  end
  if not name or name == "" then
    -- 不少设备/手机只在厂商数据中携带名称；无标准 0x08/0x09 名称时回退提取可打印串。
    name = printable_name_fallback(adv)
  end
  return name
end

local function trim(value)
  return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function Bluetooth.ascii_name(name, addr)
  local text = tostring(name or "")
  local out = {}
  for i = 1, #text do
    local b = text:byte(i)
    if b == 9 or b == 10 or b == 13 then
      out[#out + 1] = " "
    elseif b >= 32 and b < 127 then
      out[#out + 1] = string.char(b)
    else
      out[#out + 1] = "?"
    end
  end
  local s = trim((table.concat(out):gsub("%?+", "?")))
  if s == "" or s:gsub("%?", "") == "" then
    local tail = tostring(addr or ""):gsub(":", ""):sub(-6)
    return "BLE " .. (tail ~= "" and tail or "DEVICE")
  end
  if #s > 22 then s = s:sub(1, 22) end
  return s
end

function Bluetooth.new(APP, C)
  local B = {
    app = APP,
    cfg = APP.cfg,
    supported = false,
    initialized = false,
    scanning = false,
    state = "idle", -- idle | scanning | connecting | pairing | connected | disconnected | error
    status = "未连接外置拾音器",
    error = "",
    devices = {},
    order = {},
    selected_addr = nil,
    conn = nil,
    connected_dev = nil,
    connect_target = nil,
    timers = {},
    auto_paused = false,
  }

  local function clear_timer(key)
    local t = B.timers[key]
    if t then
      pcall(function() t:stop() end)
      pcall(function() t:unregister() end)
      B.timers[key] = nil
    end
  end

  local function set_timer(key, ms, fn)
    clear_timer(key)
    if not (tmr and tmr.create) then return end
    local t = tmr.create()
    B.timers[key] = t
    t:alarm(ms, tmr.ALARM_SINGLE, function()
      if B.timers[key] == t then B.timers[key] = nil end
      pcall(function() t:unregister() end)
      pcall(fn)
    end)
  end

  local function save_bt(name, addr, addr_type, paired)
    B.cfg.bt_name = tostring(name or "")
    B.cfg.bt_addr = tostring(addr or "")
    B.cfg.bt_addr_type = tonumber(addr_type) == 1 and 1 or 0
    if paired ~= nil then B.cfg.bt_paired = paired and true or false end
    B.cfg:save()
  end

  function B:saved()
    if B.cfg.bt_addr == "" then return nil end
    return {
      name = B.cfg.bt_name,
      addr = B.cfg.bt_addr,
      addr_type = B.cfg.bt_addr_type,
      paired = B.cfg.bt_paired == true,
    }
  end

  function B:has_saved()
    return self.cfg.bt_addr ~= nil and self.cfg.bt_addr ~= ""
  end

  function B:clear_auto_retry()
    clear_timer("auto_retry")
    clear_timer("auto_reconnect")
  end

  function B:schedule_auto_connect(delay_ms)
    if not self.initialized or self.auto_paused or not self:has_saved() then return end
    clear_timer("auto_retry")
    local delay = tonumber(delay_ms) or 8000
    if delay < 200 then delay = 200 end
    set_timer("auto_retry", delay, function()
      B:auto_connect_tick()
    end)
  end

  function B:auto_connect_tick()
    if not self.initialized or self.auto_paused or not self:has_saved() then return end
    if self.state == "connected" or self.state == "pairing" then return end
    if self.state == "connecting" then return end
    if self.scanning or self.state == "scanning" then
      self:schedule_auto_connect(8000)
      return
    end
    local ok, err = self:connect_device({
      addr = self.cfg.bt_addr,
      addr_type = self.cfg.bt_addr_type,
      name = self.cfg.bt_name,
    }, true)
    if not ok then
      self:schedule_auto_connect(12000)
    end
  end

  function B:_set_error(message)
    self.error = tostring(message or "")
    self.status = tostring(message or "蓝牙操作失败")
    self.state = "error"
  end

  function B:_clear_conn(target_state, message)
    self.conn = nil
    self.connected_dev = nil
    self.connect_target = nil
    self.state = target_state or "disconnected"
    self.status = message or "蓝牙已断开"
    clear_timer("connect_timeout")
    clear_timer("pair_timeout")
  end

  function B:sorted_devices()
    local list = {}
    for _, dev in ipairs(self.order) do
      local item = self.devices[dev]
      if item then list[#list + 1] = item end
    end
    table.sort(list, function(a, b)
      local an = a.name and a.name ~= "" and 1 or 0
      local bn = b.name and b.name ~= "" and 1 or 0
      if an ~= bn then return an > bn end
      if (a.rssi or -127) ~= (b.rssi or -127) then return (a.rssi or -127) > (b.rssi or -127) end
      return tostring(a.addr) < tostring(b.addr)
    end)
    return list
  end

  function B:devices_for_display()
    local list = self:sorted_devices()
    local saved = self:saved()
    if saved then
      local found = false
      for _, dev in ipairs(list) do
        if dev.addr == saved.addr then
          dev.saved = true
          found = true
          break
        end
      end
      if not found then
        table.insert(list, 1, {
          addr = saved.addr,
          addr_type = saved.addr_type,
          name = saved.name,
          rssi = nil,
          saved = true,
          offline = true,
        })
      end
    end
    return list
  end

  function B:select(addr)
    self.selected_addr = addr
  end

  function B:selected_device()
    local list = self:devices_for_display()
    if #list == 0 then return nil end
    if self.selected_addr then
      for _, dev in ipairs(list) do
        if dev.addr == self.selected_addr then return dev end
      end
    end
    local saved = self:saved()
    if saved then
      for _, dev in ipairs(list) do
        if dev.addr == saved.addr then return dev end
      end
    end
    return list[1]
  end

  function B:move_selection(step)
    local list = self:devices_for_display()
    if #list == 0 then return end
    local index = 1
    local current = self:selected_device()
    for i, dev in ipairs(list) do
      if current and dev.addr == current.addr then index = i break end
    end
    index = ((index - 1 + step) % #list) + 1
    self.selected_addr = list[index].addr
  end

  local function handle_scan_result(data)
    local addr = ev(data, { "addr", "address" }, 2)
    if not addr or addr == "" then return end
    addr = tostring(addr):lower()
    local addr_type = tonumber(ev(data, { "addr_type" }, 1)) or 0
    local adv_type = tonumber(ev(data, { "adv_type" }, 3)) or 0
    local rssi = tonumber(ev(data, { "rssi" }, 4)) or -127
    local adv_data = ev(data, { "adv_data" }, 5)
    local parsed = parse_adv_name(adv_data)
    local size = 0
    for _ in pairs(B.devices) do size = size + 1 end
    local item = B.devices[addr]
    if not item then
      if size >= MAX_DEVICES and not (B.cfg.bt_addr ~= "" and addr == B.cfg.bt_addr:lower()) then
        return
      end
      item = { addr = addr, addr_type = addr_type, name = parsed, rssi = rssi, adv_type = adv_type }
      B.devices[addr] = item
      B.order[#B.order + 1] = addr
    else
      if parsed and parsed ~= "" then item.name = parsed end
      item.rssi = rssi
      item.addr_type = addr_type
      item.adv_type = adv_type
    end
    item.seen_ms = now_ms()
    if not B.selected_addr and parsed and parsed ~= "" then
      B.selected_addr = addr
    end
  end

  local function handle_irq(irq, data)
    if not B.initialized and B.state == "stopped" then return end
    if irq == ble.IRQ_SCAN_RESULT then
      handle_scan_result(data)
    elseif irq == ble.IRQ_SCAN_DONE then
      if B.scanning then
        B.scanning = false
        clear_timer("scan_timeout")
        pcall(function() ble.gap_scan(nil) end)
        if B.state == "scanning" then
          B.state = B.conn and "connected" or "idle"
        end
        local count = #B.order
        if B.state ~= "connected" and B.state ~= "pairing" then
          B.status = count > 0 and ("发现 " .. tostring(count) .. " 个蓝牙设备") or "未发现蓝牙设备"
          B:schedule_auto_connect(2000)
        end
      end
    elseif irq == ble.IRQ_PERIPHERAL_CONNECT then
      local conn = ev(data, { "conn_handle", "conn" }, 1)
      if conn == nil then return end
      B:clear_auto_retry()
      B.conn = conn
      local target = B.connect_target or {}
      local addr = tostring(target.addr or ev(data, { "addr", "address" }, 3) or ""):lower()
      local name = target.name or ""
      B.connected_dev = {
        addr = addr,
        addr_type = tonumber(target.addr_type or ev(data, { "addr_type" }, 2)) or 0,
        name = name,
      }
      clear_timer("connect_timeout")
      B.state = "pairing"
      B.status = "已连接，正在配对…"
      B.error = ""
      save_bt(name, addr, B.connected_dev.addr_type, B.cfg.bt_paired)
      local pok, pres, perr = true, nil, nil
      if ble.gap_pair then
        pok, pres, perr = pcall(ble.gap_pair, conn)
      end
      if not pok or pres == false or (pres == nil and perr ~= nil) then
        B.error = tostring(perr or pres or "配对请求失败")
      end
      set_timer("pair_timeout", PAIR_TIMEOUT_MS, function()
        if B.state == "pairing" then
          B.state = "connected"
          B.status = "已连接（未完成配对）"
          save_bt(name, addr, B.connected_dev and B.connected_dev.addr_type or 0, false)
        end
      end)
    elseif irq == ble.IRQ_ENCRYPTION_UPDATE then
      local ok_pair = true
      local status = tonumber(ev(data, { "status", "status_code" }, nil))
      if status and status ~= 0 then ok_pair = false end
      local bonded = ev(data, { "bonded" }, nil)
      local encrypted = ev(data, { "encrypted" }, nil)
      if ok_pair and (bonded == true or encrypted == true or (status == nil and bonded == nil and encrypted == nil)) then
        clear_timer("pair_timeout")
        B:clear_auto_retry()
        B.state = "connected"
        B.status = bonded == true and "已配对并保存" or "已连接"
        B.error = ""
        local target = B.connected_dev or {}
        save_bt(target.name or B.cfg.bt_name, target.addr or B.cfg.bt_addr,
          target.addr_type or B.cfg.bt_addr_type, bonded == true or encrypted == true)
      else
        B.error = "配对失败" .. (status and ("（状态 " .. tostring(status) .. "）") or "")
      end
    elseif irq == ble.IRQ_PERIPHERAL_DISCONNECT then
      local conn = ev(data, { "conn_handle", "conn" }, 1)
      -- 连接新设备前会断开旧连接，旧连接的延迟断开事件不应打断新的连接流程。
      if B.state == "connecting" and not B.conn then return end
      if B.conn ~= nil and conn ~= nil and conn ~= B.conn then return end
      B:_clear_conn("disconnected", "蓝牙设备已断开")
      if B:has_saved() and not B.auto_paused then
        B:schedule_auto_connect(5000)
      end
    end
  end

  function B:init()
    if self.initialized then return true end
    self.supported = (ble ~= nil and type(ble.gap_scan) == "function"
      and type(ble.irq) == "function")
    if not self.supported then
      self.status = "当前固件不支持蓝牙"
      self.state = "error"
      return false
    end
    pcall(ble.active, true)
    local iok, ierr = pcall(ble.irq, handle_irq)
    if not iok then
      self.supported = false
      self:_set_error("蓝牙初始化失败：" .. tostring(ierr))
      return false
    end
    self.initialized = true
    self.state = "idle"
    self.status = self.cfg.bt_addr ~= "" and "未连接外置拾音器" or "未添加外置拾音器"
    if self:has_saved() and not self.auto_paused then
      -- 已保存/已配对的蓝牙拾音器在应用启动后自动连接，失败会定时重试。
      self:schedule_auto_connect(900)
    end
    return true
  end

  function B:stop_scan()
    clear_timer("scan_timeout")
    local was = self.scanning
    self.scanning = false
    if was then pcall(function() ble.gap_scan(nil) end) end
    if self.state == "scanning" then
      self.state = self.conn and "connected" or "idle"
    end
  end

  function B:start_scan()
    if not self.initialized then
      if not self:init() then return false, self.error end
    end
    if self.state == "connecting" or self.state == "pairing" then
      return false, "正在连接蓝牙设备"
    end
    self:stop_scan()
    self:clear_auto_retry()
    self.devices = {}
    self.order = {}
    self.selected_addr = nil
    self.scanning = true
    self.state = "scanning"
    self.error = ""
    self.status = "正在扫描蓝牙设备…"
    local ok, res, res_err = pcall(ble.gap_scan, SCAN_MS, 30000, 30000, false)
    if not ok or res == false or (res == nil and res_err ~= nil) then
      self.scanning = false
      self:_set_error("扫描失败：" .. tostring(res_err or res or "unknown"))
      return false, self.error
    end
    set_timer("scan_timeout", SCAN_MS + 400, function()
      if B.scanning then
        B.scanning = false
        pcall(function() ble.gap_scan(nil) end)
        if B.state == "scanning" then B.state = B.conn and "connected" or "idle" end
        local count = 0
        for _ in pairs(B.devices) do count = count + 1 end
        if B.state ~= "connected" and B.state ~= "pairing" then
          B.status = count > 0 and ("发现 " .. tostring(count) .. " 个蓝牙设备") or "未发现蓝牙设备"
            B:schedule_auto_connect(2000)
        end
      end
    end)
    return true
  end

  function B:connect_device(dev, is_auto)
    if not self.initialized then
      if not self:init() then return false, self.error end
    end
    if not dev or not dev.addr or dev.addr == "" then
      return false, "请选择蓝牙设备"
    end
    if self.state == "connecting" or self.state == "pairing" then
      return false, "正在连接蓝牙设备"
    end
    if not is_auto then
      self.auto_paused = false
    end
    self:clear_auto_retry()
    self:stop_scan()
    clear_timer("pair_timeout")
    if self.conn then
      pcall(function() ble.gap_disconnect(self.conn) end)
      self.conn = nil
    end
    self.connect_target = {
      addr = tostring(dev.addr):lower(),
      addr_type = tonumber(dev.addr_type) == 1 and 1 or 0,
      name = tostring(dev.name or ""),
    }
    self.connected_dev = nil
    self.state = "connecting"
    self.error = ""
    self.status = "正在连接 " .. Bluetooth.ascii_name(dev.name, dev.addr) .. "…"
    local ok, res, res_err = pcall(ble.gap_connect,
      self.connect_target.addr_type, self.connect_target.addr, 8000)
    if not ok or res == false or (res == nil and res_err ~= nil) then
      self:_set_error("连接失败：" .. tostring(res_err or res or "unknown"))
      self.connect_target = nil
      if self:has_saved() and not self.auto_paused then
        self:schedule_auto_connect(12000)
      end
      return false, self.error
    end
    set_timer("connect_timeout", CONNECT_TIMEOUT_MS, function()
      if B.state == "connecting" then
        B:_set_error("连接超时")
        B.connect_target = nil
        if B:has_saved() and not B.auto_paused then
          B:schedule_auto_connect(15000)
        end
      end
    end)
    return true
  end

  function B:disconnect(manual)
    if manual ~= false then
      self.auto_paused = true
      self:clear_auto_retry()
    end
    clear_timer("connect_timeout")
    clear_timer("pair_timeout")
    if self.conn then pcall(function() ble.gap_disconnect(self.conn) end) end
    self:_clear_conn("disconnected", "已断开蓝牙连接")
  end

  function B:forget()
    self.auto_paused = false
    self:clear_auto_retry()
    self:disconnect(false)
    self.cfg.bt_name = ""
    self.cfg.bt_addr = ""
    self.cfg.bt_addr_type = 0
    self.cfg.bt_paired = false
    self.cfg:save()
    self.status = "已忘记外置拾音器"
    return true
  end

  function B:snapshot()
    local devices = self:sorted_devices()
    local list = {}
    for i, dev in ipairs(devices) do
      if i > 24 then break end
      list[#list + 1] = {
        addr = dev.addr,
        addr_type = dev.addr_type,
        name = dev.name or "",
        rssi = dev.rssi,
      }
    end
    local connected = self.conn ~= nil and (self.state == "pairing" or self.state == "connected")
    return {
      supported = self.supported,
      initialized = self.initialized,
      scanning = self.scanning,
      state = self.state,
      status = self.status,
      error = self.error,
      connected = connected,
      pairing = self.state == "pairing",
      connected_device = self.connected_dev and {
        addr = self.connected_dev.addr,
        addr_type = self.connected_dev.addr_type,
        name = self.connected_dev.name,
      } or nil,
      saved = self:saved(),
      devices = list,
      selected_addr = self.selected_addr,
      total = #devices,
    }
  end

  function B:shutdown()
    self.initialized = false
    clear_timer("scan_timeout")
    clear_timer("connect_timeout")
    clear_timer("pair_timeout")
    clear_timer("auto_retry")
    clear_timer("auto_reconnect")
    if self.scanning then
      self.scanning = false
      pcall(function() ble.gap_scan(nil) end)
    end
    if self.conn then
      pcall(function() ble.gap_disconnect(self.conn) end)
      self.conn = nil
    end
    if self.supported then pcall(function() ble.irq(nil) end) end
  end

  return B
end

return Bluetooth
