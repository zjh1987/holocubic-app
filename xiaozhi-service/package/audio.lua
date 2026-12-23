-- Exclusive native RX/Opus or TX/Opus; no simultaneous capture and playback.
local M={}
local string_byte=string.byte
-- 通过共享 RAM 向其他前端应用发布当前音频归属（wake/listen/speak/off）与唤醒采集的实时响度，
-- 需要声音触发的前台应用可在让出 I2S 的情况下继续使用服务采集到的响度。
local function publish_audio_mode(mode)
  local store = rawget(_G, "ram")
  if store and type(store.set) == "function" then
    pcall(store.set, "xiaozhi.audio.mode", tostring(mode or "off"))
  end
end
local function publish_sound_level(level)
  local store = rawget(_G, "ram")
  if store and type(store.set) == "function" then
    pcall(store.set, "xiaozhi.audio.level", math.floor(tonumber(level) or 0))
  end
end
-- 按 128 个采样（16kHz 下 8ms）窗口估算 32-bit I2S 高 16 位的 RMS 峰值；
-- 以步长 8 抽样（每窗口 16 个样本）降低 Lua 计算量，阈值口径与赛博鱼缸声控保持一致。
local function raw_peak_rms(raw)
  local total = #raw
  local maxr = 0
  local pos = 1
  local win_bytes = 128 * 4
  while pos + win_bytes - 1 <= total do
    local sum_sq = 0.0
    local idx = pos
    local last = pos + win_bytes - 16
    local count = 0
    while idx <= last do
      local lo = string_byte(raw, idx + 2) or 0
      local hi = string_byte(raw, idx + 3) or 0
      local v = lo + hi * 256
      if v >= 32768 then v = v - 65536 end
      sum_sq = sum_sq + v * v
      count = count + 1
      idx = idx + 32
    end
    if count > 0 then
      local rms = math.sqrt(sum_sq / count)
      if rms > maxr then maxr = rms end
    end
    pos = pos + win_bytes
  end
  return maxr
end
function M.new(cfg)
  local self={cfg=cfg,mode="off",voice_ready=false,wake_ready=false,wake_missing=false,
    wake_capture_active=false,capture_active=false,play_count=0,send_frames=0,
    wake_frames=0,detect_count=0,pcm_bytes=0,level=0,last_error="",
    wake_backend="native",wake_lua_active=false,wake_chunk_bytes=0,wake_chunk_samples=0,
    wake_raw_pending="",wake_level=0,wake_level_peak=0,wake_chunks=0,wake_gain_shift=0,
    wake_empty_ticks=0}
  local timer,generation,ticks=nil,0,0
  local function call(fn,...)
    if not fn then return false,"native API missing" end
    local ok,value,err=pcall(fn,...)
    if not ok then return false,tostring(value) end
    return value,err
  end
  function self:fail(message)
    if self.last_error~="" then return false end
    message=tostring(message or "unknown audio error")
    if not message:find("^audio:") then message="audio: "..message end
    self.last_error,self.last_failure=message,message
    self:stop_i2s()
    publish_audio_mode("off")
    if self.on_error then self.on_error(message) end
    return false
  end
  function self:info()
    return {mode=self.mode,wake_ready=self.wake_ready,wake_missing=self.wake_missing,
      wake_capture_active=self.wake_capture_active,voice_ready=self.voice_ready,
      pcm_bytes=self.pcm_bytes,send_frames=self.send_frames,wake_frames=self.wake_frames,
      detect_count=self.detect_count,play_count=self.play_count,level=self.level,last_error=self.last_error,
      wake_backend=self.wake_backend,wake_lua=self.wake_lua_active,
      wake_chunk_samples=self.wake_chunk_samples,wake_chunks=self.wake_chunks,
      wake_level=self.wake_level,wake_level_peak=self.wake_level_peak}
  end
  function self:begin_wake_bridge() return false end
  function self:is_wake_bridge() return false end
  function self:load_voice()
    if not self.voice then
      local ok,mod=pcall(require,cfg.XZ_MODULE)
      if not ok or type(mod)~="table" then return self:fail("voice module load: "..tostring(mod)) end
      self.voice=mod.voice
    end
    return self.voice
  end
  function self:start_codecs()
    if self.voice_ready then return true end
    if not self:load_voice() then return false end
    local ok,err=call(self.voice and self.voice.start,{
      rate=cfg.AUDIO.rate,channels=cfg.AUDIO.channels,frame_ms=cfg.AUDIO.frame_ms,
      tx=true,rx=true,hold_audio=false,bitrate=cfg.AUDIO.bitrate,complexity=cfg.AUDIO.complexity})
    if not ok then return self:fail(err or "codec start failed") end
    self.voice_ready=true;call(self.voice.set_volume,cfg.AUDIO.volume or 0);return true
  end
  function self:start_wake_model()
    if self.wake_ready then return true end
    if not file.exists(cfg.WAKE_INDEX) or not file.exists(cfg.WAKE_DATA) then
      self.wake_missing=true;return self:fail("wake model missing")
    end
    if not self.wake then
      local ok,mod=pcall(require,cfg.WAKE_MODULE)
      if not ok or type(mod)~="table" then return self:fail("wake module load: "..tostring(mod)) end
      self.wake=mod
    end
    local ok,err=call(self.wake.start,{model=cfg.WAKE_MODEL,model_root=cfg.WAKE_ROOT})
    if not ok then return self:fail(err or "wake model start failed") end
    self.wake_ready,self.wake_missing=true,false;return true
  end
  function self:stop_i2s()
    generation=generation+1
    if timer then timer:stop();timer:unregister();timer=nil end
    if self.playback_queue then self.playback_queue:clear() end
    if self.wake_lua_active then
      if i2s and i2s.stop then pcall(i2s.stop,0) end
      self.wake_lua_active=false
      self.wake_raw_pending=""
      self.wake_level_peak=0
      self.wake_level=0
      publish_sound_level(0)
    elseif self.wake_capture_active then
      call(self.wake.capture_stop)
    end
    if self.capture_active then call(self.voice.capture_stop) end
    if self.playback_active then
      local status=call(self.voice.playback_status)
      if type(status)=="table" then self.last_native_status=status end
      call(self.voice.playback_stop)
    end
    self.wake_capture_active,self.capture_active,self.playback_active=false,false,false
    self.playback_finishing,self.finish_sent=false,false
    self.mode="off"
  end
  function self:start_wake_lua()
    if not (i2s and i2s.start and i2s.read and i2s.stop) then return false,"lua i2s unavailable" end
    if not (self.wake and self.wake.feed_i2s) then return false,"wake feed_i2s unavailable" end
    local info=self.wake.info and self.wake.info() or {}
    local chunk=tonumber(info.chunk_samples) or 0
    if chunk<=0 then return false,"wake chunk size unavailable" end
    pcall(function() i2s.stop(0) end)
    local ok,err=pcall(function()
      i2s.start(0,{mode=i2s.MODE_MASTER|i2s.MODE_RX,rate=16000,bits=32,
        channel=i2s.CHANNEL_ONLY_LEFT,format=i2s.FORMAT_I2S,buffer_count=6,buffer_len=512})
    end)
    if not ok then return false,tostring(err or "lua i2s start failed") end
    self.wake_lua_active=true
    self.wake_chunk_samples=chunk
    self.wake_chunk_bytes=chunk*4
    self.wake_raw_pending=""
    self.wake_chunks=0
    self.wake_frames=0
    self.wake_empty_ticks=0
    self.wake_level=0
    self.wake_level_peak=0
    self.wake_gain_shift=cfg.AUDIO.wake_gain_shift or 0
    publish_sound_level(0)
    return true
  end
  function self:poll_wake_lua()
    local chunk_bytes=self.wake_chunk_bytes
    if chunk_bytes<=0 then return self:fail("wake lua chunk missing") end
    local ok,chunk=pcall(i2s.read,0,chunk_bytes*2,0)
    if not ok then return self:fail("wake lua i2s read failed: "..tostring(chunk)) end
    if type(chunk)~="string" or #chunk==0 then
      -- I2S 被其他应用重新初始化时可能读不到数据；持续无数据则重建自身 I2S 自愈。
      self.wake_empty_ticks=(self.wake_empty_ticks or 0)+1
      if self.wake_empty_ticks>=75 then
        self.wake_empty_ticks=0
        local reok,rerr=self:start_wake_lua()
        if not reok then return self:fail(rerr or "wake lua i2s restart failed") end
      end
      return
    end
    self.wake_empty_ticks=0
    local pending=self.wake_raw_pending..chunk
    while #pending>=chunk_bytes do
      local raw=pending:sub(1,chunk_bytes)
      pending=pending:sub(chunk_bytes+1)
      local maxr=raw_peak_rms(raw)
      local fok,fed=pcall(self.wake.feed_i2s,raw,"b23",self.wake_gain_shift)
      if not fok then return self:fail("wake lua feed failed: "..tostring(fed)) end
      if type(fed)~="table" then return self:fail("wake lua feed error") end
      self.wake_chunks=(self.wake_chunks or 0)+1
      self.wake_frames=(self.wake_frames or 0)+(tonumber(fed.frames) or 0)
      if fed.detected or (tonumber(fed.detections) or 0)>0 then
        self.detect_count=self.detect_count+math.max(1,tonumber(fed.detections) or 0)
        if self.on_wake then self.on_wake(cfg.WAKE_WORD) end
      end
      local held=(self.wake_level_peak or 0)*0.90
      if maxr>held then held=maxr end
      self.wake_level_peak=math.floor(held+0.5)
      publish_sound_level(self.wake_level_peak)
    end
    self.wake_raw_pending=pending
    self.wake_level=self.wake_level_peak or 0
  end
  function self:set_wake_backend(kind)
    if kind~="lua" and kind~="native" then return false,"invalid wake backend" end
    if self.wake_backend==kind then return true end
    self.wake_backend=kind
    if self.mode=="wake" and self.wake_ready and self.last_error=="" then
      self:stop_i2s()
      return self:set_mode("wake")
    end
    return true
  end
  local function poll()
    local serial=generation;ticks=ticks+1
    if self.mode=="wake" then
      if self.wake_lua_active then self:poll_wake_lua();return end
      local status,err=call(self.wake.capture_read)
      if type(status)~="table" then return self:fail(err or "wake read failed") end
      self.wake_frames=status.frames or self.wake_frames
      if status.ok==false or status.running==false then return self:fail(status.error or "wake worker stopped") end
      if status.detected or (status.detections or 0)>0 then
        self.detect_count=self.detect_count+math.max(1,status.detections or 0)
        if self.on_wake then self.on_wake(cfg.WAKE_WORD) end
      end
    elseif self.mode=="listen" then
      if ticks%5==0 then
        local status,err=call(self.voice.info)
        if type(status)~="table" or not status.capture_running then
          return self:fail(type(status)=="table" and status.last_error~="" and status.last_error or err or "capture worker stopped")
        end
        self.last_native_status=status
      end
      if self.upload_native then
        local count,err=self.upload_native()
        if not count then return self:fail(err) end
        self.send_frames=self.send_frames+count
        return
      end
      for _=1,6 do
        local packet,err=call(self.voice.capture_read)
        if err then return self:fail(err) end
        if type(packet)~="string" or #packet==0 then break end
        if self.on_send then
          local ok,why=self.on_send(packet)
          if not ok then return self:fail(why or "microphone upload failed") end
        end
        self.send_frames=self.send_frames+1
        if generation~=serial then return end
      end
    elseif self.mode=="speak" then
      local status,err=call(self.voice.playback_status)
      if type(status)~="table" then return self:fail(err or "playback status failed") end
      self.last_native_status=status
      if status.error and status.error~="" then return self:fail(status.error) end
      if not status.running and not status.drained then return self:fail("playback worker stopped") end
      local ok,why=self.playback_queue:drain()
      if not ok then return self:fail(why) end
      if self.playback_finishing and not self.finish_sent and self.playback_queue:count()==0 then
        local finished,why=call(self.voice.playback_finish)
        if not finished then return self:fail(why) end
        self.finish_sent=true
      end
    end
  end
  function self:set_mode(mode)
    if mode==self.mode then publish_audio_mode(mode); return true end
    self:stop_i2s()
    if mode=="off" then publish_audio_mode("off"); return true end
    if self.last_error~="" then return false end
    local ok,err
    if mode=="wake" then
      if not self:start_wake_model() then return false end
      if self.wake_backend=="lua" then
        local lok,lerr=self:start_wake_lua()
        if lok then
          ok,err=true,nil
        else
          self.wake_lua_active=false
          ok,err=call(self.wake.capture_start,{
            bits=32,i2s_id=cfg.AUDIO.i2s_id,bclk_pin=41,ws_pin=45,din_pin=42,
            buffer_count=4,buffer_len=128,pack="b23",gain_shift=cfg.AUDIO.wake_gain_shift or 0,
            task_stack=8192,priority=2,core=0,read_timeout_ms=100})
        end
      else
        ok,err=call(self.wake.capture_start,{
          bits=32,i2s_id=cfg.AUDIO.i2s_id,bclk_pin=41,ws_pin=45,din_pin=42,
          buffer_count=4,buffer_len=128,pack="b23",gain_shift=cfg.AUDIO.wake_gain_shift or 0,
          task_stack=8192,priority=2,core=0,read_timeout_ms=100})
      end
      self.wake_capture_active=ok==true
    elseif mode=="listen" then
      if not self:start_codecs() then return false end
      ok,err=call(self.voice.capture_start,{
        rate=cfg.AUDIO.rate,bits=32,i2s_id=cfg.AUDIO.i2s_id,bclk_pin=41,ws_pin=45,din_pin=42,
        buffer_count=4,buffer_len=128,pack="b23",gain_shift=cfg.AUDIO.tx_gain_shift or 0,
        queue_depth=6,task_stack=32768,priority=2,core=0,read_timeout_ms=100})
      self.capture_active=ok==true
    elseif mode=="speak" then
      if not self:start_codecs() then return false end
      call(self.voice.set_volume,cfg.AUDIO.volume or 0)
      ok,err=call(self.voice.playback_start)
      self.playback_active=ok==true
      self.playback_queue=dofile(cfg.APP_DIR.."/playback_queue.lua").new(
        function(packet)return self.voice.playback_write(packet)end,256,256*1024)
    else return self:fail("invalid audio mode") end
    if not ok then return self:fail(err or ("cannot start "..mode)) end
    self.mode=mode;ticks=0;publish_audio_mode(mode);timer=tmr.create()
    local interval=40
    if mode=="wake" then interval=self.wake_lua_active and 20 or 60 end
    timer:alarm(interval,tmr.ALARM_AUTO,function()
      local ok,err=pcall(poll);if not ok then self:fail(err) end
    end)
    return true
  end
  function self:set_volume(value)
    cfg.AUDIO.volume=math.max(0,math.min(100,tonumber(value) or 0))
    if self.voice then call(self.voice.set_volume,cfg.AUDIO.volume) end
  end
  function self:finish_playback() self.playback_finishing=true end
  function self:playback_pending()
    if not self.playback_active then return false end
    if self.playback_queue:count()>0 or not self.finish_sent then return true end
    local status,err=call(self.voice.playback_status)
    if type(status)~="table" then self:fail(err);return true end
    self.last_native_status=status
    if status.error and status.error~="" then self:fail(status.error);return true end
    return not status.drained
  end
  function self:play_opus(packet)
    if self.mode~="speak" then return self:fail("packet outside playback phase") end
    local ok,err=self.playback_queue:push(packet)
    if not ok then return self:fail(err) end
    self.play_count=self.play_count+1;return true
  end
  function self:stop()
    self:stop_i2s()
    publish_audio_mode("off")
    if self.wake then call(self.wake.stop) end
    if self.voice then call(self.voice.stop) end
    self.wake_ready,self.voice_ready=false,false
  end
  return self
end
return M
