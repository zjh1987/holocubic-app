-- HoloCubic 320x240 LVGL 界面：录音 / 蓝牙 / 待上传。
local UI = {}

local COLORS = {
  bg = 0x05070B,
  panel = 0x0B1220,
  card = 0x0F1A2B,
  selected = 0x102F55,
  line = 0x17304E,
  blue = 0x2F8CFF,
  blue_soft = 0x8FC2FF,
  text = 0xF2F6FC,
  muted = 0x9AA8BD,
  dim = 0x64748B,
  green = 0x35D07F,
  red = 0xFF5D55,
  orange = 0xFFA53D,
  yellow = 0xFFD166,
}

local MAIN = (rawget(_G, "LV_PART_MAIN") or 0) | (rawget(_G, "LV_STATE_DEFAULT") or 0)
local FLAG_SCROLLABLE = rawget(_G, "LV_OBJ_FLAG_SCROLLABLE")
local FLAG_CLICKABLE = rawget(_G, "LV_OBJ_FLAG_CLICKABLE")
local ALIGN_CENTER = rawget(_G, "LV_TEXT_ALIGN_CENTER")
local ALIGN_RIGHT = rawget(_G, "LV_TEXT_ALIGN_RIGHT")
local LONG_DOT = rawget(_G, "LV_LABEL_LONG_DOT")
local LONG_WRAP = rawget(_G, "LV_LABEL_LONG_WRAP")

local function clear_flags(obj)
  if lv_obj_clear_flag then
    if FLAG_SCROLLABLE then pcall(lv_obj_clear_flag, obj, FLAG_SCROLLABLE) end
    if FLAG_CLICKABLE then pcall(lv_obj_clear_flag, obj, FLAG_CLICKABLE) end
  end
end

local function format_time(sec)
  sec = math.max(0, math.floor(tonumber(sec) or 0))
  local h = math.floor(sec / 3600)
  local m = math.floor((sec % 3600) / 60)
  local s = sec % 60
  if h > 0 then return string.format("%02d:%02d:%02d", h, m, s) end
  return string.format("%02d:%02d", m, s)
end

local function format_duration(sec)
  sec = math.max(0, math.floor(tonumber(sec) or 0))
  local m = math.floor(sec / 60)
  local s = sec % 60
  return string.format("%d:%02d", m, s)
end

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function basename(path)
  return tostring(path or ""):match("([^/]+)$") or tostring(path or "")
end

local function kind_color(kind)
  if kind == "ok" then return COLORS.green end
  if kind == "error" then return COLORS.red end
  if kind == "warn" then return COLORS.orange end
  if kind == "info" then return COLORS.blue end
  return COLORS.muted
end

function UI.new(APP, Cfg, BleMod)
  local U = {
    app = APP,
    cfg = APP.cfg,
    dir = APP.dir,
    dirty = true,
    last_sig = "",
    header_cache = {},
    fonts = {},
    font_handles = {},
    live = {},
    ble_scroll = 1,
    pending_scroll = 1,
  }

  local function load_font(rel, fallback_size)
    if lv_font_load then
      local ok, font = pcall(lv_font_load, U.dir .. "font/" .. rel)
      if ok and type(font) == "number" and font > 0 then
        U.font_handles[#U.font_handles + 1] = font
        return font, true
      end
    end
    local builtin = rawget(_G, "LV_FONT_MONTSERRAT_" .. tostring(fallback_size))
      or rawget(_G, "LV_FONT_MONTSERRAT_14") or 14
    return builtin, false
  end

  U.fonts.ui, U.fonts.ui_ok = load_font("ui.bin", 16)
  U.fonts.small, U.fonts.small_ok = load_font("small.bin", 12)
  U.fonts.digits, U.fonts.digits_ok = load_font("digits.bin", 28)
  -- 复用 Launcher 的中文字库显示任意中文项目名/标题/蓝牙名；不存在时退回内置精简字库。
  U.fonts.full = nil
  local full_path = "/sd/apps/launcher/font/launcher_ui_zh_cn_16.bin"
  if lv_font_load and file and file.exists and file.exists(full_path) then
    local ok, font = pcall(lv_font_load, full_path)
    if ok and type(font) == "number" and font > 0 then
      U.fonts.full = font
      U.font_handles[#U.font_handles + 1] = font
    end
  end

  local supported = {}
  do
    local okc, charset = pcall(dofile, U.dir .. "charset.lua")
    if okc and type(charset) == "string" then
      for ch in charset:gmatch("[\194-\244][\128-\191]*") do
        supported[ch] = true
      end
    end
  end

  function U:supports(text)
    local s = tostring(text or "")
    for ch in s:gmatch("[\194-\244][\128-\191]*") do
      if not supported[ch] then return false end
    end
    return true
  end

  function U:font_ui()
    return self.fonts.ui
  end

  function U:font_small()
    return self.fonts.small
  end

  function U:font_for(text)
    if self:supports(text) then return self.fonts.ui end
    return self.fonts.full or self.fonts.ui
  end

  function U:small_for(text)
    if self:supports(text) then return self.fonts.small end
    return self.fonts.full or self.fonts.ui
  end

  local root = lv_scr_act()
  lv_obj_clean(root)
  U.root = root
  local function style_root()
    lv_obj_set_style_bg_color(root, COLORS.bg, MAIN)
    lv_obj_set_style_bg_opa(root, 255, MAIN)
    if lv_obj_set_style_border_width then pcall(lv_obj_set_style_border_width, root, 0, MAIN) end
    if lv_obj_set_style_pad_all then pcall(lv_obj_set_style_pad_all, root, 0, MAIN) end
    clear_flags(root)
  end
  style_root()

  local function make_box(parent, x, y, w, h, color, radius)
    local box = lv_obj_create(parent)
    if lv_obj_remove_style_all then pcall(lv_obj_remove_style_all, box) end
    lv_obj_set_pos(box, x, y)
    lv_obj_set_size(box, w, h)
    lv_obj_set_style_bg_color(box, color, MAIN)
    lv_obj_set_style_bg_opa(box, 255, MAIN)
    lv_obj_set_style_radius(box, radius or 0, MAIN)
    if lv_obj_set_style_border_width then pcall(lv_obj_set_style_border_width, box, 0, MAIN) end
    if lv_obj_set_style_pad_all then pcall(lv_obj_set_style_pad_all, box, 0, MAIN) end
    clear_flags(box)
    return box
  end
  U.make_box = make_box

  local function make_label(parent, text, font, color, x, y, w, align, long_mode)
    local label = lv_label_create(parent)
    clear_flags(label)
    if w then lv_obj_set_width(label, w) end
    lv_obj_set_pos(label, x or 0, y or 0)
    lv_obj_set_style_text_color(label, color or COLORS.text, MAIN)
    lv_obj_set_style_text_font(label, font or U.fonts.ui, MAIN)
    if align and lv_obj_set_style_text_align then
      pcall(lv_obj_set_style_text_align, label, align, MAIN)
    end
    if long_mode and lv_label_set_long_mode then
      pcall(lv_label_set_long_mode, label, long_mode)
    end
    lv_label_set_text(label, tostring(text or ""))
    return label
  end

  -- 顶部标题与状态
  make_box(root, 10, 5, 4, 16, COLORS.blue, 2)
  U.header_title = make_label(root, "会议记忆", U.fonts.ui, COLORS.text, 20, 2, 150, nil, LONG_DOT)
  U.header_status = make_label(root, "", U.fonts.small, COLORS.muted, 160, 4, 150, ALIGN_RIGHT, LONG_DOT)

  -- 顶部页签（蓝牙在 Web 后台管理，小电视只保留录音与待上传两页）
  U.tabs = {}
  U.tab_underlines = {}
  local tab_titles = { "录音", "待上传" }
  for i = 1, 2 do
    local tx = (i - 1) * 160
    U.tabs[i] = make_label(root, tab_titles[i], U.fonts.ui, COLORS.muted, tx, 27, 160, ALIGN_CENTER, LONG_DOT)
    U.tab_underlines[i] = make_box(root, tx + 64, 48, 32, 2, COLORS.blue, 1)
  end
  make_box(root, 0, 50, 320, 1, COLORS.line, 0)

  -- 内容容器
  U.body = lv_obj_create(root)
  if lv_obj_remove_style_all then pcall(lv_obj_remove_style_all, U.body) end
  lv_obj_set_pos(U.body, 0, 52)
  lv_obj_set_size(U.body, 320, 188)
  lv_obj_set_style_bg_opa(U.body, 0, MAIN)
  if lv_obj_set_style_pad_all then pcall(lv_obj_set_style_pad_all, U.body, 0, MAIN) end
  clear_flags(U.body)

  local function make_hint(text)
    local hint = make_label(U.body, text or "", U.fonts.small, COLORS.dim, 0, 169, 320, ALIGN_CENTER, LONG_DOT)
    U.hint = hint
    return hint
  end

  local function make_device_badge(y)
    local info = (U.app.audio_device and U.app:audio_device()) or { kind = "internal", label = "内置麦克风" }
    local text = "录音设备：" .. tostring(info.label or "内置麦克风")
    local w = 162
    make_box(U.body, math.floor((320 - w) / 2), y, w, 21, COLORS.selected, 10)
    make_label(U.body, text, U:small_for(text), COLORS.blue_soft, 0, y + 2, 320, ALIGN_CENTER, LONG_DOT)
  end

  local function trunc_text(text, max_bytes)
    text = tostring(text or "")
    if #text <= max_bytes then return text end
    local cut = max_bytes
    while cut > 0 do
      local b = text:byte(cut + 1)
      if not b or b < 0x80 or b >= 0xC0 then break end
      cut = cut - 1
    end
    return text:sub(1, cut) .. "…"
  end

  function U:build_recorder()
    local app = self.app
    local cfg = self.cfg
    local rec = app.rec
    local font = self:font_ui()
    local small = self:font_small()
    self.live = {}

    local voice_recording = (rec.state ~= "idle" and rec.mode == "voiceprint")
      or app.voice.state == "recording"
    if voice_recording then
      make_label(U.body, "声纹录音中", font, COLORS.orange, 0, 4, 320, ALIGN_CENTER, LONG_DOT)
      local name = trim(cfg.voiceprint_name)
      local name_text = "姓名：" .. (name ~= "" and name or "未填写")
      make_label(U.body, name_text, self:small_for(name_text), COLORS.muted, 0, 28, 320, ALIGN_CENTER, LONG_DOT)
      self.live.timer = make_label(U.body, "00:00", self.fonts.digits, COLORS.orange, 0, 46, 320, ALIGN_CENTER, LONG_DOT)
      make_box(U.body, 60, 106, 200, 5, COLORS.line, 2)
      self.live.level = make_box(U.body, 60, 106, 1, 5, COLORS.orange, 2)
      make_label(U.body, "请照网页上的朗读文本自然朗读", small, COLORS.text, 0, 118, 320, ALIGN_CENTER, LONG_DOT)
      make_label(U.body, "在网页端点“停止并上传样本”", small, COLORS.muted, 0, 136, 320, ALIGN_CENTER, LONG_DOT)
      make_hint(cfg.tap_enabled and "短按HOME或三击 停止声纹样本" or "短按 HOME 停止声纹样本")
      return
    end

    if rec.state == "recording" or rec.state == "paused" then
      local paused = rec.state == "paused"
      local color = paused and COLORS.orange or COLORS.red
      make_label(U.body, paused and "已暂停" or "录音中", font, color, 0, 2, 320, ALIGN_CENTER, LONG_DOT)
      self.live.timer = make_label(U.body, format_time(rec:elapsed()), self.fonts.digits, color, 0, 18, 320, ALIGN_CENTER, LONG_DOT)
      make_box(U.body, 60, 84, 200, 6, COLORS.line, 3)
      self.live.level = make_box(U.body, 60, 84, 1, 6, color, 3)
      local project = trim(cfg.project)
      local template = app.api:template_label()
      local line = "项目 " .. (project ~= "" and project or "未选择") .. " · " .. template
      make_label(U.body, trunc_text(line, 76), self:font_for(line), COLORS.muted, 0, 98, 310, ALIGN_CENTER, LONG_DOT)
      local strip_color = paused and COLORS.orange or COLORS.blue_soft
      local strip_text = paused and "已暂停，短按 HOME 继续" or "正在录音，结束后自动上传"
      if app.status_message ~= "" and not paused then
        strip_text = app.status_message
        strip_color = kind_color(app.status_kind)
      end
      self.live.strip = make_label(U.body, strip_text, self:small_for(strip_text), strip_color, 0, 122, 310, ALIGN_CENTER, LONG_DOT)
      make_device_badge(143)
      if cfg.tap_enabled then
        make_hint(paused and "HOME短按继续/长按结束 · 双击继续 三击结束" or "HOME短按暂停/长按结束 · 双击暂停 三击结束")
      else
        make_hint(paused and "短按HOME继续 · 长按HOME结束并上传" or "短按HOME暂停 · 长按HOME结束并上传")
      end
      return
    end

    if not app.api.logged_in then
      local font16 = font
      make_label(U.body, "尚未登录会议记忆", font16, COLORS.text, 0, 4, 320, ALIGN_CENTER, LONG_DOT)
      local url = (app.web and app.web.public_url and app.web:public_url()) or ("http://" .. tostring(app.device_ip or "") .. "/meeting_memory/")
      make_label(U.body, url, font16, COLORS.blue, 0, 30, 310, ALIGN_CENTER, LONG_DOT)
      make_label(U.body, "请在电脑或手机浏览器打开上方地址", small, COLORS.muted, 0, 58, 320, ALIGN_CENTER, LONG_DOT)
      make_label(U.body, "配置服务器、账号并登录后即可录音", small, COLORS.muted, 0, 76, 320, ALIGN_CENTER, LONG_DOT)
      local text = app.status_message ~= "" and app.status_message or "等待网页登录"
      self.live.strip = make_label(U.body, trunc_text(text, 96), self:small_for(text), kind_color(app.status_kind), 0, 110, 300, ALIGN_CENTER, LONG_DOT)
      if app.login_busy then
        self.live.strip = make_label(U.body, "正在连接服务器…", small, COLORS.blue_soft, 0, 110, 300, ALIGN_CENTER, LONG_DOT)
      end
      make_hint("倾斜1秒/左右翻页 长按HOME退出")
      return
    end

    -- 已登录且空闲
    local project = trim(cfg.project)
    local template = app.api:template_label()
    local project_line = "项目  " .. (project ~= "" and project or "未选择")
    local template_line = "模板  " .. template
    make_device_badge(0)
    make_label(U.body, trunc_text(project_line, 76), self:font_for(project_line), COLORS.text, 0, 25, 310, ALIGN_CENTER, LONG_DOT)
    make_label(U.body, trunc_text(template_line, 76), self:small_for(template_line), COLORS.muted, 0, 46, 310, ALIGN_CENTER, LONG_DOT)
    if trim(cfg.title) ~= "" then
      local title_line = "标题  " .. trim(cfg.title)
      make_label(U.body, trunc_text(title_line, 76), self:small_for(title_line), COLORS.muted, 0, 64, 310, ALIGN_CENTER, LONG_DOT)
    end
    make_box(U.body, 72, 84, 176, 32, COLORS.blue, 10)
    make_label(U.body, cfg.tap_enabled and "按 HOME 或三击开始" or "按 HOME 开始录音", self.fonts.ui, 0xFFFFFF, 0, 90, 320, ALIGN_CENTER, LONG_DOT)

    local strip_text, strip_color, strip_kind, strip_progress = nil, COLORS.muted, "text", nil
    local upload = app.upload
    local proc = app.processing
    if app.upload_active and upload then
      strip_kind = "upload"
      strip_color = COLORS.blue
      local percent = math.max(0, math.min(100, app.upload_percent or 0))
      if upload.kind == "voiceprint" then
        strip_text = "声纹上传 " .. tostring(percent) .. "%"
      else
        local item = upload.item
        local title = item and tostring((item.sidecar.title or ""):gsub("^%s+", ""):gsub("%s+$", "")) or ""
        if title == "" then title = basename(upload.path) end
        strip_text = "上传中 " .. tostring(percent) .. "% · " .. title
      end
      strip_progress = percent
    elseif proc then
      if proc.done then
        strip_text = "纪要已生成，可在网页端查看"
        strip_color = COLORS.green
      elseif proc.failed then
        strip_text = trunc_text("处理失败：" .. tostring(proc.error or "未知原因"), 90)
        strip_color = COLORS.red
      else
        strip_kind = "processing"
        strip_color = COLORS.blue_soft
        strip_text = "服务器处理中：" .. tostring(proc.label or "") .. " " .. tostring(math.floor(tonumber(proc.progress) or 0)) .. "%"
        strip_progress = tonumber(proc.progress) or 0
      end
    elseif app.voice.state == "ready" then
      strip_text = string.format("声纹样本已就绪 %.1fs · 请在网页上传", tonumber(app.voice.duration) or 0)
      strip_color = COLORS.orange
    elseif app.status_message ~= "" then
      strip_text = trunc_text(app.status_message, 90)
      strip_color = kind_color(app.status_kind)
    elseif #(app.pending or {}) > 0 then
      strip_text = "待上传录音 " .. tostring(#app.pending) .. " 条，可在网页或待上传页重试"
      strip_color = COLORS.orange
    else
      strip_text = "准备就绪"
      strip_color = COLORS.green
    end
    self.live.strip = make_label(U.body, strip_text or "", self:small_for(strip_text or ""), strip_color, 0, 126, 304, ALIGN_CENTER, LONG_DOT)
    self.live.strip_kind = strip_kind
    if strip_progress then
      make_box(U.body, 60, 146, 200, 4, COLORS.line, 2)
      self.live.strip_fill = make_box(U.body, 60, 146, math.max(1, math.floor(200 * strip_progress / 100 + 0.5)), 4, strip_color, 2)
    end
    if app.api.projects and #app.api.projects > 0 then
      make_hint("倾斜1秒/左右翻页 上下切换项目 长按HOME退出")
    else
      make_hint("倾斜1秒/左右翻页 长按HOME退出")
    end
  end

  function U:build_pending()
    local app = self.app
    local font = self:font_ui()
    local small = self:font_small()
    self.live = {}
    local items = app.pending or {}
    if #items == 0 then
      make_label(U.body, "暂无待上传录音", font, COLORS.muted, 0, 60, 320, ALIGN_CENTER, LONG_DOT)
      make_hint("倾斜1秒/左右翻页 长按HOME退出")
      return
    end
    make_label(U.body, "待上传录音 " .. tostring(#items) .. " 条", small, COLORS.muted, 0, 0, 310, ALIGN_CENTER, LONG_DOT)
    local upload = app.upload
    if app.upload_active and upload and upload.kind == "meeting" then
      local percent = math.max(0, math.min(100, app.upload_percent or 0))
      self.live.strip = make_label(U.body, "正在上传 " .. tostring(percent) .. "%", small, COLORS.blue, 0, 20, 310, ALIGN_CENTER, LONG_DOT)
      make_box(U.body, 60, 38, 200, 4, COLORS.line, 2)
      self.live.strip_fill = make_box(U.body, 60, 38, math.max(1, math.floor(200 * percent / 100 + 0.5)), 4, COLORS.blue, 2)
      self.live.strip_kind = "upload"
    end
    local visible = 3
    local index = math.max(1, math.min(#items, app.pending_index or 1))
    local start_index = self.pending_scroll or 1
    if index < start_index then start_index = index end
    if index > start_index + visible - 1 then start_index = index - visible + 1 end
    if start_index < 1 then start_index = 1 end
    if start_index > math.max(1, #items - visible + 1) then
      start_index = math.max(1, #items - visible + 1)
    end
    self.pending_scroll = start_index
    local base_y = 56
    for row = 0, visible - 1 do
      local idx = start_index + row
      local item = items[idx]
      if item then
        local is_sel = idx == index
        local y = base_y + row * 36
        if is_sel then make_box(U.body, 8, y, 304, 33, COLORS.selected, 6) end
        local sc = item.sidecar or {}
        local title = trim(sc.title)
        if title == "" then title = item.name end
        make_label(U.body, trunc_text(title, 70), self:font_for(title), is_sel and COLORS.text or COLORS.muted, 16, y + 1, 288, nil, LONG_DOT)
        local meta = trim(sc.recorded_at)
        if meta == "" then meta = "时间未知" end
        local dur = format_duration(tonumber(sc.duration_sec) or 0)
        local sub = meta .. " · " .. dur
        local sub_color = is_sel and COLORS.blue_soft or COLORS.dim
        if trim(sc.last_error) ~= "" then
          sub = sub .. " · 上传失败"
          sub_color = COLORS.red
        end
        make_label(U.body, trunc_text(sub, 88), self:small_for(sub), sub_color, 16, y + 17, 288, nil, LONG_DOT)
      end
    end
    make_hint("上下选择 短按HOME重试上传 倾斜1秒/左右翻页")
  end

  function U:rebuild()
    lv_obj_clean(self.body)
    self.live = {}
    self.hint = nil
    self.dirty = false
    if self.app.page == 1 then
      self:build_recorder()
    else
      self:build_pending()
    end
    self:update_tabs()
    self:update_live()
    self.last_sig = self:signature()
  end

  function U:signature()
    local app = self.app
    local parts = {
      tostring(app.page),
      app.api.logged_in and "1" or "0",
      tostring(app.api.user and app.api.user.username or app.cfg.username or ""),
      app.rec.state, app.rec.mode, app.voice.state, tostring(app.voice.duration),
      app.upload_active and "1" or "0",
      app.upload and tostring(app.upload.kind) or "",
      app.processing and tostring(app.processing.uid) or "",
      app.processing and (app.processing.done and "d" or (app.processing.failed and "f" or "p")) or "",
      app.processing and tostring(app.processing.error or "") or "",
      app.status_message, app.status_kind,
      tostring(#(app.pending or {})), tostring(app.pending_index or 1),
      tostring(app.cfg.project), tostring(app.cfg.template), tostring(app.cfg.title),
      tostring(app.cfg.voiceprint_name),
      app.cfg.tap_enabled and "1" or "0",
      app.api:template_label(),
      app.login_busy and "1" or "0",
      (app.audio_device and app.audio_device().label) or "内置麦克风",
    }
    if app.page == 2 then
      local items = app.pending or {}
      for i = 1, math.min(#items, 6) do
        local sc = items[i].sidecar or {}
        parts[#parts + 1] = tostring(items[i].name) .. ":" .. tostring(sc.last_error or "") .. ":" .. tostring(sc.title or "")
      end
    end
    return table.concat(parts, "|")
  end

  function U:update_tabs()
    local page = self.app.page
    local hidden = rawget(_G, "LV_OBJ_FLAG_HIDDEN")
    for i = 1, #self.tabs do
      if self.tabs[i] then
        lv_obj_set_style_text_color(self.tabs[i], i == page and COLORS.text or COLORS.muted, MAIN)
      end
      if self.tab_underlines[i] and hidden then
        if i == page then
          if lv_obj_clear_flag then pcall(lv_obj_clear_flag, self.tab_underlines[i], hidden) end
        else
          if lv_obj_add_flag then pcall(lv_obj_add_flag, self.tab_underlines[i], hidden) end
        end
      end
    end
  end

  function U:update_header()
    local app = self.app
    local text, color = "未登录", COLORS.muted
    if app.login_busy then
      text, color = "正在连接…", COLORS.blue_soft
    elseif app.api.logged_in then
      local username = tostring(app.api.user and app.api.user.username or app.cfg.username or "已登录")
      local role = app.api.user and app.api.user.role == "admin" and "管理员" or "成员"
      text = username .. " · " .. role
      color = COLORS.green
    elseif app.api:cookie() ~= "" then
      text, color = "会话待恢复", COLORS.orange
    end
    if self.header_status then
      local font = self:small_for(text)
      local cache = self.header_cache
      if cache.text ~= text then
        lv_label_set_text(self.header_status, text)
        cache.text = text
      end
      if cache.color ~= color then
        lv_obj_set_style_text_color(self.header_status, color, MAIN)
        cache.color = color
      end
      if cache.font ~= font then
        lv_obj_set_style_text_font(self.header_status, font, MAIN)
        cache.font = font
      end
    end
  end

  function U:update_live()
    local app = self.app
    local live = self.live or {}
    local rec = app.rec
    if live.timer then
      if rec:is_active() then
        local text = format_time(rec:elapsed())
        if live.timer_text ~= text then
          lv_label_set_text(live.timer, text)
          live.timer_text = text
        end
      end
    end
    if live.level then
      local pct = 0
      if rec.state == "recording" then pct = math.max(0, math.min(1, tonumber(rec.level) or 0)) end
      local w = math.max(1, math.floor(200 * pct + 0.5))
      if live.level_w ~= w then
        lv_obj_set_width(live.level, w)
        live.level_w = w
      end
    end
    if live.strip or live.strip_fill then
      local upload = app.upload
      if app.upload_active and upload then
        local percent = math.max(0, math.min(100, app.upload_percent or 0))
        if live.strip then
          local text
          if upload.kind == "voiceprint" then
            text = "声纹上传 " .. tostring(percent) .. "%"
          else
            local item = upload.item
            local title = item and trim(item.sidecar and item.sidecar.title) or ""
            if title == "" then title = basename(upload.path) end
            text = "上传中 " .. tostring(percent) .. "% · " .. trunc_text(title, 60)
          end
          self:set_live_strip_text(text)
        end
        if live.strip_fill then
          self:set_live_strip_width(percent)
        end
      elseif live.strip_kind == "processing" and app.processing and not app.processing.done and not app.processing.failed then
        local p = app.processing
        local percent = math.max(0, math.min(100, tonumber(p.progress) or 0))
        if live.strip then
          local text = "服务器处理中：" .. tostring(p.label or "") .. " " .. tostring(math.floor(percent)) .. "%"
          self:set_live_strip_text(text)
        end
        if live.strip_fill then
          self:set_live_strip_width(percent)
        end
      end
    end
  end

  function U:set_live_strip_text(text)
    local live = self.live
    if not live or not live.strip then return end
    local font = self:small_for(text)
    if live.strip_text ~= text then
      lv_label_set_text(live.strip, text)
      live.strip_text = text
    end
    if live.strip_font ~= font then
      lv_obj_set_style_text_font(live.strip, font, MAIN)
      live.strip_font = font
    end
  end

  function U:set_live_strip_width(percent)
    local live = self.live
    if not live or not live.strip_fill then return end
    local w = math.max(1, math.floor(200 * percent / 100 + 0.5))
    if live.strip_fill_w ~= w then
      lv_obj_set_width(live.strip_fill, w)
      live.strip_fill_w = w
    end
  end

  function U:tick()
    if not self.app.running then return end
    self:update_header()
    if self.app.page == 1 or self.app.page == 2 then
      self:update_live()
    end
    local sig = self:signature()
    if sig ~= self.last_sig then
      self:rebuild()
    end
  end

  function U:mark_dirty()
    self.dirty = true
  end

  function U:housekeeping()
    -- 页面状态变化由 tick 的签名检测处理。
  end

  function U:destroy()
    if lv_obj_clean and self.root then pcall(lv_obj_clean, self.root) end
    if lv_font_free then
      for _, font in ipairs(self.font_handles or {}) do pcall(lv_font_free, font) end
    end
    self.font_handles = {}
    self.fonts = {}
    self.live = {}
  end

  return U
end

return UI
