-- 敲击手势：基于 IMU 冲击计数（双击 / 三击）。
-- 固件约 60ms 采一次 IMU，无法像手机那样精确识别 tap，这里按“加速度尖峰计数”实现：
--   1) 优先读 imu.raw() 的合加速度，尖峰超过阈值记一次敲击；
--   2) 旧固件没有 imu.raw() 时退回姿态角变化量近似。
-- 手势只在后台开启后生效，且不替代 HOME 键、网页控制等原有方式。
local Gesture = {}

local MIN_GAP_MS = 130        -- 相邻两次敲击的最小间隔，避免同一冲击震动重复计数
local IDLE_SETTLE_MS = 850    -- 空闲时等更久再结算，避免三击被提前判成双击
local TRANSPORT_MS = 500      -- 冲击持续超过该时长才判为搬运/偏移
local DISPATCH_COOLDOWN = 400
local TILT_BLOCK_MS = 800     -- 识别到敲击后屏蔽倾斜翻页
local BASELINE_HOLD_MS = 450  -- 敲击后这段时间内不更新基线
local PEAK_MEMORY_MS = 5000   -- 诊断用峰值保持时间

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

function Gesture.new(APP)
  local G = {
    app = APP,
    cfg = APP.cfg,
    seq = nil,
    baseline = nil, -- 静止合加速度基准，首样本自动学习
    noise = 0.0015,
    mag = 0,
    impulse = 0,
    peak_impulse = 0,
    peak_ms = 0,
    max_impulse = 0,
    source = "accel",
    samples = 0,
    taps = 0,
    first_ms = 0,
    last_tap_ms = 0,
    settle_at = 0,
    high_since = 0,
    discard_until = 0,
    block_tilt_until = 0,
    pulse_active = false,
    pulse_peak = 0,
    pulse_start = 0,
    last_roll = nil,
    last_pitch = nil,
    calib = { active = false },
    on_taps = nil,
  }

  function G:enabled()
    return self.cfg.tap_enabled == true
  end

  function G:threshold()
    local mg = tonumber(self.cfg.tap_threshold_mg) or 15
    if mg < 8 then mg = 8 elseif mg > 2000 then mg = 2000 end
    local th = mg / 1000
    local floor = (tonumber(self.noise) or 0.0015) * 5
    if th < floor then th = floor end
    -- 姿态角模式灵敏度不同，按比例放低门槛
    if self.source == "angle" then th = th * 0.3 end
    return th
  end

  function G:calib_threshold()
    -- 标定阶段用很低门槛采集样本，避免“阈值过高导致标定什么都采不到”
    local noise_floor = (tonumber(self.noise) or 0.0015) * 5
    local th = math.max(0.006, math.min(0.05, noise_floor))
    if self.source == "angle" then th = th * 0.3 end
    return th
  end

  function G:window_ms()
    local v = tonumber(self.cfg.tap_window_ms) or 1800
    if v < 600 then v = 600 elseif v > 4000 then v = 4000 end
    return v
  end

  function G:settle_ms()
    local v = tonumber(self.cfg.tap_settle_ms) or 350
    if v < 200 then v = 200 elseif v > 1200 then v = 1200 end
    return v
  end

  function G:settle_target()
    local v = self:settle_ms()
    if self.app and self.app.tap_is_idle and self.app:tap_is_idle() then
      if v < IDLE_SETTLE_MS then v = IDLE_SETTLE_MS end
    end
    return v
  end

  function G:clear_taps()
    self.taps = 0
    self.first_ms = 0
    self.last_tap_ms = 0
    self.settle_at = 0
  end

  function G:reset()
    self:clear_taps()
    self.high_since = 0
    self.discard_until = 0
    self.block_tilt_until = 0
    self.pulse_active = false
    self.pulse_peak = 0
    self.pulse_start = 0
    self.seq = nil
    self.baseline = nil
    self.noise = 0.0015
    self.mag = 0
    self.impulse = 0
    self.peak_impulse = 0
    self.peak_ms = 0
    self.max_impulse = 0
    self.source = "accel"
    self.last_roll = nil
    self.last_pitch = nil
  end

  function G:blocking_tilt(now)
    return (now or now_ms()) < self.block_tilt_until
  end

  -- 读取一次冲击强度（单位近似 g），返回 nil 表示本次没有新样本。
  function G:read_impulse(roll, pitch, now)
    if imu and imu.raw then
      local ax, ay, az, _, _, _, _, seq = imu.raw()
      if ax == nil then return nil end
      if seq ~= nil and seq == self.seq then return nil end
      self.seq = seq
      self.samples = (self.samples or 0) + 1
      local x, y, z = ax / 4096, ay / 4096, az / 4096
      local mag = math.sqrt(x * x + y * y + z * z)
      self.mag = mag
      self.source = "accel"
      -- 首样本直接以实际静止合加速度为基线，兼容不同量程/零偏的 IMU
      if not self.baseline then self.baseline = mag end
      local impulse = mag - self.baseline
      -- 静止状态下缓慢跟踪基线并估计噪声；敲击后短时间内不更新，避免把敲击吃掉
      local active_tap = self.last_tap_ms ~= 0 and (now - self.last_tap_ms) < BASELINE_HOLD_MS
      if self.high_since == 0 and not active_tap then
        if math.abs(impulse) < 0.25 then
          self.baseline = self.baseline + (mag - self.baseline) * 0.12
          self.noise = self.noise * 0.96 + math.abs(impulse) * 0.04
        end
      end
      self.impulse = impulse
      if impulse > self.peak_impulse then
        self.peak_impulse = impulse
        self.peak_ms = now
      elseif self.peak_ms and (now - self.peak_ms) > PEAK_MEMORY_MS then
        self.peak_impulse = 0
      end
      if impulse > self.max_impulse then self.max_impulse = impulse end
      return impulse
    end
    -- 兼容旧固件：用姿态角的相邻变化量近似冲击（20° 变化折算为 1g）
    if self.last_roll == nil then
      self.last_roll, self.last_pitch = tonumber(roll) or 0, tonumber(pitch) or 0
      return nil
    end
    local droll = math.abs((tonumber(roll) or 0) - self.last_roll)
    local dpitch = math.abs((tonumber(pitch) or 0) - self.last_pitch)
    self.last_roll, self.last_pitch = tonumber(roll) or 0, tonumber(pitch) or 0
    self.source = "angle"
    return math.max(droll, dpitch) / 20
  end

  function G:add_tap(now, impulse)
    if self.taps == 0 then
      self.first_ms = now
    elseif (now - self.first_ms) > self:window_ms() then
      -- 超出计数窗口，从这一下重新开始
      self:clear_taps()
      self.first_ms = now
    end
    self.taps = self.taps + 1
    self.last_tap_ms = now
    self.settle_at = now + self:settle_target()
    self.block_tilt_until = now + TILT_BLOCK_MS
    if self.calib.active then
      local peaks = self.calib.peaks
      peaks[#peaks + 1] = impulse
      if #peaks > 1 then
        local gaps = self.calib.gaps
        gaps[#gaps + 1] = now - (self.calib.last_ms or now)
      end
      self.calib.last_ms = now
      return
    end
    if self.taps > 3 then
      -- 连续乱敲：丢弃本次，冷却一段时间
      self:clear_taps()
      self.discard_until = now + DISPATCH_COOLDOWN
    end
  end

  function G:step(now, impulse)
    if impulse == nil then return end
    if now < self.discard_until then
      -- 冷却期间清掉脉冲和持续高冲击计时，避免冷却结束后立刻又判搬运而永久失效
      self.high_since = 0
      self.pulse_active = false
      self.pulse_peak = 0
      return
    end
    local th = self.calib.active and self:calib_threshold() or self:threshold()
    if impulse >= th then
      if self.high_since == 0 then self.high_since = now end
      if not self.pulse_active then
        self.pulse_active = true
        self.pulse_peak = impulse
        self.pulse_start = now
      elseif impulse > self.pulse_peak then
        self.pulse_peak = impulse
      end
      local high_ms = now - self.high_since
      if high_ms >= TRANSPORT_MS then
        if self.pulse_peak >= math.max(0.5, th * 1.8) then
          -- 持续大冲击：拿起 / 挪动设备，不当作敲击
          self:clear_taps()
          self.discard_until = now + 700
        else
          -- 持续小幅超阈值：多半是基线/零偏，直接把基线收敛过去，不进入永久丢弃
          self.baseline = self.baseline + (self.mag - self.baseline) * 0.25
        end
        self.high_since = 0
        self.pulse_active = false
        self.pulse_peak = 0
      end
      return
    end
    -- 回落到阈值以下：一个连续脉冲只算一次敲击（取脉冲峰值），避免震动余波重复计数
    if self.pulse_active then
      local peak = self.pulse_peak
      local duration = now - self.pulse_start
      self.pulse_active = false
      self.pulse_peak = 0
      self.high_since = 0
      if duration <= TRANSPORT_MS then
        if self.last_tap_ms == 0 or (now - self.last_tap_ms) >= MIN_GAP_MS then
          self:add_tap(now, peak)
        end
      end
    else
      self.high_since = 0
    end
  end

  -- 由 IMU 事件回调驱动：先更新敲击状态，再交给倾斜翻页逻辑。
  function G:on_imu(roll, pitch)
    if not self:enabled() and not self.calib.active then return end
    local now = now_ms()
    self:step(now, self:read_impulse(roll, pitch, now))
  end

  -- 由主循环定时驱动：结算手势、结束标定。
  function G:update(now)
    now = now or now_ms()
    if self.calib.active then
      if now >= (self.calib.until_ms or 0) then
        self:finish_calibration(now)
      end
      return
    end
    if not self:enabled() then
      if self.taps > 0 then self:clear_taps() end
      return
    end
    if self.taps > 0 and now >= self.settle_at then
      local count = self.taps
      self:clear_taps()
      self.discard_until = now + DISPATCH_COOLDOWN
      if self.on_taps then
        local ok, err = pcall(self.on_taps, count)
        if not ok and print then print("[meeting_memory] tap handler: " .. tostring(err)) end
      end
    elseif self.taps > 0 and (now - self.first_ms) > (self:window_ms() + 800) then
      self:clear_taps()
    end
  end

  function G:start_calibration(ms)
    ms = tonumber(ms) or 12000
    if ms < 3000 then ms = 3000 elseif ms > 20000 then ms = 20000 end
    local now = now_ms()
    self.calib = { active = true, until_ms = now + ms, peaks = {}, gaps = {}, last_ms = now }
    self:clear_taps()
    self.high_since = 0
    self.discard_until = now
    self.block_tilt_until = now + ms + 500
    return ms
  end

  function G:finish_calibration(now)
    now = now or now_ms()
    local peaks = self.calib.peaks or {}
    self:clear_taps()
    self.high_since = 0
    self.discard_until = now + DISPATCH_COOLDOWN
    if #peaks == 0 then
      local msg = "未检测到敲击，请稍微用力敲击机身或桌面"
      self.calib = { active = false, error = msg }
      if self.app and self.app.on_tap_calibration_failed then
        pcall(self.app.on_tap_calibration_failed, self.app, msg)
      end
      return
    end
    -- 取最大的最多 3 个峰值，取其中最小值作为“最轻一击”，容忍少量噪声误采
    local sorted = {}
    for i, v in ipairs(peaks) do sorted[i] = v end
    table.sort(sorted, function(a, b) return a > b end)
    local k = math.min(3, #sorted)
    local min_peak = sorted[k]
    local max_peak = sorted[1]
    local sum_top = 0
    for i = 1, k do sum_top = sum_top + sorted[i] end
    local suggest = math.floor(math.max(0.008, min_peak * 0.55) * 1000)
    if self.source == "angle" then
      suggest = math.floor(math.max(0.008, min_peak * 0.55) * 1000 / 0.3)
    end
    if suggest > 1500 then suggest = 1500 elseif suggest < 8 then suggest = 8 end
    local gaps = self.calib.gaps or {}
    local max_gap = 0
    for _, v in ipairs(gaps) do
      if v > max_gap then max_gap = v end
    end
    self.calib = {
      active = false,
      done = true,
      count = #peaks,
      min_peak = min_peak,
      max_peak = max_peak,
      avg_peak = sum_top / k,
      max_gap = max_gap,
      suggestion_mg = suggest,
      source = self.source,
    }
    if self.app and self.app.apply_tap_calibration then
      pcall(self.app.apply_tap_calibration, self.app, suggest, max_gap)
    end
  end

  -- 供网页显示的状态
  function G:snapshot()
    local calib = self.calib or {}
    local out = {
      enabled = self:enabled(),
      threshold_mg = tonumber(self.cfg.tap_threshold_mg) or 15,
      window_ms = self:window_ms(),
      settle_ms = self:settle_ms(),
      taps = self.taps,
      pending_taps = self.taps,
      source = self.source,
      raw_available = (imu and imu.raw) ~= nil,
      samples = tonumber(self.samples) or 0,
      mag = tonumber(self.mag) or 0,
      baseline = tonumber(self.baseline) or 0,
      impulse = tonumber(self.impulse) or 0,
      peak_impulse = tonumber(self.peak_impulse) or 0,
      max_impulse = tonumber(self.max_impulse) or 0,
      noise = tonumber(self.noise) or 0,
      calibrating = calib.active == true,
      calib_remaining_ms = 0,
      calib_done = calib.done == true,
      calib_error = tostring(calib.error or ""),
      calib_count = tonumber(calib.count) or 0,
      calib_min_peak = tonumber(calib.min_peak) or 0,
      calib_max_peak = tonumber(calib.max_peak) or 0,
      calib_avg_peak = tonumber(calib.avg_peak) or 0,
      calib_max_gap = tonumber(calib.max_gap) or 0,
      calib_suggestion_mg = tonumber(calib.suggestion_mg) or 0,
    }
    if calib.active then
      local remain = (calib.until_ms or 0) - now_ms()
      if remain > 0 then out.calib_remaining_ms = remain end
    end
    return out
  end

  return G
end

return Gesture
