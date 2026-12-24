# 一键关机 · Power Off

HoloCubic 没有关机键，直接拔掉 USB-C 电源对机器不友好。本应用让设备通过按键进入真正的 ESP32-S3 深度睡眠：关闭指示灯并断开数字域与主要电源，之后可以安全拔掉电源线。

- 版本：v1.0.2
- 适用：HoloCubic（ESP32-S3、320 × 240、固件 1.221 已验证）
- 实现：Lua + LVGL 界面 + Host ABI 原生模块 `cubic_power.so` + Web 控制页

## 使用方法

1. 打开「一键关机」，屏幕显示电源图标与「短按 HOME 键关机」，此时不会自动关机。
2. **短按 HOME**：屏幕显示「正在关机 / 请稍候，勿断电」与进度条；约 1.2 秒后关闭指示灯，并触发 ESP32-S3 深度睡眠。
3. **网页后台关机**：应用运行期间，在浏览器打开 `http://<设备IP>/`（或 `http://<设备IP>/<route_base>/`）进入一键关机控制页，点击「一键关机」按钮即可启动同一套关机流程（页面会显示关机进度；关机中无法取消）。
4. 屏幕与指示灯熄灭后，等待片刻即可拔掉 USB-C 电源线。
5. **长按 HOME**：退出应用，不关机。
6. 重新使用时，插上 USB-C 电源即可正常开机。

> 深睡配置不设置任何唤醒源，因此关机后按键、网络和屏幕都不会响应，只能通过重新上电启动。启动后 0.4 秒内会忽略 HOME，避免启动按键误触。

## 界面

- **确认界面**：黑底、橙色电源图标与「一键关机」，提示短按 HOME 关机、长按 HOME 退出。
- **关机中界面**：「正在关机」+「请稍候，勿断电」+ 进度条，进度走完后执行关机。
- **失败界面**：模块不可用或关机调用异常时显示「关机失败 / 请检查关机模块」，并恢复原指示灯颜色，长按 HOME 仍可退出。

## 实现说明

### HOME 接管

HoloCubic 固件默认会在 HOME 短按时直接退出前台应用。应用启动时调用 `app.set_home_exit(false)` 接管 HOME 手势，退出时恢复为 `true`；随后通过 `key.on(key.HOME, ...)` 区分短按关机与长按退出。

### 关机流程

1. 显示关机中界面并播放进度条约 1.2 秒，保证界面刷新完成。
2. 记录当前 RGB 指示灯颜色，再调用 `sys.setled(0, 0, 0)` 熄灭指示灯。
3. 等待 120 ms 让指示灯熄灭生效，然后调用原生模块的 `off()`。
4. `off()` 直接操作 ESP32-S3 RTC 控制器：关闭数字域、Wi-Fi、8 MHz 振荡器、晶振与 VDDSDIO 电源，且不设置唤醒源，芯片进入深度睡眠不再返回。
5. 若 `off()` 返回或抛错，应用恢复指示灯颜色并显示失败界面。

不修改屏幕亮度等持久化设置，避免影响下次开机。

### Web 控制页

应用启动时加载 `package/web.lua` 并注册当前应用的 `route_base` 路由，由固件自动把当前应用的 WebUI 挂到设备根地址 `/`：

- `GET /<route_base>/`：关机控制页（`control.html`），展示就绪/关机中/失败状态与「一键关机」按钮。
- `GET /<route_base>/api/state`：返回当前阶段、模块状态、是否可关机、设备 IP、Web URL 和一次性 CSRF token。
- `POST /<route_base>/api/poweroff`：校验 token 后调用 `APP.request_shutdown("web")`，复用与 HOME 短按相同的 `_start_shutdown()` 流程，返回 `{ok:true,accepted:true}` 后约 1.2 秒进入深睡。
- 页面每秒刷新状态；应用退出时注销所有路由，根地址恢复为启动器或其他应用的 WebUI。关机失败时按钮禁用并显示失败原因，长按 HOME 仍可退出。

### 原生模块

固件未提供关机接口，因此通过 Host ABI 动态模块实现：

- 源码：[`src/cubic_power.c`](src/cubic_power.c)，从 ESP-IDF v5.3.2 的 ESP32-S3 `rtc_sleep.c` 移植深睡寄存器序列（Apache-2.0），文件头保留来源说明。
- 所需最小头文件集位于 `src/inc/`；Host ABI 定义位于 `src/module_abi.h`。
- 模块只导出 `module_query_v1`、`module_create_v2`、`module_luaopen_v1`、`module_destroy_v1` 四个符号，`-nostdlib` 链接且无未解析符号。
- 通过易失函数指针调用 ROM 中的内部 I2C bias 写入函数，确保生成 `l32r + callx8` 远调用。
- `.rodata*` 段在链接前改名为 `.data.*`，以适配动态模块加载器。

重新编译（需要 PATH 中有 `xtensa-esp32s3-elf-gcc.exe`，或在 `%TEMP%\xtensa-esp32s3\` 下安装 ESP32-S3 工具链）：

```powershell
pwsh -File src/build.ps1
# 或 Windows PowerShell 5:
powershell -ExecutionPolicy Bypass -File src/build.ps1
```

脚本会把构建结果复制到 `package/modules/cubic_power.so`。

## 目录结构

```text
power_off/
├── package/
│   ├── app.info
│   ├── main.lua
│   ├── web.lua         # httpd 动态路由与关机 API
│   ├── control.html    # Web 控制页
│   ├── main.png
│   ├── info.html
│   ├── FONT-LICENSE.txt
│   ├── font/
│   │   ├── title.bin   # 标题 36px
│   │   ├── ui.bin      # 正文 18px
│   │   └── hint.bin    # 辅助提示 14px
│   └── modules/
│       └── cubic_power.so
├── src/
│   ├── cubic_power.c
│   ├── module_abi.h
│   ├── build.ps1
│   └── inc/            # ESP-IDF 最小头文件集
└── README.md
```

## 安装

把 `package/` 下的全部内容复制到设备 `/sd/apps/power_off/`，在 DevTools 中重新扫描应用列表，然后启动 `power_off`。资源路径按实际安装目录解析，因此目录改名后仍可使用。

## 已验证内容

- 应用在设备上成功启动并显示确认界面，中文字体渲染正常。
- 固件支持 `app.set_home_exit(false/true)`，应用可接管 HOME。
- 流程自检：短按触发后显示关机中界面，调用 `off()` 前指示灯为 `0,0,0`，失败回退能恢复原指示灯颜色。
- 使用带定时唤醒的测试模块验证了深睡寄存器序列：设备离线约 6.7 秒后由定时器唤醒并恢复在线。正式应用使用无唤醒源配置，留待真实按键触发完整关机。

## 许可

- 应用代码：MIT License（见仓库根目录 `LICENSE`）。
- 界面字体：Noto Sans SC 子集，SIL Open Font License 1.1（见 `package/FONT-LICENSE.txt`）。
- 深睡寄存器序列：移植自 ESP-IDF v5.3.2，Apache-2.0。
