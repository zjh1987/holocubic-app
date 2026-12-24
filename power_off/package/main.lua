-- 一键关机：打开应用后短按 HOME，关闭指示灯并让 ESP32-S3 进入深睡。
-- 深睡后设备不再响应，只有重新插上 USB-C 电源才会启动；长按 HOME 可退出应用而不关机。

local APP_KEY = "APP_POWER_OFF"
local MODULE_FILE = "modules/cubic_power.so"

local ARM_DELAY_MS = 400       -- 启动后短暂防抖，避免启动按键误触发
local SHUTDOWN_DELAY_MS = 1200 -- 展示「正在关机」的时长
local PROGRESS_MS = 900        -- 进度条填满时长
local LED_SETTLE_MS = 120      -- 等指示灯熄灭生效后再进入深睡

local BAR_X, BAR_Y, BAR_W, BAR_H = 70, 178, 180, 4

local COLORS = {
  bg = 0x000000,
  orange = 0xFF8C00,
  amber = 0xFFB04A,
  text = 0xF5E9DC,
  muted = 0xB59C83,
  line = 0x3A2008,
  error = 0xFF5A4D,
  brand = 0x5A422A,
}

local MAIN = (rawget(_G, "LV_PART_MAIN") or 0) | (rawget(_G, "LV_STATE_DEFAULT") or 0)
local FLAG_SCROLLABLE = rawget(_G, "LV_OBJ_FLAG_SCROLLABLE")
local FLAG_CLICKABLE = rawget(_G, "LV_OBJ_FLAG_CLICKABLE")
local TEXT_ALIGN_CENTER = rawget(_G, "LV_TEXT_ALIGN_CENTER")

local old = rawget(_G, APP_KEY)
if old and old.stop then
  pcall(old.stop, "reload")
end

local function now_ms()
  if millis then
    local ok, value = pcall(millis)
    if ok and type(value) == "number" then
      return value
    end
  end
  if tmr and tmr.now then
    local ok, value = pcall(tmr.now)
    if ok and type(value) == "number" then
      return math.floor(value / 1000)
    end
  end
  return 0
end

-- 资源跟随实际安装目录，商店安装或手动改名目录都能加载字体与模块。
local function resolve_dir()
  if app and type(app.current) == "function" then
    local ok, current = pcall(app.current)
    if ok and type(current) == "table" and type(current.entry) == "string" then
      local dir = current.entry:match("^(.*/)[^/]+$")
      if dir then
        return dir
      end
    end
  end
  return "/sd/apps/power_off/"
end

local DIR = resolve_dir()

local APP = {
  running = true,
  phase = "ready", -- ready | going | stopping | error
  dir = DIR,
  version = "1.0.2",
  started_ms = 0,
  power = nil,
  module_error = nil,
  fonts = {},
  font_handles = {},
  timers = {},
  ui = {},
  led_saved = nil,
  led_off = false,
  shutdown_source = nil,
  web = nil,
  now = now_ms,
}
_G[APP_KEY] = APP

local TEXT_ZH = {
  title = "一键关机",
  hint = "短按 HOME 键关机",
  sub = "长按 HOME 键退出",
  going_title = "正在关机",
  going_hint = "请稍候，勿断电",
  error_title = "关机失败",
  error_hint = "请检查关机模块",
  error_sub = "长按 HOME 键退出",
  brand = "HOLOCUBIC",
}

local TEXT_EN = {
  title = "POWER OFF",
  hint = "SHORT PRESS HOME TO POWER OFF",
  sub = "LONG PRESS HOME TO EXIT",
  going_title = "POWERING OFF",
  going_hint = "PLEASE WAIT, DO NOT UNPLUG",
  error_title = "POWER OFF FAILED",
  error_hint = "CHECK THE POWER MODULE",
  error_sub = "LONG PRESS HOME TO EXIT",
  brand = "HOLOCUBIC",
}

local function builtin_font(size)
  return rawget(_G, "LV_FONT_MONTSERRAT_" .. tostring(size))
    or rawget(_G, "LV_FONT_MONTSERRAT_14")
    or 14
end

local function load_font(relative, fallback_size)
  local path = DIR .. "font/" .. relative
  if lv_font_load then
    local ok, font = pcall(lv_font_load, path)
    if ok and type(font) == "number" and font > 0 then
      APP.font_handles[#APP.font_handles + 1] = font
      return font, true
    end
  end
  return builtin_font(fallback_size), false
end

-- 字体由 Noto Sans SC 按实际用字精简生成：标题 36px、正文 18px、辅助提示 14px。
APP.fonts.title, APP.fonts.title_ok = load_font("title.bin", 28)
APP.fonts.ui, APP.fonts.ui_ok = load_font("ui.bin", 16)
APP.fonts.hint, APP.fonts.hint_ok = load_font("hint.bin", 12)
APP.fonts.cn_ok = APP.fonts.title_ok and APP.fonts.ui_ok and APP.fonts.hint_ok
local T = APP.fonts.cn_ok and TEXT_ZH or TEXT_EN

local root = lv_scr_act()
lv_obj_clean(root)

local function clear_flags(obj)
  if lv_obj_clear_flag then
    if FLAG_SCROLLABLE then pcall(lv_obj_clear_flag, obj, FLAG_SCROLLABLE) end
    if FLAG_CLICKABLE then pcall(lv_obj_clear_flag, obj, FLAG_CLICKABLE) end
  end
end

local function style_root()
  lv_obj_set_style_bg_color(root, COLORS.bg, MAIN)
  lv_obj_set_style_bg_opa(root, 255, MAIN)
  if lv_obj_set_style_border_width then pcall(lv_obj_set_style_border_width, root, 0, MAIN) end
  if lv_obj_set_style_pad_all then pcall(lv_obj_set_style_pad_all, root, 0, MAIN) end
  clear_flags(root)
end
style_root()

local function make_box(x, y, w, h, color, radius)
  local box = lv_obj_create(root)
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

local function make_label(text, font, color, y, width, align)
  local label = lv_label_create(root)
  clear_flags(label)
  lv_obj_set_width(label, width or 320)
  lv_obj_set_pos(label, 0, y)
  lv_obj_set_style_text_color(label, color, MAIN)
  lv_obj_set_style_text_font(label, font, MAIN)
  if align and lv_obj_set_style_text_align then
    pcall(lv_obj_set_style_text_align, label, align, MAIN)
  end
  lv_label_set_text(label, text)
  return label
end

local function make_title(text, color)
  local label = make_label(text, APP.fonts.title, color, 70, 320, TEXT_ALIGN_CENTER)
  if lv_obj_set_style_text_letter_space then
    pcall(lv_obj_set_style_text_letter_space, label, 2, MAIN)
  end
  return label
end

local function make_brand()
  return make_label(T.brand, builtin_font(10), COLORS.brand, 213, 320, TEXT_ALIGN_CENTER)
end

-- 用圆弧加竖条画出电源符号，避免依赖额外图片。
local function make_power_icon(top, color)
  local size = 42
  local x = math.floor((320 - size) / 2)
  local arc = lv_arc_create(root)
  clear_flags(arc)
  lv_obj_set_pos(arc, x, top)
  lv_obj_set_size(arc, size, size)
  lv_arc_set_bg_angles(arc, 300, 240)
  lv_arc_set_angles(arc, 300, 240)
  lv_obj_set_style_bg_opa(arc, 0, MAIN)
  if lv_obj_set_style_border_width then pcall(lv_obj_set_style_border_width, arc, 0, MAIN) end
  if lv_obj_set_style_pad_all then pcall(lv_obj_set_style_pad_all, arc, 0, MAIN) end
  lv_obj_set_style_arc_width(arc, 4, MAIN)
  lv_obj_set_style_arc_color(arc, color, MAIN)
  if lv_obj_set_style_arc_opa then pcall(lv_obj_set_style_arc_opa, arc, 255, MAIN) end
  local part_ind = rawget(_G, "LV_PART_INDICATOR")
  if part_ind then
    pcall(lv_obj_set_style_arc_width, arc, 0, part_ind)
    if lv_obj_set_style_arc_opa then pcall(lv_obj_set_style_arc_opa, arc, 0, part_ind) end
  end
  make_box(x + math.floor(size / 2) - 2, top - 3, 4, 22, color, 2)
  return arc
end

local function reset_screen()
  lv_obj_clean(root)
  style_root()
  APP.ui = {}
end

local function build_ready()
  reset_screen()
  make_power_icon(18, COLORS.orange)
  APP.ui.title = make_title(T.title, COLORS.orange)
  make_label(T.hint, APP.fonts.ui, COLORS.text, 131, 320, TEXT_ALIGN_CENTER)
  make_box(80, 166, 160, 2, COLORS.line, 1)
  make_label(T.sub, APP.fonts.hint, COLORS.muted, 177, 320, TEXT_ALIGN_CENTER)
  make_brand()
end

local function build_going()
  reset_screen()
  make_power_icon(18, COLORS.amber)
  APP.ui.title = make_title(T.going_title, COLORS.orange)
  make_label(T.going_hint, APP.fonts.ui, COLORS.text, 131, 320, TEXT_ALIGN_CENTER)
  make_box(BAR_X, BAR_Y, BAR_W, BAR_H, COLORS.line, 2)
  APP.ui.bar_fill = make_box(BAR_X, BAR_Y, 1, BAR_H, COLORS.orange, 2)
  make_brand()
end

local function build_error()
  reset_screen()
  make_power_icon(18, COLORS.error)
  APP.ui.title = make_title(T.error_title, COLORS.error)
  make_label(T.error_hint, APP.fonts.ui, COLORS.text, 131, 320, TEXT_ALIGN_CENTER)
  make_box(80, 166, 160, 2, COLORS.line, 1)
  make_label(T.error_sub, APP.fonts.hint, COLORS.muted, 177, 320, TEXT_ALIGN_CENTER)
  make_brand()
end

local function capture_led()
  if not (sys and type(sys.getled) == "function") then return end
  local ok, r, g, b = pcall(sys.getled)
  if ok and type(r) == "number" and type(g) == "number" and type(b) == "number" then
    APP.led_saved = { r = r, g = g, b = b }
  end
end

local function led_off()
  if not (sys and type(sys.setled) == "function") then return false end
  local ok, result, err = pcall(sys.setled, 0, 0, 0)
  if not ok or result == false then
    if print then print("[PowerOff] LED off failed:", tostring(err or result)) end
    return false
  end
  APP.led_off = true
  return true
end

local function restore_led()
  if not APP.led_off then return end
  APP.led_off = false
  if not (sys and type(sys.setled) == "function") then return end
  local color = APP.led_saved
  if color then pcall(sys.setled, color.r, color.g, color.b) end
end

local function fail_shutdown(reason)
  if not APP.running then return end
  if print then print("[PowerOff] shutdown failed:", tostring(reason)) end
  APP.module_error = tostring(reason)
  restore_led()
  APP.phase = "error"
  build_error()
end

function APP._finalize_shutdown()
  if not APP.running or (APP.phase ~= "going" and APP.phase ~= "stopping") then return end
  APP.phase = "stopping"

  capture_led()
  led_off()

  -- 等指示灯熄灭生效后，再让芯片进入深睡。
  local timer = tmr.create()
  APP.timers.off = timer
  timer:alarm(LED_SETTLE_MS, tmr.ALARM_SINGLE, function()
    if APP.timers.off == timer then APP.timers.off = nil end
    pcall(function() timer:unregister() end)
    if not APP.running then return end

    local power = APP.power
    if not power or type(power.off) ~= "function" then
      fail_shutdown("module unavailable")
      return
    end
    -- 进入深睡成功时不会返回；能走到下一行说明关机失败。
    local ok, err = pcall(power.off)
    fail_shutdown(ok and "off() returned" or tostring(err))
  end)
end

function APP._start_shutdown()
  if not APP.running or APP.phase ~= "ready" then return end
  if not APP.power or type(APP.power.off) ~= "function" then
    APP.phase = "error"
    build_error()
    return
  end

  APP.phase = "going"
  build_going()

  local elapsed = 0
  local timer = tmr.create()
  APP.timers.shutdown = timer
  timer:alarm(50, tmr.ALARM_AUTO, function()
    if not APP.running or APP.phase ~= "going" then return end
    elapsed = elapsed + 50

    local progress = elapsed / PROGRESS_MS
    if progress > 1 then progress = 1 end
    local width = math.floor(BAR_W * progress + 0.5)
    if width < 1 then width = 1 end
    if APP.ui.bar_fill then
      pcall(lv_obj_set_width, APP.ui.bar_fill, width)
    end

    if elapsed >= SHUTDOWN_DELAY_MS then
      pcall(function() timer:stop() end)
      pcall(function() timer:unregister() end)
      if APP.timers.shutdown == timer then APP.timers.shutdown = nil end
      APP._finalize_shutdown()
    end
  end)
end

function APP.request_shutdown(source)
  if not APP.running then return false, "exited" end
  if APP.phase == "going" or APP.phase == "stopping" then return true, "already" end
  if APP.phase ~= "ready" then
    return false, (APP.phase == "error" and "module_unavailable") or "busy"
  end
  if not APP.power or type(APP.power.off) ~= "function" then
    return false, "module_unavailable"
  end
  APP.shutdown_source = source or "key"
  APP._start_shutdown()
  if APP.phase ~= "going" then return false, "start_failed" end
  return true
end

function APP.stop(reason)
  if not APP.running then return end
  APP.running = false
  if APP.web then
    pcall(function() APP.web:stop() end)
    APP.web = nil
  end

  for _, timer in pairs(APP.timers) do
    pcall(function() timer:stop() end)
    pcall(function() timer:unregister() end)
  end
  APP.timers = {}

  restore_led()
  if key and key.off then pcall(key.off) end
  if app and app.set_home_exit then pcall(app.set_home_exit, true) end

  -- 先删除引用字体的控件，再释放字体句柄。
  local cleaned = false
  if lv_obj_clean and root then
    cleaned = pcall(lv_obj_clean, root)
  end
  if cleaned and lv_font_free then
    for _, font in ipairs(APP.font_handles) do pcall(lv_font_free, font) end
    APP.font_handles = {}
  end
  APP.ui = {}
  if rawget(_G, APP_KEY) == APP then
    _G[APP_KEY] = nil
  end
end
APP.shutdown = APP.stop

local function request_exit(reason)
  if not APP.running then return end
  APP.stop(reason or "exit")
  if app and app.exit then pcall(app.exit) end
end

local function bind_keys()
  -- 接管 HOME：默认固件会在 HOME 短按时直接退出应用，必须先关闭自动退出。
  if app and app.set_home_exit then pcall(app.set_home_exit, false) end
  if not (key and key.on and key.HOME) then return end
  key.on(key.HOME, function(evt_type)
    if not APP.running then return end
    if evt_type == key.SHORT then
      if APP.phase == "ready" and (now_ms() - APP.started_ms) >= ARM_DELAY_MS then
        APP.request_shutdown("home")
      end
    elseif evt_type == key.LONG_END then
      if APP.phase == "ready" or APP.phase == "error" then
        request_exit("long-home")
      end
    end
  end)
end

-- 启动：预加载关机模块，成功显示确认界面，失败显示错误界面。
APP.started_ms = now_ms()
local mod_ok, mod = pcall(require, DIR .. MODULE_FILE)
if mod_ok and type(mod) == "table" and type(mod.off) == "function" then
  APP.power = mod
  APP.phase = "ready"
  build_ready()
else
  APP.module_error = tostring(mod)
  if print then print("[PowerOff] module unavailable:", APP.module_error) end
  APP.phase = "error"
  build_error()
end
bind_keys()

-- Web 控制页：在浏览器打开设备后台页面即可点击按钮触发同一套关机流程。
local web_ok, WebMod = pcall(dofile, DIR .. "web.lua")
if web_ok and type(WebMod) == "table" and type(WebMod.new) == "function" then
  local ok, instance = pcall(WebMod.new, APP, DIR)
  if ok and instance then
    APP.web = instance
    local started, started_err = pcall(function() return APP.web:start() end)
    if not started or started_err == false then
      if print then print("[PowerOff] web server start failed:", tostring(started_err)) end
    end
  elseif print then
    print("[PowerOff] web init failed:", tostring(instance))
  end
elseif print then
  print("[PowerOff] web.lua unavailable:", tostring(WebMod))
end
