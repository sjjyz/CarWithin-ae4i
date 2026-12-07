# AE4i Pro+ 实车调试纪要（2026-12-07，v1.5.23 → v1.5.27）

> 记录人：WorkBuddy 协助整理；依据当日 5 轮实车测试的诊断日志与抓包（12:42–13:53）。
> 结论适用于 AE4i Pro+（6.2 寸屏，2048×968 H.264 @30FPS，固件 CFDL29-F200）。

## 一、首投失败：仪表只认「全新 10922 连接的第一发通知」

### 现象
投屏启动时仪表常尚未进入导航/投屏模式。App 在 t=0 经 10922 发出 0x20590
开始投屏通知（control=1）后被仪表忽略，10711/10710 媒体端口永不回连，
会话挂死直到用户手动停止。

### 关键实测数据（1.5.26 复测，13:50–13:53）
| 尝试方式 | 成功率 |
|---|---|
| 同一 10922 连接上周期重发开始通知（3s×10） | **0/28** |
| 全新连接上的第一发通知 | 当秒回连（1:52:02、1:53:54） |
| 整会话重建（发停止通知 → 全新启动）后的新会话 | 2/2 立即成功 |

### 有效方案（1.5.27 起生效，实车验证一次重建即成功）
重试 = 重建仪表会话：发 0x20590 停止通知 → stop() → 2 秒后全新启动。
- 每次用户发起的投屏（手动/BLE/一键启动）预算清零
- 最多 3 次，间隔 4s/8s/12s 递增（给仪表预热时间）
- 预算用尽在日志与状态栏明确提示
- 实现见 `ReceiverViewController.scheduleZeehoStaleSessionRebuild()`

### 无效方案（不要重试）
- 同一连接上重发 0x20590 开始通知——仪表状态机不理会
- 以「收到 CarPlay 首帧」取消重建——首帧只证明 iPhone→App 这条腿，
  仪表腿死了照样取消，会拆掉唯一的自救机制（1.5.25 的教训）

## 二、BMS 卡片消失：暂态编码错误被当成致命错误

### 根因
1. 旧栈（`Zeeho62Legacy`）与新栈（`ZeehoOutput`）对任何 H.264 编码错误都走
   `disableBMSCardForStability` 保护性隐藏。而 **-12903（VideoToolbox 会话失效）**
   在前后台切换、画中画切换时是暂态错误（重建编码器+关键帧即恢复）。
2. **Swift 枚举错误的 OSStatus 在关联值里**，`(error as NSError).code` 永远
   匹配不到 -12903——这是 1.5.25 修复无效的直接原因。必须用枚举
   pattern match（见 `H264EncoderError.isSessionInvalidation`）。
3. 系统内存警告（App 仅 55–76MB、可用 2.5GB 时也会触发）同样永久隐藏卡片。

### 有效方案（1.5.25 提出、1.5.26 修复判断、实车验证稳定）
- -12903 归为暂态：重建编码器 + 请求关键帧，保留 BMS 卡片；连续 3 次失败才降级
- 内存警告：卡片隐藏 15 秒后自动恢复

## 三、音频中断不拆会话（1.5.24）

来电/Siri 抢占音频 → -12911/-12912 出现在暂态窗口 → 若按致命错误拆整个
CarPlay 会话，会把仪表 10922 会话带崩（实测 30 秒黑屏）。
修复：`BackgroundKeepAlive` 中断恢复窗口（中断进行中 + 结束后 10 秒）内
不重建 CarPlay 源，等中断结束后再重建；首帧恢复改为 0.8/2.7/5.5s 三次关键帧请求。

## 四、抓包里的「Android 客户端」就是 CarWithin 自己

抓包中 10930 上出现的 `com.hanlinzhou.SameDeviceCarPlayPoC`、phoneType=Android
周期探测，**不是**外部安卓设备，而是 CarWithin 自己：
- `com.hanlinzhou.SameDeviceCarPlayPoC` 就是本 App 的 Bundle Identifier
  （源自骑投 QITOU/官安 PoC 代码底子）
- `PxcAutoStartProbe.verify`（自动解锁 10930）与 `PxcConnection.probe`
  按官安协议写死 `"phoneType": "Android"`——该握手以 Android 身份反向验证，
  **不要改**，改了自动解锁会失效
- 主投屏路径（`TailingConnection`/`Zeeho62Legacy`）正确发送 `"phoneType": "iOS"`

对外网络面（无远程代码执行、无第三方遥测 SDK）：
- 极核官方云 `tapi/h5.zeehoev.com`：账号/车辆/BMS 数据（官方 App 同源）
- 可选 DuckDNS 动态域名（用户自配的远程访问功能）
- App 更新检查（GitHub Releases）
- 其余全部流量仅限本机/局域网（AirPlay）与 BLE

## 五、构建环境备忘

- **出包用 `macos-15-intel` runner**：macos-26 镜像的 Xcode 26.1.1 actool
  报 `No simulator runtime version ... available to use with iphonesimulator SDK`，
  属镜像问题非代码问题。
- workflow 支持 push 触发（更新 `.github/build-trigger` 文件）与
  workflow_dispatch（可选 runner）。
- 每次 release 前先 bump `App/Info.plist` 版本号再触发构建，保证 commit ↔ artifact 一一对应。

## 六、版本演进一览

| 版本 | 提交 | 内容 | 实车结果 |
|---|---|---|---|
| 1.5.23 | 129f655 | 基线 | 10:58 音频中断连锁崩溃 |
| 1.5.24 | fbe2b68 | 音频中断不拆会话、首帧三次关键帧 | BMS 卡片在切换中消失 |
| 1.5.25 | d61e705 | （NSError.code 误判 + 取消条件错误） | 首投挂死 30s+ |
| 1.5.26 | cdf34e1 | -12903 枚举判断（BMS 稳定）；同连接重发（无效） | BMS 稳定，首投更差 |
| 1.5.27 | b34e82d | 删重发；重建式重试 3 次（4/8/12s） | ✅ 首投一次重建成功，BMS 稳定 |
