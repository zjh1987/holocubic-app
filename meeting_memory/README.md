# 会议记忆 · Meeting Memory for HoloCubic

参考 [Meeting Memory](https://github.com/zjh1987/meeting-memory) Windows 客户端实现的 HoloCubic 录音端：登录会议记忆服务器，选择项目和纪要模板，录制 16 kHz 单声道 WAV，结束后自动流式上传并跟踪转写、纪要与归档状态。

- 版本：v1.1.1
- 适用：HoloCubic（ESP32-S3、320 × 240、固件 1.221 已验证）
- 实现：Lua + LVGL 界面、Web 配置页、Host ABI 原生流式上传模块 `mm_upload.so`

## 功能特性

- **登录与会话**：内网主服务器 + 备用外网地址，7 天会话 Cookie 记忆（不保存密码）；启动时自动恢复会话，过期后提示重新登录。
- **项目与模板**：自动拉取 `/api/projects` 与 `/api/templates`，可在 Web 配置页或小电视上切换项目，配置会议标题（留空由服务器自动命名）。
- **录音**：内置 I2S 麦克风采集为 16 kHz 单声道 WAV，支持暂停/继续；录音实时写入 SD 卡并每秒刷新，结束自动上传。
- **状态跟踪**：上传后每 3 秒轮询 `/api/meetings/{uid}/status`，显示接收、转写、生成纪要、关联归档、完成或失败原因（含后端错误码提示）。
- **可靠上传**：
  - 录音结束后进入待上传列表，上传失败保留在 SD 卡并写入最后错误，可手动重试并每 30 秒自动重试。
  - 主用地址不可用时自动切换备用地址。
  - 崩溃/断电后启动时按实际文件大小修复 WAV 头并恢复为待上传录音，自动重试上传。
  - 上传在原生模块工作任务中从 SD 卡分块流式发送 multipart 请求，不把整段录音读入内存；支持 HTTP 与自签 HTTPS（粘贴服务器证书 PEM）。
- **声纹登记**：Web 配置页填写姓名，加载服务器 `/api/speakers/passage` 朗读文本，录制样本并上传到 `/api/speakers`。设备端同步显示声纹录音状态。
- **蓝牙外置拾音器管理**：
  - 全部在 Web 后台完成：BLE 被动扫描、连接、配对/绑定、断开、忘记。
  - 保存/配对后的设备在应用启动及意外断开后自动连接；连接失败会定时重试；手动断开可暂停自动重连。
  - 小电视端不再保留蓝牙页签，只保留「录音」与「待上传」两页。
  - **限制说明**：ESP32-S3 仅支持 BLE，不支持经典蓝牙音频（A2DP/HFP），当前固件也未提供 BLE 音频采样接口。因此录音当前使用小电视内置麦克风，录音主页如实显示「录音设备：内置麦克风」；后续接入 BLE 音频协议后可直接采集外置拾音器并显示「外置拾音器」。
- **小电视交互**：
  - 录音主页显示当前录音设备标识、项目、模板、标题、上传/处理状态与最近消息。
  - 短按 `HOME`：空闲时开始录音，录音中暂停/继续。
  - 长按 `HOME`：空闲时退出应用，录音中结束并上传。
  - 左右键或保持机身左右倾斜约 **1 秒**：在「录音 / 待上传」两页间切换。
  - 上下键：录音页切换项目；待上传页选择录音条目。
  - 空闲页与录音页均会显示当前录音设备标识。
- **敲击手势（可选，默认关闭）**：
  - 在 Web 配置页「敲击手势」卡片开启；未勾选启用时，小电视屏幕不显示任何敲击提示。
  - 三击：空闲时开始录音；录音中/暂停中结束并上传；声纹录音中结束样本。
  - 双击：录音中暂停，暂停中继续。
  - 原地 `HOME`、网页按钮、倾斜翻页全部保留，敲击只是额外方式。
  - 原理：读取 `imu.raw()` 三轴加速度，计算合加速度相对静止基线的冲击脉冲计数；一个连续脉冲只算一次，识别到敲击后 800 ms 内屏蔽倾斜翻页。
  - 可调参数：阈值（g）、三击计数窗口（ms）、结算静默（ms）；支持「保存并开始敲击标定」，在 12 秒内敲 3 下，自动取最小峰值的 55% 写入阈值，并按实际节奏调整结算静默与计数窗口。
  - 限制：固件 IMU 采样约 60 ms 一次（≈16.7 Hz），轻敲或极快的连击可能漏采，建议先用标定确定实际阈值；仅在「会议记忆」处于前台时生效。
- **低闪烁优化**：界面只在状态签名变化时重建；登录状态、计时、电平条、上传/处理进度均原地增量更新。

## 安装

将 `package/` 下的全部内容复制到设备 SD 卡的 `/sd/apps/meeting_memory/`，然后在 DevTools 中重新扫描应用列表并启动 `meeting_memory`。

```text
/sd/apps/meeting_memory/
├── app.info
├── main.lua
├── config.lua
├── api.lua
├── recorder.lua
├── bluetooth.lua
├── gesture.lua
├── ui.lua
├── web.lua
├── charset.lua
├── control.html
├── main.png
├── info.html
├── FONT-LICENSE.txt
├── font/
│   ├── ui.bin
│   ├── small.bin
│   └── digits.bin
└── modules/
    └── mm_upload.so
```

启动应用后，用电脑或手机浏览器打开 `http://<设备IP>/meeting_memory/`，在 Web 配置页中填写服务器地址、账号、密码后登录。

## Web 配置与控制页

- 服务器地址、备用地址、账号密码、记住会话、自签 HTTPS 证书 PEM。
- 项目、纪要模板、会议标题。
- 录音控制：开始、暂停、继续、结束并上传；实时计时、电平、上传进度、服务器处理状态。
- 蓝牙外置拾音器管理：扫描、连接/配对、断开、忘记；已保存设备自动重连。
- 待上传录音：重试单条、删除、查看最后错误。
- 声纹登记：姓名、朗读文本、开始录制、停止、上传登记、丢弃样本。
- 敲击手势：启用开关、阈值、三击计数窗口、结算静默、保存设置与敲击标定；实时显示当前计数、阈值、合加速度/基线、噪声与最大冲击值。

密码只在登录请求中使用，不写入设备配置文件，也不会在设备界面或 Web 状态接口中回显。

## 与会议记忆服务端交互

- `POST /login`（表单 `username` / `password`）获取 `mm_session` Cookie。
- `GET /api/me`、`GET /api/projects`、`GET /api/templates`。
- `POST /api/meetings`（multipart：`file`、`title`、`project_name`、`template_key`、`recorded_at`）。
- `GET /api/meetings/{uid}/status`。
- `GET /api/speakers/passage`、`POST /api/speakers`（multipart：`name`、`samples`）。
- 自签 HTTPS：Web 配置页勾选「信任自签 HTTPS 证书」并粘贴服务器证书 PEM；接口调用和原生上传模块均使用该 CA。

## 目录结构

```text
meeting_memory/
├── package/                 # 可直接安装的运行包
│   ├── app.info / info.html / main.png
│   ├── main.lua             # 生命周期、状态机、按键/倾斜手势、上传与处理状态调度
│   ├── config.lua           # 配置读写、URL/时间工具
│   ├── api.lua              # 登录、会话、项目/模板、上传封装、状态查询
│   ├── recorder.lua         # I2S 录音、WAV 写入与修复、待上传扫描
│   ├── bluetooth.lua        # BLE 扫描/配对/保存与自动重连
│   ├── gesture.lua          # IMU 敲击手势（双击 / 三击）检测与标定
│   ├── ui.lua               # 320×240 LVGL 界面（录音 / 待上传）
│   ├── web.lua              # httpd 动态路由与 JSON 状态
│   ├── control.html         # Web 配置/控制页
│   ├── charset.lua          # 内置精简字库覆盖字符集
│   ├── font/                # Noto Sans SC 精简字体与计时数字字体
│   └── modules/mm_upload.so # Host ABI 流式 multipart 上传模块
├── src/
│   ├── mm_upload.c          # 上传模块源码
│   ├── module_abi.h         # Host ABI 定义（来自官方 clocteck/holocubic-apps）
│   └── build_upload.ps1     # 构建脚本，输出到 package/modules/mm_upload.so
└── README.md
```

## 构建原生上传模块

需要 `xtensa-esp32s3-elf-gcc.exe` 在 `PATH` 中，或已解压到 `%TEMP%\xtensa-esp32s3\`：

```powershell
powershell -ExecutionPolicy Bypass -File src/build_upload.ps1
```

脚本执行编译、隐藏非 ABI 符号、将 `.rodata*` 段改名以适配加载器、检查无未解析全局符号，并把结果复制到 `package/modules/mm_upload.so`。

## 字体与许可

- 界面字库由 Noto Sans SC 按实际用字精简生成，遵循 SIL Open Font License 1.1（见 `package/FONT-LICENSE.txt`）。
- 设备上存在 Launcher 简体中文字库时，会用它显示任意中文项目名、标题与蓝牙设备名；否则回退到内置精简字库。
- `src/module_abi.h` 来自官方应用仓库 [clocteck/holocubic-apps](https://github.com/clocteck/holocubic-apps) 的 Host ABI 定义。
- 应用代码采用仓库根目录的 MIT License。

## 已验证内容与已知限制

- 设备端实测通过：登录、会话持久化与重启恢复、项目/模板拉取、录音/暂停/继续、自动流式上传、状态轮询、待上传重试、声纹样本录制与上传、崩溃残留 WAV 修复与自动重试、两页交互与录音设备标识、1 秒倾斜切页、Web 配置页。
- 敲击手势逻辑已通过 Lua 单元测试（三击/双击/单击、余波去重、搬运过滤、基线收敛、标定、手势到动作映射、旧固件姿态角兼容）；设备端已完成 IMU 数据采集与脉冲计数验证。由于固件 IMU 采样仅约 16.7 Hz，现场轻敲实测峰值约 0.016–0.09 g，强敲约 0.35 g，不同力度差异大且偶有漏采，建议启用后先执行一次「保存并开始敲击标定」；现场敲击识别稳定性仍受该采样率限制。
- 自签 HTTPS 通过本地自签 HTTPS 服务验证了 Lua API 与原生流式上传（自定义 CA PEM）。
- BLE 扫描已实测；已保存设备的自动连接/暂停策略通过桩函数验证调度逻辑。由于现场没有真实 BLE 拾音器且固件无 BLE 音频采集接口，真实外置拾音器配对与音频采集尚未实测。
- 内置麦克风当前为唯一可用录音源；录音主页显示「录音设备：内置麦克风」。
