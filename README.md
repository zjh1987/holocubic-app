# HoloCubic Apps

HoloCubic 小电视应用合集，使用 Lua + LVGL 开发，遵循 [clocteck/holocubic-apps](https://github.com/clocteck/holocubic-apps) 的应用与 Host ABI 规范。

当前仓库包含：

| 应用 | 目录 | 版本 | 说明 |
| --- | --- | --- | --- |
| 一键关机 / Power Off | [`power_off/`](power_off/) | v1.0.1 | 短按 HOME 关闭指示灯并进入 ESP32-S3 深睡，屏幕与指示灯熄灭后可安全拔掉 USB-C 电源线 |
| 会议记忆 / Meeting Memory | [`meeting_memory/`](meeting_memory/) | v1.1.1 | 参考会议记忆 Windows 客户端的 HoloCubic 录音端：登录、项目/模板、16 kHz WAV 录音、流式上传、状态跟踪、待上传重试、崩溃恢复、BLE 外置拾音器管理、声纹登记、敲击手势（双击/三击，后台开关与标定）与 Web 配置页 |
| WiFi 配网 / WiFi Setting Guide | [`wifi_guide/`](wifi_guide/) | v2.4.0 | 基于官方社区 2.3.1 修改：保留蓝牙/热点/USB 三种配网方式，新增历史 WiFi 记录与按信号强度自动重连（最多 20 条） |
| 小智服务 / XiaoZhi Service | [`xiaozhi-service/`](xiaozhi-service/) | v1.4.1 | 上游社区常驻后台服务（作者 wzh，本地增强麦克风协调）：小智语音助手在其他应用前台时也可通过唤醒词唤醒，悬浮 UI 对话，与前台小智应用共享配置并经 IPC 协作 |
| 赛博鱼缸 / Cyber Aquarium | [`cyber_aquarium/`](cyber_aquarium/) | v1.3.30 | 上游社区桌面鱼缸应用（GPL-3.0，本地增强麦克风共享）：鱼缸前台时改用小智服务发布的实时响度做声控喂食，唤醒词与声控喂鱼可同时工作 |

## 仓库结构

每个应用占一个顶层目录，目录内保持官方应用仓库的布局：

```text
<app-id>/
├── package/          # 可直接安装到 /sd/apps/<app-id>/ 的运行包
│   ├── app.info      # 应用元数据（名称、描述、入口、图标等）
│   ├── main.lua      # Lua + LVGL 入口
│   ├── main.png      # 应用图标
│   ├── info.html     # 应用详情页
│   ├── font/         # 精简字体（如有）
│   └── modules/      # Host ABI 原生模块（如有）
├── src/              # 原生模块源码、头文件与构建脚本（如有）
└── README.md         # 应用说明
```

后续新增应用按同样结构添加即可。

## 安装应用

将应用的 `package/` 目录内容复制到设备 SD 卡的 `/sd/apps/<app-id>/`，然后重启设备或在 DevTools 中重新扫描应用列表。例如一键关机：

```text
/sd/apps/power_off/
├── app.info
├── main.lua
├── main.png
├── info.html
├── font/
│   ├── title.bin
│   ├── ui.bin
│   └── hint.bin
└── modules/
    └── cubic_power.so
```

会议记忆同样按 `package/` 内容安装到 `/sd/apps/meeting_memory/`，启动后通过浏览器访问 `http://<设备IP>/meeting_memory/` 完成服务器、账号、蓝牙拾音器与声纹等配置。也可以使用设备上的 DevTools / 文件管理服务逐个上传文件。

## 开发说明

- 应用运行环境为 HoloCubic 固件内置的 Lua 5.3 + LVGL，界面尺寸为 320 × 240。
- 应用与接口规范见官方仓库：
  - [README_LUA.md](https://github.com/clocteck/holocubic-apps/blob/main/README_LUA.md)
  - [README_LVGL.md](https://github.com/clocteck/holocubic-apps/blob/main/README_LVGL.md)
  - [README_HOST_ABI.md](https://github.com/clocteck/holocubic-apps/blob/main/README_HOST_ABI.md)
  - [README_APP_RELEASE.md](https://github.com/clocteck/holocubic-apps/blob/main/README_APP_RELEASE.md)
- 含原生模块的应用在 `src/` 中提供源码与构建脚本，构建产物输出到 `package/modules/`。

## 许可

- 本仓库中的自研 Lua/C 代码采用 [MIT License](LICENSE)。
- 字体文件由 Noto Sans SC 精简生成，遵循 SIL Open Font License 1.1，详见各应用包内的 `FONT-LICENSE.txt`。
- `xiaozhi-service/` 基于上游社区应用收录并包含本地麦克风协调增强（原作者 wzh，来源 [clocteck/holocubic-apps](https://github.com/clocteck/holocubic-apps)），版权归原作者所有；包内 `ESP-SR-LICENSE.txt` 为乐鑫 ESP-SR 组件许可。
- `cyber_aquarium/` 为上游社区应用收录并包含本地麦克风共享增强，遵循 GPL-3.0-only，详见 `cyber_aquarium/README.md` 与包内 `LICENSE`、`FONT-LICENSE.txt`、`FISH-CREDITS.txt`。
- `power_off/src/cubic_power.c` 中的深睡寄存器序列移植自 ESP-IDF v5.3.2（Apache-2.0），文件头保留来源说明。
- `meeting_memory/src/module_abi.h` 来自官方应用仓库 [clocteck/holocubic-apps](https://github.com/clocteck/holocubic-apps) 的 Host ABI 定义。
