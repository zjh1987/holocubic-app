# WiFi 配网 · WiFi Setting Guide（HoloCubic 修改版）

基于官方社区应用 `clocteck/holocubic-apps` 中的 `wifi_guide` 2.3.1 修改，适配 HoloCubic（ESP32-S3、320 × 240、固件 1.221 已验证）。

- 版本：v2.4.0
- 入口：`package/main.lua`
- 保留原有三种配网方式：安卓蓝牙、设备热点（192.168.18.1）、电脑 USB 串口。

## 本次新增：历史 WiFi 自动重连

- 连接成功过的 WiFi（SSID + 密码）保存到设备 `/sd/apps/wifi_guide/wifi_history.json`，最多 20 条，最近使用的排在最前。
- 任意方式配网成功后（蓝牙、USB 串口、设备热点），应用都会从固件 `wifi.sta.getconfig()` 读取当前 SSID 与密码并写入历史，无需重复设置。
- 下次开机或重新打开配网页且当前未联网时，自动扫描附近 WiFi，并在历史网络中按信号强度从高到低依次尝试连接；全部失败后回到原有等待配网页面。
- 检测到手机蓝牙 / 串口正在配网时会立即取消历史重连，避免与手动配网冲突。
- 自动连接使用历史密码写入 `wifi.sta.config(..., true)`，成功后同步更新固件当前保存网络。

## 安全提示

`wifi_history.json` 为明文保存（SD 卡可读写）。请妥善保管 SD 卡；删除该文件即可清空历史记录。应用不会在屏幕、串口、蓝牙或网页响应中回显密码。

## 安装

将 `package/` 下除 `README.md` 外的全部内容复制到 `/sd/apps/wifi_guide/`，重启设备或在 DevTools 中重新扫描应用列表。首次运行且已联网时会自动把当前网络记入历史。

```text
/sd/apps/wifi_guide/
├── app.info
├── main.lua
├── ble_setup.lua
├── main.png
├── info.html
├── main.html / success.html / preview.html / *-en.html
├── assets/
└── font/
```

## 目录结构

```text
wifi_guide/
├── package/          # 设备运行包
└── README.md         # 本说明
```

## 来源与许可

原始 `wifi_guide` 应用来自 [clocteck/holocubic-apps](https://github.com/clocteck/holocubic-apps)，本次修改仅新增历史 WiFi 自动连接逻辑与版本说明，沿用原仓库的许可与署名。
