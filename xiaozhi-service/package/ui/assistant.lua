local T = dofile((rawget(_G, "XIAOZHI_UI_APP_DIR") or "/sd/apps/xiaozhi") .. "/i18n.lua").translator()
local M = {}

local W, H = 200, 100
local X, Y = 0, 140
local AVATAR_SIZE = 64
local AVATAR_X, AVATAR_Y = 8, 18
local TEXT_X, TEXT_Y, TEXT_W = 80, 12, 114
local WHITE = 0xF9FAFB
local SHADOW = 0x000000
local BUBBLE_PAGE_MS = 2200
local BUBBLE_LINE_WIDTH = 112
local BUBBLE_LINES = 4

-- 与前台小智应用字幕 UI 相同的表情/头像映射，悬浮角色助手复用同一套圆形头像。
local emotion_alias = {
  microchip_ai = "neutral",
  listening = "thinking",
  speaking = "happy",
  download = "thinking",
  link = "happy",
  triangle_exclamation = "confused",
  circle_xmark = "sad",
  cloud_slash = "sad",
}
local state_avatar = {
  starting = "thinking",
  activating = "thinking",
  connecting = "thinking",
  listening = "thinking",
  speaking = "happy",
  fatal_error = "sad",
  idle = "neutral",
}

local function clip(text, max_chars)
  text = tostring(text or ""):gsub("[%c]+", " ")
  local pos, count, last = 1, 0, 0
  while pos <= #text and count < max_chars do
    local byte = text:byte(pos)
    local width = byte < 0x80 and 1 or (byte < 0xE0 and 2 or (byte < 0xF0 and 3 or 4))
    if pos + width - 1 > #text then break end
    last = pos + width - 1
    pos = pos + width
    count = count + 1
  end
  if last >= #text then return text end
  return text:sub(1, last) .. "..."
end

local function split_bubble_pages(value)
  value = tostring(value or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  if value == "" then return { "" } end
  local pages, page, line_width, line_count = {}, {}, 0, 1
  local function finish_page()
    pages[#pages + 1] = table.concat(page)
    page, line_width, line_count = {}, 0, 1
  end
  local pos = 1
  while pos <= #value do
    local byte = value:byte(pos)
    local width = byte < 0x80 and 1 or (byte < 0xE0 and 2 or (byte < 0xF0 and 3 or 4))
    local ch = value:sub(pos, pos + width - 1)
    pos = pos + width
    if ch == "\n" then
      if line_count >= BUBBLE_LINES then finish_page()
      else page[#page + 1] = ch; line_count = line_count + 1; line_width = 0 end
    else
      local advance = byte < 0x80 and 8 or 16
      if line_width + advance > BUBBLE_LINE_WIDTH then
        if line_count >= BUBBLE_LINES then finish_page()
        else page[#page + 1] = "\n"; line_count = line_count + 1; line_width = 0 end
      end
      page[#page + 1] = ch
      line_width = line_width + advance
    end
  end
  if #page > 0 or #pages == 0 then finish_page() end
  return pages
end

function M.new(cfg)
  local self = {
    canvas = nil,
    state = "idle",
    status = T("小智待命中"),
    emotion = "neutral",
    user_text = "",
    assistant_text = "",
    notice = "",
    stopped = false,
    avatar_name = nil,
    avatars = {},
    native_font = nil,
    native_font_path = nil,
    bubble_cache_data = nil,
    render_timer = nil,
    bubble_timer = nil,
    bubble_page_timer = nil,
    bubble_pages = { "" },
    bubble_page_index = 1,
    bubble_visible = true,
  }

  local function read_binary(path)
    if file and file.getcontents then
      local ok, raw = pcall(function() return file.getcontents(path) end)
      if ok and type(raw) == "string" then return raw end
    end
    return nil
  end

  local function rect(x, y, w, h, color, radius, opa)
    if not self.canvas or not lv_canvas_draw_rect then return end
    pcall(lv_canvas_draw_rect, self.canvas, x, y, w, h, {
      bg_color = color, bg_opa = opa or 255, radius = radius or 0,
      border_width = 0,
    })
  end

  local function line(x1, y1, x2, y2, color, width)
    if lv_canvas_draw_line then
      pcall(lv_canvas_draw_line, self.canvas, x1, y1, x2, y2, color, 255, width or 2)
    end
  end

  local function arc(cx, cy, r, a1, a2, color, width)
    if lv_canvas_draw_arc then
      pcall(lv_canvas_draw_arc, self.canvas, cx, cy, r, a1, a2, color, 255, width or 2)
    end
  end

  local function avatar_file(name)
    return (cfg.SERVICE_DIR or "/sd/apps/xiaozhi-service") .. "/ui/avatar/" .. name .. ".rgb565"
  end

  local function avatar_data(name)
    if not name or name == "" then name = "neutral" end
    local data = self.avatars[name]
    if data then return data end
    data = read_binary(avatar_file(name))
    if data and #data == AVATAR_SIZE * AVATAR_SIZE * 2 then
      self.avatars[name] = data
      return data
    end
    return nil
  end

  local function avatar_name()
    local em = tostring(self.emotion or "neutral")
    local mapped = emotion_alias[em] or em
    if self.state == "idle" then return "neutral" end
    local from_state = state_avatar[self.state]
    if em == "" or em == "neutral" or em == "microchip_ai" then
      return from_state or "neutral"
    end
    if avatar_data(mapped) then return mapped end
    return from_state or "neutral"
  end

  local function draw_avatar_fallback(name)
    local x, y = AVATAR_X, AVATAR_Y
    local happy = name == "happy" or name == "laughing" or name == "loving" or name == "winking"
    local sad = name == "sad" or name == "crying" or name == "confused" or name == "angry"
    local thinking = name == "thinking" or name == "confused"
    rect(x, y, AVATAR_SIZE, AVATAR_SIZE, 0xFFCC4D, AVATAR_SIZE // 2, 255)
    rect(x + 14, y + 22, 10, 14, 0x664500, 5, 255)
    rect(x + 40, y + 22, 10, 14, 0x664500, 5, 255)
    if happy then
      arc(x + 32, y + 40, 13, 10, 170, 0x664500, 3)
    elseif sad then
      arc(x + 32, y + 52, 11, 200, 340, 0x664500, 3)
    elseif thinking then
      line(x + 25, y + 46, x + 39, y + 42, 0x664500, 3)
    else
      line(x + 26, y + 45, x + 38, y + 45, 0x664500, 3)
    end
  end

  local function draw_avatar(name)
    local data = avatar_data(name)
    if not data and name ~= "neutral" then data = avatar_data("neutral") end
    if data and lv_canvas_blit_rgb565 then
      local ok, result = pcall(lv_canvas_blit_rgb565, self.canvas, AVATAR_X, AVATAR_Y,
        AVATAR_SIZE, AVATAR_SIZE, data, { byte_order = "little" })
      if ok and result ~= false then
        self.avatar_name = name
        return
      end
    end
    self.avatar_name = name
    draw_avatar_fallback(name)
  end

  local function draw_text(x, y, w, value, font)
    if not lv_canvas_draw_text then return end
    local value = tostring(value or "")
    if value == "" then return end
    -- 纯文字显示：无底框、无气泡；用 1px 阴影保证浅色/深色背景都可读。
    pcall(lv_canvas_draw_text, self.canvas, x + 1, y + 1, w, value, {
      color = SHADOW, opa = 200, align = LV_TEXT_ALIGN_LEFT,
      font_size = 16, font_handle = font,
    })
    pcall(lv_canvas_draw_text, self.canvas, x, y, w, value, {
      color = WHITE, opa = 255, align = LV_TEXT_ALIGN_LEFT,
      font_size = 16, font_handle = font,
    })
  end

  local function render_now()
    if not self.canvas or self.stopped then return end
    if service_ui.clear then pcall(service_ui.clear, self.canvas) end
    if lv_canvas_frame_begin then pcall(lv_canvas_frame_begin, self.canvas) end
    draw_avatar(avatar_name())
    if self.bubble_visible and self.native_font then
      local reply = self.assistant_text ~= "" and self.assistant_text
        or (self.notice ~= "" and self.notice or self.status)
      if self.assistant_text ~= "" and #self.bubble_pages > 0 then
        reply = self.bubble_pages[self.bubble_page_index] or self.bubble_pages[1] or reply
      end
      draw_text(TEXT_X, TEXT_Y, TEXT_W, reply, self.native_font)
    end
    if lv_canvas_frame_end then pcall(lv_canvas_frame_end, self.canvas) end
    local visible = false
    if service_ui.is_visible then local ok,v=pcall(service_ui.is_visible,self.canvas); visible=ok and v==true end
    if not visible then pcall(service_ui.show, self.canvas) end
  end

  local function render()
    if not self.canvas or self.stopped then return end
    local visible = false
    if service_ui.is_visible then local ok,v=pcall(service_ui.is_visible,self.canvas); visible=ok and v==true end
    if not visible or not tmr or not tmr.create then render_now(); return end
    if self.render_timer then return end
    local timer = tmr.create(); self.render_timer = timer
    timer:alarm(120, tmr.ALARM_SINGLE, function(instance)
      pcall(function() instance:unregister() end)
      if self.render_timer == timer then self.render_timer = nil end
      render_now()
    end)
  end

  local function ensure_canvas()
    if self.canvas then return true end
    if not service_ui or not service_ui.acquire then return false end
    local id, err = service_ui.acquire(X, Y, W, H)
    if not id then
      print("[xiaozhi] service_ui.acquire failed", tostring(err or ""))
      return false
    end
    self.canvas = id
    pcall(service_ui.clear, self.canvas)
    return true
  end

  local function release_canvas()
    if self.render_timer then
      pcall(function() self.render_timer:unregister() end)
      self.render_timer = nil
    end
    if self.canvas then
      pcall(service_ui.hide, self.canvas)
      pcall(service_ui.release, self.canvas)
      self.canvas = nil
    end
    if self.bubble_timer then
      pcall(function() self.bubble_timer:unregister() end)
      self.bubble_timer = nil
    end
    if self.bubble_page_timer then
      pcall(function() self.bubble_page_timer:unregister() end)
      self.bubble_page_timer = nil
    end
    self.bubble_visible = false
    self.bubble_cache_data = nil
    self.avatar_name = nil
    self.avatars = {}
    if collectgarbage then pcall(collectgarbage, "collect") end
  end

  local function show()
    if ensure_canvas() then
      render()
    end
  end

  local function silent_activation()
    return self.state == "starting" or self.state == "activating"
  end

  local function show_bubble_temporarily()
    self.bubble_visible = true
    if self.bubble_timer then pcall(function() self.bubble_timer:unregister() end); self.bubble_timer = nil end
    if self.bubble_page_timer then
      pcall(function() self.bubble_page_timer:unregister() end)
      self.bubble_page_timer = nil
    end
    if tmr and tmr.create then
      local timer = tmr.create(); self.bubble_timer = timer
      local page_count = math.max(1, #self.bubble_pages)
      local visible_ms = math.max(5000, page_count * BUBBLE_PAGE_MS + 600)
      timer:alarm(visible_ms, tmr.ALARM_SINGLE, function(instance)
        pcall(function() instance:unregister() end)
        if self.bubble_timer == timer then self.bubble_timer = nil end
        self.bubble_visible = false
        render()
      end)
      if page_count > 1 then
        local page_timer = tmr.create(); self.bubble_page_timer = page_timer
        page_timer:alarm(BUBBLE_PAGE_MS, tmr.ALARM_AUTO, function(instance)
          if self.bubble_page_index >= #self.bubble_pages then
            pcall(function() instance:unregister() end)
            if self.bubble_page_timer == page_timer then self.bubble_page_timer = nil end
            return
          end
          self.bubble_page_index = self.bubble_page_index + 1
          render_now()
        end)
      end
    end
  end

  function self:set_view_mode() end
  function self:set_metrics() end
  function self:update_status_bar() end

  function self:set_status(value)
    self.status = tostring(value or "")
    if silent_activation() and not self.status:find(T("验证码"), 1, true) then return end
    show_bubble_temporarily()
    show()
  end

  function self:show_notification(value)
    self.notice = tostring(value or "")
    if silent_activation() and not self.notice:find(T("验证码"), 1, true) then return end
    show_bubble_temporarily()
    show()
  end

  function self:set_emotion(value)
    self.emotion = tostring(value or "neutral")
    if self.canvas and service_ui.is_visible(self.canvas) then render() end
  end

  function self:set_chat_message(role, content)
    content = tostring(content or "")
    if role == "user" then self.user_text = content
    elseif role == "assistant" then
      self.assistant_text = content
      self.bubble_pages = split_bubble_pages(content)
      self.bubble_page_index = 1
    else self.notice = content end
    if silent_activation() and not content:find(T("验证码"), 1, true) then return end
    show_bubble_temporarily()
    -- Chat text is latency-sensitive: commit it before the first queued TTS
    -- audio frame instead of waiting for the normal 120 ms render coalescer.
    if ensure_canvas() then render_now() end
  end

  function self:clear_chat_messages()
    self.user_text, self.assistant_text = "", ""
    self.notice = ""
    self.bubble_pages, self.bubble_page_index = { "" }, 1
    release_canvas()
  end

  function self:on_state(state)
    self.state = tostring(state or "idle")
    local labels = {
      starting = T("正在启动"), activating = T("正在连接服务"), connecting = T("正在连接"),
      listening = T("我在听"), speaking = T("小智正在回答"), fatal_error = T("启动失败"),
    }
    self.status = labels[self.state] or self.status
    if self.state == "idle" then
      release_canvas()
    elseif self.state == "starting" or self.state == "activating" then
      if self.canvas then release_canvas() end
    else
      show()
    end
  end

  function self:alert(status, message)
    self.state = "fatal_error"
    self.status = tostring(status or T("发生错误"))
    self.notice = tostring(message or "")
    show_bubble_temporarily()
    if ensure_canvas() then
      render()
      pcall(service_ui.show, self.canvas)
    end
  end

  function self:setup()
    self.stopped = false
    self.native_font_path = (cfg.SERVICE_DIR or cfg.APP_DIR or "/sd/apps/xiaozhi-service")
      .. "/assets/fonts/xiaozhi_common3500_16.bin"
    if not self.native_font and type(rawget(_G, "lv_font_load")) == "function" then
      local ok, handle = pcall(lv_font_load, self.native_font_path)
      if ok and type(handle) == "number" and handle > 0 then self.native_font = handle end
    end
  end

  function self:diagnostics()
    local visible = false
    if self.canvas and service_ui and service_ui.is_visible then
      local ok, v = pcall(service_ui.is_visible, self.canvas)
      visible = ok and v == true
    end
    return {
      lv_font_load = type(rawget(_G, "lv_font_load")),
      lv_font_free = type(rawget(_G, "lv_font_free")),
      native_font = self.native_font,
      native_font_path = self.native_font_path,
      avatar = self.avatar_name,
      canvas = self.canvas,
      visible = visible,
    }
  end

  function self:stop()
    self.stopped = true
    if self.bubble_timer then pcall(function() self.bubble_timer:unregister() end); self.bubble_timer = nil end
    release_canvas()
    if self.native_font and type(rawget(_G, "lv_font_free")) == "function" then
      pcall(lv_font_free, self.native_font)
    end
    self.native_font = nil
    self.native_font_path = nil
  end

  return self
end

return M
