# Z30Control 本地修改与交接记录（2026-12-24 · v1.0.57 / Build 58）

> **基准提交**：`913585f`（`v1.0.56` / Build `57`，GitHub Actions Run #116 已通过）。  
> **本次版本**：`1.0.57` / Build `58`（`project.yml`、`Z30Control/Info.plist` 及 23 个 `Tests/test_v*.py` 已同步更新）。  
> **兼容性**：保持 `deploymentTarget: "14.0"`，全部新增 UI/API 均兼容 iOS 14.0+（`InsetGroupedListStyle`、`ActionSheet`、`NSLock`、`Data(contentsOf:options:.mappedIfSafe)`、`CIColorMatrix`）。

---

## 一、本次修改完整清单

### 1. [Z30Control/Services/ColorGradeEngine.swift](Z30Control/Services/ColorGradeEngine.swift)
- 提取 `private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!`，替换 4 处重复强解包。
- 修复 `applyBayerDither`：先用 `CIColorMatrix` 施加 `inputBiasVector: (-128/255, -128/255, -128/255, 0)` 将图案居中至 `[-0.5/255, +0.5/255]` 再叠加，移除旧的 `+0.5` 再整体 `brightness: -0.5`，避免套 LUT 导出裁切高光。
- 优化 `cubeCache`：由超过 8 条粗暴 `removeAll()` 改为 16 条简易 LRU（`cubeCacheOrder`）。
- 新增 `rawBaseCache`：按 `(source.id, exposure, temperatureK, tint)` 缓存 `CIRAWFilter` 解码后的 `CIImage`，拖动非曝光白平衡滑杆时免重解 RAW。
- 修复 `applyCrop` 拉直（`straighten`）：旋转后自动计算内接矩形缩放系数并裁剪至原图范围，避免四周露黑边。
- `exportJPEG` 增加可选参数 `maxDimension: CGFloat? = nil, quality: CGFloat = 1.0`（保留原有默认行为兼容）。
- 新增 `GradeTemp` 临时落盘与缓存管理方法：`tempCacheDirectory`、`saveTempSource(data:id:filename:)`、`tempCacheSizeBytes()`、`clearAllCaches()`。
- 新增调色配方持久化方法：`saveLastRecipe(_:for:)`、`loadLastRecipe(for:)`（存 `UserDefaults` 键 `z30.gradeRecipes.v1`，最多记忆最近 100 张）。

### 2. [Z30Control/Views/Grade/ColorGradeView.swift](Z30Control/Views/Grade/ColorGradeView.swift)
- 新增线程安全 `RenderTokenBox`（内部 `NSLock`），移除 `scheduleRender()` 后台队列里的 `DispatchQueue.main.sync`。
- `GradePhoto` 改为原图落盘管理（`fileURL: URL?` + 写盘失败兜底 `fallbackData`），渲染/导出时通过 `makeSource()` 按需内存映射读取，显著降低多图/NEF 内存峰值。
- 导入（`addPhoto` 和 `PHPicker` 批量导入）自动恢复同文件名上次调色配方；撤销/重做/滑杆松手时自动持久化当前配方。
- 导出按钮弹出 `ActionSheet`（iOS 14 兼容）：支持「原尺寸 100%」「原尺寸 92%」「长边 2048px（社交分享）」以及多图「全部导出」。

### 3. [Z30Control/Services/WonderLanternLutUploader.swift](Z30Control/Services/WonderLanternLutUploader.swift)
- 新增 `cancelLock`、`setCancelRequested(_:)`、`isCancelRequested()`，给跨线程访问的 `cancelRequested` 增加并发保护。

### 4. [Z30Control/App/RootTabView.swift](Z30Control/App/RootTabView.swift)
- 更新顶部过时注释为 5 大核心 Tab。
- 新增 `@ObservedObject private var usbCamera = UsbCameraManager.shared`。
- 底部玻璃胶囊 TabBar 高度由 `48` 微调至 `50`，为 5 个纯图标补上 `9pt` 极简小字标签，并在「控制」图标右上角增加轻量连接状态圆点（绿=在线 / 灰=未连）。

### 5. [Z30Control/Views/Control/ControlDashboardView.swift](Z30Control/Views/Control/ControlDashboardView.swift)
- 顶部导航栏新增「设置与诊断」齿轮入口按钮，弹出 `SettingsSheetView`。
- 已连接时隐藏占满首屏的「重新检测相机」大按钮（刷新按钮保留在右上角），新增：
  - `liveExposureSummaryCard`：实时曝光参数总览卡片（模式 / 快门 / 光圈 / ISO / 白平衡）。
  - `intervalShutterCard`：倒计时/间隔连拍卡片（3s / 5s / 10s），直接调用真实的 `usbCamera.capturePhoto` 或 `connectionService.client.initiateCapture`。

### 6. [Z30Control/Views/Gallery/CameraGalleryView.swift](Z30Control/Views/Gallery/CameraGalleryView.swift)
- 默认视图改为网格视图（`isGridView = true`）。

### 7. [Z30Control/Views/Settings/SettingsSheetView.swift](Z30Control/Views/Settings/SettingsSheetView.swift)（新增）
- 统一设置与诊断弹窗（iOS 14+ 兼容）：连接状态、机型、USB 硬件会话、iOS 权限设置跳转、调色临时缓存统计与一键清理、一键复制诊断报告、版本与相册索引数。

### 8. 版本与测试同步
- `project.yml`、`Z30Control/Info.plist` 及 23 个 `Tests/test_v*.py` 同步更新至 `1.0.57` / Build `58`。
- `README.md` 顶部补充 `v1.0.57` 更新说明。

---

## 二、后续建议（未在本次实施）
1. **手机相机内置拍立得模式（调用 LUT）**：详见对话中提出的 `AVCaptureSession` + `Metal / CoreImage` 实时套 LUT 取景方案。
2. **超大单文件拆分**：`MediaSyncService.swift`、`ColorGradeView.swift`、`LiveViewMonitorView.swift`、`LutCenterView.swift`、`UsbCameraManager.swift`、`ColorGradeEngine.swift`。
3. **版本号单一来源**：将 23 个测试文件里的硬编码版本号改为动态读取 `project.yml`。
4. **真机自动化/单元测试**：补充针对 `PtpIpPacket`、`NP3`、`CubeToYf4`、`ColorGradeEngine` 的真实 Swift 逻辑测试。
