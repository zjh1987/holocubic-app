# 小智服务 · XiaoZhi Service

HoloCubic 小智语音助手的**系统常驻后台服务**：应用启动后常驻运行，在其他前台应用下也能通过唤醒词「你好小智」/「Hi ESP」唤醒并进行语音对话；唤醒时以悬浮 UI（窗口/字幕/聊天气泡/角色助手等）显示在屏幕上层。

- 版本：v1.4.1（上游社区应用 + 本地麦克风协调增强）
- 原作者：wzh
- 来源：[clocteck/holocubic-apps](https://github.com/clocteck/holocubic-apps) 中的 `xiaozhi-service` 社区包
- 适用：HoloCubic（ESP32-S3、320 × 240、固件 1.221 已验证；入口要求固件 ≥ 1.102）
- 说明：在 1.4.1 上游包基础上仅增加了共享 RAM 麦克风占用标记与诊断字段，其余代码保持上游原样。

## 功能与权限

- 声明 `kind = service`、`autostart_service = true`，被应用管理器视为常驻服务；退出或被停止后约 2 秒会自动重新拉起。
- 使用固件 `service_ui` 绘制悬浮 Canvas，在前台应用之上显示小智界面；不依赖前台 `xiaozhi` 应用即可工作。
- 与前台 `xiaozhi` 应用共用配置 `/sd/data/xiaozhi/config.json` 和身份信息；同时安装时由服务独占语音/麦克风资源，前台应用通过 IPC 只提供界面，不会重复加载唤醒模型或建立第二条连接。
- 设置页默认由服务的 WebUI 提供：启动服务后打开 `/xiaozhi-service/`（实际路由以 `/api/system/services` 返回的 `route_base` 为准，如 `/xiaozhi-service-5/`）。
- 与麦克风/音频独占类应用（视频播放、音乐等）冲突时可通过 `deny_apps` 配置跳过唤醒；默认拒绝列表见 `package/service.example.json`。

## 安装

将 `package/` 下的全部内容复制到设备 `/sd/apps/xiaozhi-service/`，然后在 DevTools 中重新扫描应用列表。服务会被自动拉起，也可以手动启动：

```text
POST http://<设备IP>/api/system/services/start?id=xiaozhi-service
```

确认运行状态：

```text
GET http://<设备IP>/api/system/services
```

当前设备（192.168.110.58）已按此方式部署并验证：服务常驻运行，前台打开小智应用可正常通过 IPC 复用服务。

## 配置说明

- 设备实际配置位于 `/sd/data/xiaozhi/config.json`，**不要**把本地配置模板直接覆盖到设备。
- 首次启动会优先迁移已有的服务/前台连接配置；旧文件保留，并以 `config.json.bak` 备份。
- `package/config.example.json`、`package/service.example.json` 仅作字段示例；实际使用时可省略 `service.json`，服务会使用默认的悬浮窗口配置。
- 唤醒模型随包自带 `wn9s_nihaoxiaozhi`（你好小智）与 `wn9s_hiesp`（Hi ESP），但运行时仍会读取 `/sd/apps/xiaozhi/wake/` 下的模型路径，建议保留已安装的 `xiaozhi` 应用目录。

## 麦克风协调（本地增强）

- 为使常驻服务在其他应用前台时也能持续监听唤醒词，服务在共享 RAM 中发布 `xiaozhi.audio.mode`（`wake` / `listen` / `speak` / `off`），并在 `wake` 模式下发布 `xiaozhi.audio.level`（唤醒采集的实时峰值响度，按 16 kHz 下 128 采样窗口计算并短时保持）。
- 当赛博鱼缸（`CyberAquarium`）在前台时，服务自动把唤醒采集切换为 Lua I2S + `wake.feed_i2s` 通道：同一路唤醒音频既送入 WakeNet，又把响度发布到 `xiaozhi.audio.level`。赛博鱼缸直接使用该响度做声控喂食，不再抢占 I2S，因此**唤醒词与声控喂食可以同时工作**；离开鱼缸后自动切回原生采集任务。
- 其他可选使用麦克风的前台应用也可按同样方式读取 `xiaozhi.audio.level`；纯音频独占类应用（音乐、视频、频谱等）仍通过 `deny_apps` 在打开时暂停小智音频，这是单 I2S 半双工硬件限制。
- 前台应用应同时通过 `app.services()` 确认 `xiaozhi-service` 仍在运行，避免服务被停止后 RAM 标记残留导致误判。
- `/api/state` 的 `audio_diagnostics.wake` 会返回 `mode`、`wake_backend`、`wake_lua`、`wake_chunk_samples`、`wake_capture_active`、`wake_frames`、`wake_chunks`、`wake_level_peak`、`detect_count` 等诊断字段，便于确认唤醒采集与响度发布是否正常。

## 悬浮界面（角色助手）与前台小智应用

- `ui/assistant.lua` 使用与前台小智应用一致的圆形表情头像（`package/ui/avatar/*.rgb565`，由小智应用圆形表情资源转换），按状态/情绪切换 neutral、thinking、happy 等头像；文字以纯文字加 1px 阴影绘制，不再绘制底框或聊天气泡。
- 当前台应用为 `xiaozhi`（包括从唤醒直接打开小智 App）时，服务自动抑制悬浮界面并释放画布；返回其他应用后恢复悬浮显示。

## 目录结构

```text
xiaozhi-service/
├── package/          # 可直接安装到 /sd/apps/xiaozhi-service/ 的上游运行包
│   ├── app.info      # kind = service, autostart_service = true
│   ├── main.lua      # 服务入口
│   ├── xzvoice.so    # 语音/唤醒相关原生模块
│   ├── xzwk.so       # 唤醒词原生模块
│   ├── runtime.lua / audio.lua / protocol.lua / ui/ ...
│   ├── wake/         # wn9s_nihaoxiaozhi / wn9s_hiesp 模型
│   └── assets/       # 字体
└── README.md
```

## 许可与署名

本目录基于上游社区应用收录并做了麦克风协调增强，版权归原作者 wzh 及上游项目所有；包内 `package/ESP-SR-LICENSE.txt` 为乐鑫 ESP-SR 组件许可。若上游仓库另有整体许可声明，以其为准。
