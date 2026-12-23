# 赛博鱼缸 · Cyber Aquarium（HoloCubic 修改版）

HoloCubic 桌面虚拟鱼缸应用，支持霓虹鱼缸、Q 版鱼缸、写实鱼缸、钓鱼、投喂、声控喂食与 Web 控制页。

- 版本：v1.3.30（设备当前安装版本，完整运行包）
- 许可：GPL-3.0-only（见 `package/LICENSE`、`package/FONT-LICENSE.txt`、`package/FISH-CREDITS.txt`）
- 来源：上游社区应用 `CyberAquarium`（clocteck/holocubic-apps），本目录基于设备安装版本收录并包含下方的麦克风共享适配。

## 本地修改：与小智常驻服务共享麦克风

原版 `microphone.lua` 会在声控喂食开启时直接通过 `i2s.start(0, 8 kHz)` 占用 I2S 麦克风，与小智常驻服务的 16 kHz 唤醒采集冲突，导致鱼缸前台时无法唤醒小智。

本次修改 `package/microphone.lua`：

- 通过共享 RAM 读取小智服务发布的 `xiaozhi.audio.mode`，并调用 `app.services()` 二次确认 `xiaozhi-service` 确实在运行（避免服务被停止后残留标记导致麦克风永久让出）。
- 小智服务处于 `wake` 模式时（鱼缸前台时服务会切换为 Lua I2S + `wake.feed_i2s` 采集），鱼缸不再打开 I2S，而是读取服务发布的实时响度 `xiaozhi.audio.level`，继续使用原有声控灵敏度阈值触发 `tank:feed(now, "sound")`。因此**“你好小智”唤醒与声控喂鱼可以同时工作**，控制页麦克风状态显示“监听中”。
- 小智服务处于 `listen` / `speak`（对话中）或不可用时，鱼缸暂停声控；服务停止或关闭唤醒后，自动恢复自己打开 I2S 麦克风监听。
- 没有改动游戏逻辑、画面、配置与存档格式。

## 本地优化：帧节奏与霓虹场景渲染

- `package/main.lua` 增加画面提交节奏控制：每帧在固定时间点才调用 `lv_canvas_frame_end()` 提交画布，避免渲染耗时波动导致画面更新间隔忽长忽短；等待期间用 `sleep()` 让出 CPU。
- `package/neon.lua` 减少每帧 Lua 内存分配：霓虹水纹的 RGB565 分块缓存复用，平静时每 3 帧刷新一次（晃动/倾斜时逐帧刷新）；线条样式表与植物坐标表复用，降低垃圾回收停顿对帧节奏的影响。

## 安装

将 `package/` 下全部内容复制到设备 `/sd/apps/CyberAquarium/`（覆盖同名 `microphone.lua` 即可应用本修复）。请勿覆盖设备已有的 `settings.0.json` / `settings.1.json` 存档（这两个运行期文件未包含在仓库中）。

## 实测

- 设备 `192.168.110.58`，前台 CyberAquarium、小智后台唤醒开启：
  - 小智服务 `mode=wake, backend=lua, wake_lua=true, chunk_samples=512`，`wake_frames/wake_chunks` 稳定增长，无音频错误；
  - 鱼缸控制页 `mic=listening`，拍手成功触发喂食（`last_feed=sound`）；
  - 语音“你好小智”可正常唤醒并进入对话，对话结束后自动恢复待命唤醒与声控喂食。
