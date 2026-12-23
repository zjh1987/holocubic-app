-- SPDX-License-Identifier: GPL-3.0-only
-- I2S supplies little-endian 32-bit words. The high 16 bits contain the signal.
local Mic = {}
Mic.__index = Mic
local thresholds = {1100, 440, 160}

-- 小智常驻服务启用唤醒/会话时会在共享 RAM 写入 xiaozhi.audio.mode；
-- 同时确认 xiaozhi-service 确实在运行，避免服务被停止后 RAM 标记残留导致麦克风永久让出。
-- 当服务处于 wake 模式时，它会把唤醒采集的实时响度写入 xiaozhi.audio.level，
-- 鱼缸直接使用该响度做声控喂食，不再重复打开 I2S，从而同时保留唤醒词和声控喂食。
local last_service_check = nil
local service_running_cache = nil

local function ram_get(key)
  local store = rawget(_G, "ram")
  if not store or type(store.get) ~= "function" then return nil end
  local ok, value = pcall(store.get, key)
  if ok then return value end
  return nil
end

local function xiaozhi_audio_owner(now)
  local mode = ram_get("xiaozhi.audio.mode")
  if type(mode) ~= "string" then return nil end
  if mode ~= "wake" and mode ~= "listen" and mode ~= "speak" then return nil end
  if app and type(app.services) == "function" then
    now = tonumber(now) or 0
    if service_running_cache == nil or last_service_check == nil
        or (now - last_service_check) >= 1.0 or now < last_service_check then
      last_service_check = now
      local ok_s, services = pcall(app.services)
      local running = true
      if ok_s and type(services) == "table" then
        running = false
        for _, item in ipairs(services) do
          if type(item) == "table" and item.id == "xiaozhi-service" and item.running ~= false then
            running = true
            break
          end
        end
      end
      service_running_cache = running
    end
    if service_running_cache == false then return nil end
  end
  return mode
end

function Mic.new()
  return setmetatable({level=0, state="off", rms=0, tail="", armed=false}, Mic)
end

function Mic:stop()
  if self.running then pcall(i2s.stop, 0) end
  self.running, self.state, self.tail, self.rms = false, "off", "", 0
end

function Mic:set(level)
  if level == self.level then return end
  self:stop()
  self.level, self.retry_at = level, 0
end

function Mic:window(rms, now, tank)
  self.rms = rms
  if now < self.warm_until then
    self.floor = self.floor * 0.8 + rms * 0.2
    return
  end
  local high = math.max(thresholds[self.level], self.floor*3.2 + 45)
  if rms < high * 0.55 then
    self.armed = true
    self.floor = self.floor * 0.97 + rms * 0.03
  elseif self.armed and rms >= high then
    self.armed = false
    tank:feed(now, "sound")
  end
end

function Mic:poll(now, tank)
  if self.level == 0 then return end
  local owner = xiaozhi_audio_owner(now)
  if owner then
    if self.running then self:stop() end
    if owner == "wake" then
      if not self.yield_warm then
        self.yield_warm = true
        self.floor = 0
        self.warm_until = now + 0.45
        self.armed = false
      end
      local level = tonumber(ram_get("xiaozhi.audio.level")) or 0
      self.state = "listening"
      self:window(level, now, tank)
    else
      self.yield_warm = false
      self.state = "off"
      self.rms = 0
    end
    return
  end
  self.yield_warm = false
  if not self.running then
    if now < self.retry_at then return end
    self.retry_at = now + 5
    if not (i2s and i2s.start and i2s.read and i2s.stop) then self.state = "unavailable"; return end
    local ok = pcall(i2s.start, 0, {
      mode=i2s.MODE_MASTER | i2s.MODE_RX, rate=8000, bits=32,
      channel=i2s.CHANNEL_ONLY_LEFT, format=i2s.FORMAT_I2S, buffer_count=4, buffer_len=128
    })
    if not ok then self.state = "busy"; return end
    self.running, self.state, self.floor, self.warm_until = true, "listening", 0, now + 0.45
    self.armed = false
  end
  -- Nonblocking DMA read. Use 16 ms windows so a clap survives averaging.
  local ok, chunk = pcall(i2s.read, 0, 2048, 0)
  if not ok then
    self:stop()
    self.state, self.retry_at = "unavailable", now + 5
    return
  end
  if not chunk or #chunk == 0 then return end
  local data = self.tail .. chunk
  local pos = 1
  while pos + 511 <= #data do
    -- The device Lua uses 32-bit integers; a loud window can exceed their sum range.
    local total, power = 0, 0.0
    for i = pos + 2, pos + 510, 4 do
      local lo, hi = data:byte(i, i + 1)
      local sample = lo + (hi < 128 and hi or hi - 256) * 256
      total, power = total + sample, power + sample*sample
    end
    local mean = total / 128
    self:window(math.sqrt(math.max(0, power / 128 - mean*mean)), now, tank)
    pos = pos + 512
  end
  self.tail = data:sub(pos)
end

return Mic
