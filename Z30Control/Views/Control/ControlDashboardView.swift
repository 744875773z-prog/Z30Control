//
//  ControlDashboardView.swift
//  Z30Control
//
//  控制主页面 (1:1 像素级完整对齐网页版 Clean Blue-White Studio Edition)
//

import SwiftUI

public struct ControlDashboardView: View {
    @ObservedObject var cameraState: CameraState
    @ObservedObject var connectionService = CameraConnectionService.shared
    @ObservedObject var usbCamera = UsbCameraManager.shared
    
    private var isDeviceConnected: Bool {
        connectionService.isConnected || cameraState.isConnected || usbCamera.isUsbConnected
    }
    
    @State private var isPulsing = false
    @State private var showingModelMenu = false
    @State private var showingWiredHelp = false
    // v1.0.8：连接向导入口。向导页（选 USB/Wi-Fi/相机热点、扫局域网、手动输 IP）
    // 之前在代码里存在，但全 App 没有任何按钮能打开它，用户根本找不到 Wi-Fi 选择。
    @State private var showingConnectionWizard = false
    @State private var showingSettingsSheet = false
    // v1.0.57：轻量倒计时/间隔拍摄
    @State private var intervalSeconds: Int = 5
    @State private var timerCountdown: Int = 0
    @State private var isIntervalRunning: Bool = false
    @State private var intervalShotCount: Int = 0
    @State private var shootTimer: Timer? = nil
    
    public init(cameraState: CameraState, onSwitchToLiveView: (() -> Void)? = nil) {
        self.cameraState = cameraState
    }
    
    public var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                // 1. 顶部 Navigation 栏 (对齐网页版 .nav-bar)
                navBarSection
                    .padding(.top, 8)
                
                // 2. 提示信息横条 (对齐网页版 .search-info-strip)
                searchInfoStripSection
                
                // 3. 相机设备卡片 (对齐网页版 .camera-card)
                cameraDeviceCardSection
                
                // 4. 未连接时突出核心蓝色检测大按钮；已连接时收起让位给实时状态与快捷拍摄
                if !isDeviceConnected {
                    startDetectButtonSection
                }

                // 5. 连接成功后：展示实时曝光参数总览、机身内存与电量卡片、倒计时/间隔拍摄
                if isDeviceConnected {
                    liveExposureSummaryCard
                    hardwareStorageAndBatteryCards
                        .transition(.move(edge: .top).combined(with: .opacity))
                    intervalShutterCard
                }
                
                Spacer(minLength: 110) // 预留底部导航栏
            }
            .padding(.horizontal, 18)
        }
        .background(NikonTheme.bgPure.ignoresSafeArea())
        .onAppear {
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        }
        .sheet(isPresented: $showingWiredHelp) {
            wiredGuideSheet
        }
        .sheet(isPresented: $showingConnectionWizard) {
            ConnectionWizardView()
        }
        .sheet(isPresented: $showingSettingsSheet) {
            SettingsSheetView()
        }
        .onDisappear {
            stopIntervalShooter()
        }
    }
    
    // MARK: - 1. 顶部标题栏 (.nav-bar)
    private var navBarSection: some View {
        HStack(alignment: .center) {
            Text("控制")
                .font(.system(size: 22, weight: .black))
                .foregroundColor(NikonTheme.textPrimary)
            
            Spacer()
            
            // 机型选择下拉胶囊 (.nav-model-pill)
            Button(action: {
                NikonTheme.triggerHaptic(style: .light)
                showingModelMenu = true
            }) {
                HStack(spacing: 4) {
                    Text(connectionService.selectedModel)
                        .font(.system(size: 13, weight: .bold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundColor(NikonTheme.accentBlue)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(NikonTheme.accentBlueLight)
                .cornerRadius(14)
            }
            .actionSheet(isPresented: $showingModelMenu) {
                ActionSheet(
                    title: Text("选择相机型号"),
                    buttons: ["Nikon Z 30", "Nikon Z 50", "Nikon Z fc", "Nikon Z 5", "Nikon Z 6 / Z 7", "Nikon Z 8 / Z 9"].map { model in
                        .default(Text(model)) {
                            connectionService.selectedModel = model
                            cameraState.modelName = model
                        }
                    } + [.cancel(Text("取消"))]
                )
            }
            
            // 连接方式按钮：打开连接新相机页（选 USB-C / Wi-Fi 局域网 / 相机热点）
            Button(action: {
                NikonTheme.triggerHaptic(style: .light)
                showingConnectionWizard = true
            }) {
                Image(systemName: "wifi")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(NikonTheme.accentBlue)
                    .cornerRadius(8)
                    .shadow(color: NikonTheme.accentBlue.opacity(0.3), radius: 4, x: 0, y: 2)
            }

            // 设置与诊断入口
            Button(action: {
                NikonTheme.triggerHaptic(style: .light)
                showingSettingsSheet = true
            }) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(NikonTheme.accentBlue)
                    .frame(width: 34, height: 34)
                    .background(NikonTheme.accentBlueLight)
                    .cornerRadius(8)
            }

            // 右侧刷新小方块按钮
            Button(action: {
                NikonTheme.triggerHaptic(style: .light)
                connectionService.autoDetectAndConnect()
            }) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(NikonTheme.accentBlue)
                    .cornerRadius(8)
                    .shadow(color: NikonTheme.accentBlue.opacity(0.3), radius: 4, x: 0, y: 2)
            }
        }
    }
    
    // MARK: - 2. 提示信息横条 (.search-info-strip)
    private var searchInfoStripSection: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(isDeviceConnected ? NikonTheme.readyGreen : NikonTheme.accentBlue)
                .frame(width: 8, height: 8)
                .scaleEffect(isPulsing ? 1.25 : 0.85)
                .shadow(color: (isDeviceConnected ? NikonTheme.readyGreen : NikonTheme.accentBlue).opacity(0.6), radius: 4)
            
            Text(connectionService.statusMessage.isEmpty ? "正在通过 USB 与无线通道就绪..." : connectionService.statusMessage)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(NikonTheme.textSecondary)
                .lineLimit(1)
            
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(NikonTheme.bgSubtle)
        .cornerRadius(8)
        .overlay(
            Rectangle()
                .fill(isDeviceConnected ? NikonTheme.readyGreen : NikonTheme.accentBlue)
                .frame(width: 3.5),
            alignment: .leading
        )
    }
    
    // MARK: - 3. 相机设备卡片 (.camera-card)
    private var cameraDeviceCardSection: some View {
        Button(action: {
            NikonTheme.triggerHaptic(style: .light)
            if !isDeviceConnected {
                connectionService.autoDetectAndConnect()
            }
        }) {
            HStack(spacing: 14) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 26))
                    .foregroundColor(isDeviceConnected ? NikonTheme.accentBlue : NikonTheme.textTertiary)
                
                VStack(alignment: .leading, spacing: 3) {
                    Text(isDeviceConnected ? "\(connectionService.selectedModel) (物理在线就绪)" : "\(connectionService.selectedModel) (待连接)")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(NikonTheme.textPrimary)
                    
                    Text(isDeviceConnected ? "USB-C · 物理连接握手成功" : "USB-C · 等待物理连接握手")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(NikonTheme.textSecondary)
                }
                
                Spacer()
                
                // 右侧圆圈徽标 (.cam-check-badge)
                ZStack {
                    Circle()
                        .stroke(isDeviceConnected ? NikonTheme.accentBlue : NikonTheme.borderDim, lineWidth: 2)
                        .frame(width: 24, height: 24)
                    
                    if isDeviceConnected {
                        Circle()
                            .fill(NikonTheme.accentBlue)
                            .frame(width: 24, height: 24)
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(isDeviceConnected ? Color(red: 0.97, green: 0.985, blue: 1.0) : NikonTheme.surfaceCard)
            .cornerRadius(16)
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(isDeviceConnected ? NikonTheme.accentBlue : NikonTheme.borderDim, lineWidth: 1.5)
            )
            .shadow(color: Color.black.opacity(0.03), radius: 10, x: 0, y: 3)
        }
    }
    
    // MARK: - 4. 科技蔚蓝核心检测大按钮
    private var startDetectButtonSection: some View {
        VStack(spacing: 8) {
            Button(action: {
                NikonTheme.triggerHaptic(style: .medium)
                connectionService.autoDetectAndConnect()
            }) {
                HStack(spacing: 8) {
                    if connectionService.isConnecting {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    }
                    Text(isDeviceConnected ? "重新检测相机" : "开始检测连接")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(NikonTheme.accentBlue)
                .cornerRadius(26)
                .shadow(color: NikonTheme.accentBlue.opacity(0.35), radius: 12, x: 0, y: 5)
            }
            
            // 插线排查与权限提示
            HStack(spacing: 12) {
                Button(action: {
                    showingWiredHelp = true
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "questionmark.circle")
                        Text("插线检测不到相机？机身设置")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(NikonTheme.accentBlue)
                }
                
                Text("·")
                    .foregroundColor(NikonTheme.textTertiary)
                
                Button(action: {
                    openSystemSettings()
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "gearshape")
                        Text("检查 iOS 权限")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(NikonTheme.textSecondary)
                }
            }
            .padding(.top, 4)
        }
    }
    
    // MARK: - 5A. 已连接实时曝光参数总览卡片
    private var liveExposureSummaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "dial.min.fill")
                        .foregroundColor(NikonTheme.accentBlue)
                    Text("实时参数")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(NikonTheme.textPrimary)
                }
                Spacer()
                Text(cameraState.exposureMode.rawValue)
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(NikonTheme.accentBlueLight)
                    .foregroundColor(NikonTheme.accentBlue)
                    .cornerRadius(6)
            }
            HStack(spacing: 8) {
                summaryMetricCell(label: "快门", value: cameraState.shutterSpeed)
                summaryMetricCell(label: "光圈", value: cameraState.aperture)
                summaryMetricCell(label: "ISO", value: cameraState.isoActual)
                summaryMetricCell(label: "白平衡", value: cameraState.whiteBalance.rawValue)
            }
        }
        .padding(16)
        .background(NikonTheme.surfaceCard)
        .cornerRadius(18)
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(NikonTheme.borderDim, lineWidth: 1.5))
        .shadow(color: Color.black.opacity(0.03), radius: 10, x: 0, y: 3)
    }

    private func summaryMetricCell(label: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(NikonTheme.textTertiary)
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(NikonTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(NikonTheme.bgSubtle)
        .cornerRadius(10)
    }

    // MARK: - 5B. 倒计时 / 间隔连拍工具卡片
    private var intervalShutterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "timer")
                        .foregroundColor(NikonTheme.accentBlue)
                    Text("间隔 / 定时拍摄")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(NikonTheme.textPrimary)
                }
                Spacer()
                if isIntervalRunning {
                    Text("已拍 \(intervalShotCount) 张 · \(timerCountdown)s")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(NikonTheme.readyGreen)
                }
            }
            HStack(spacing: 8) {
                ForEach([3, 5, 10], id: \.self) { sec in
                    Button(action: {
                        NikonTheme.triggerHaptic(style: .light)
                        intervalSeconds = sec
                    }) {
                        Text("\(sec)s")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(intervalSeconds == sec ? .white : NikonTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(intervalSeconds == sec ? NikonTheme.accentBlue : NikonTheme.bgSubtle)
                            .cornerRadius(10)
                    }
                    .disabled(isIntervalRunning)
                }
                Button(action: {
                    NikonTheme.triggerHaptic(style: .medium)
                    if isIntervalRunning {
                        stopIntervalShooter()
                    } else {
                        startIntervalShooter()
                    }
                }) {
                    Text(isIntervalRunning ? "停止" : "开始")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 72, height: 36)
                        .background(isIntervalRunning ? Color.red : NikonTheme.readyGreen)
                        .cornerRadius(10)
                }
            }
        }
        .padding(16)
        .background(NikonTheme.surfaceCard)
        .cornerRadius(18)
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(NikonTheme.borderDim, lineWidth: 1.5))
        .shadow(color: Color.black.opacity(0.03), radius: 10, x: 0, y: 3)
    }

    private func startIntervalShooter() {
        stopIntervalShooter()
        isIntervalRunning = true
        intervalShotCount = 0
        timerCountdown = intervalSeconds
        shootTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            guard isIntervalRunning else { return }
            if timerCountdown > 1 {
                timerCountdown -= 1
            } else {
                triggerRealShutter()
                intervalShotCount += 1
                timerCountdown = intervalSeconds
            }
        }
    }

    private func stopIntervalShooter() {
        shootTimer?.invalidate()
        shootTimer = nil
        isIntervalRunning = false
        timerCountdown = 0
    }

    private func triggerRealShutter() {
        if usbCamera.isUsbConnected {
            usbCamera.capturePhoto { _, _ in }
        } else if connectionService.isConnected {
            connectionService.client.initiateCapture { _ in }
        }
    }

    // MARK: - 5. 已连接机身核心硬件状态卡片 (只显示用户要求的内存与电量)
    private var hardwareStorageAndBatteryCards: some View {
        VStack(spacing: 12) {
            // 存储卡卡片
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 8) {
                        Image(systemName: "sdcard.fill")
                            .foregroundColor(NikonTheme.accentBlue)
                        Text("存储空间 (SD 卡)")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(NikonTheme.textPrimary)
                    }
                    Spacer()
                    // v1.0.4：没从相机读到之前显示“--”，之前写死的 40.5GB 是假数
                    Text(cameraState.storageKnown ? "剩余 \(String(format: "%.1f", cameraState.cardTotalGB - cameraState.cardUsedGB)) GB" : "剩余 -- GB")
                        .font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(NikonTheme.accentBlueLight)
                        .foregroundColor(NikonTheme.accentBlue)
                        .cornerRadius(6)
                }
                
                HStack(alignment: .firstTextBaseline) {
                    Text(cameraState.storageKnown ? "\(String(format: "%.0f", cameraState.cardUsedGB)) / \(Int(cameraState.cardTotalGB)) GB" : "-- / -- GB")
                        .font(.system(size: 26, weight: .black, design: .monospaced))
                        .foregroundColor(NikonTheme.textPrimary)
                    Spacer()
                    Text(cameraState.storageKnown ? "\(cameraState.cardUsagePercent)%" : "--%")
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                        .foregroundColor(NikonTheme.textSecondary)
                }
                
                ProgressView(value: cameraState.storageKnown ? cameraState.cardUsedGB : 0, total: cameraState.storageKnown ? cameraState.cardTotalGB : 1)
                    // v1.0.26：.tint 是 iOS 16 才有的；14 上用 .accentColor
                    .accentColor(NikonTheme.accentBlue)
                    .scaleEffect(x: 1, y: 1.2, anchor: .center)
                
                Text(cameraState.storageKnown ? "约可拍摄 \(cameraState.remainingShots) 张 RAW+JPG 高清照片" : "正在读取存储卡…")
                    .font(.system(size: 12))
                    .foregroundColor(NikonTheme.textTertiary)
            }
            .padding(18)
            .background(NikonTheme.surfaceCard)
            .cornerRadius(18)
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(NikonTheme.borderDim, lineWidth: 1.5))
            .shadow(color: Color.black.opacity(0.03), radius: 10, x: 0, y: 3)
            
            // 电池电量卡片
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 8) {
                        Image(systemName: "battery.100.bolt")
                            .foregroundColor(NikonTheme.readyGreen)
                        Text("机身供电")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(NikonTheme.textPrimary)
                    }
                    Spacer()
                    // v1.0.4：没读到之前不写“状态良好”，之前默认 85% 是假数
                    Text(cameraState.batteryKnown ? "状态良好" : "读取中…")
                        .font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(red: 0.92, green: 0.99, blue: 0.95))
                        .foregroundColor(NikonTheme.readyGreen)
                        .cornerRadius(6)
                }
                
                HStack(alignment: .firstTextBaseline) {
                    Text(cameraState.batteryKnown ? "\(cameraState.batteryPercentage)%" : "--%")
                        .font(.system(size: 26, weight: .black, design: .monospaced))
                        .foregroundColor(NikonTheme.textPrimary)
                    Spacer()
                    Text("USB-C 持续供电")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(NikonTheme.textSecondary)
                }
                
                ProgressView(value: Double(cameraState.batteryKnown ? cameraState.batteryPercentage : 0), total: 100.0)
                    // v1.0.26：.tint 是 iOS 16 才有的；14 上用 .accentColor
                    .accentColor(NikonTheme.readyGreen)
                    .scaleEffect(x: 1, y: 1.2, anchor: .center)
            }
            .padding(18)
            .background(NikonTheme.surfaceCard)
            .cornerRadius(18)
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(NikonTheme.borderDim, lineWidth: 1.5))
            .shadow(color: Color.black.opacity(0.03), radius: 10, x: 0, y: 3)
            
            // v1.0.4：PTP 诊断行——最近一次相机命令的结果，取景/参数出问题时这里会写原因
            // v1.0.17：只在真报错时显示。平时挂着“0x1015 → 数据在 first…”这种
            // 成功日志，看着像坏了。
            if usbCamera.ptpDiagnosticIsError {
                Text("诊断：\(usbCamera.ptpDiagnostic)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(NikonTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
        }
    }
    
    // MARK: - USB-C 线连与权限指引弹窗
    private var wiredGuideSheet: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("尼康相机有线连接与权限排查")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(NikonTheme.textPrimary)
                    
                    Text("iPhone 15/16 Pro 系列通过 Type-C 直连相机，受到 iOS 18 安全与相机底层协议双重控制，请依序检查以下 4 点：")
                        .font(.system(size: 13))
                        .foregroundColor(NikonTheme.textSecondary)
                    
                    // 1. 核心权限
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("1. iOS 系统权限 (必须开启)")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(NikonTheme.accentBlue)
                            Spacer()
                            Button("前往设置") {
                                openSystemSettings()
                            }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(NikonTheme.accentBlue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(NikonTheme.accentBlueLight)
                            .cornerRadius(8)
                        }
                        
                        Text("进入 iPhone【设置】➔ 找到【Z30 影控】，确保【本地网络】与【无线数据 (无线局域网与蜂窝数据)】处于开启状态。若本地网络被关闭，iOS 会静默拦截相机通信。")
                            .font(.system(size: 12))
                            .foregroundColor(NikonTheme.textSecondary)
                            .padding(10)
                            .background(NikonTheme.bgSubtle)
                            .cornerRadius(8)
                    }
                    
                    // 2. USB 供电关闭 (致命关键)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("2. 相机关闭【USB 供电】(关键防断连)")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(NikonTheme.textPrimary)
                        
                        Text("按机身 MENU 键 ➔【设置菜单】(扳手图标) ➔ 找到【USB 供电】➔ 务必设为【关 (OFF)】！\n※ 若开启供电，相机将向手机索取高功率充电，触发 iPhone 16 过流保护而切断通信。")
                            .font(.system(size: 12))
                            .foregroundColor(NikonTheme.textSecondary)
                            .padding(10)
                            .background(Color.orange.opacity(0.08))
                            .cornerRadius(8)
                    }
                    
                    // 3. USB 模式设为 MTP/PTP（iPhone 模式是 NX MobileAir，连不上本 App）
                    VStack(alignment: .leading, spacing: 6) {
                        Text("3. 相机【USB 数据连接】模式")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(NikonTheme.textPrimary)
                        
                        Text("按机身 MENU 键 ➔【设置菜单】或【网络菜单】➔ 找到【USB 数据连接】➔ 设为【MTP/PTP】。注意：【iPhone】模式是 NX MobileAir 专用的，连不上本 App，不要选。连通后相机屏幕上方会显示 [-PC-] 联机标识。")
                            .font(.system(size: 12))
                            .foregroundColor(NikonTheme.textSecondary)
                            .padding(10)
                            .background(NikonTheme.bgSubtle)
                            .cornerRadius(8)
                    }
                    
                    // 4. 数据线与配件允许
                    VStack(alignment: .leading, spacing: 6) {
                        Text("4. 双头 Type-C 数据线与允许配件")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(NikonTheme.textPrimary)
                        
                        Text("① 插入线缆时若 iPhone 提示【要允许此配件连接吗？】，必须点击【允许】；\n② 务必使用支持数据传输的 USB-C 线（避免使用仅支持充电的快充线）。")
                            .font(.system(size: 12))
                            .foregroundColor(NikonTheme.textSecondary)
                            .padding(10)
                            .background(NikonTheme.bgSubtle)
                            .cornerRadius(8)
                    }
                    
                    Button(action: {
                        showingWiredHelp = false
                        connectionService.autoDetectAndConnect()
                    }) {
                        Text("我已设置完毕，立即开始检测")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(NikonTheme.accentBlue)
                            .cornerRadius(14)
                    }
                    .padding(.top, 10)
                }
                .padding(20)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showingWiredHelp = false }
                }
            }
        }
    }
    
    // MARK: - 安全跳转系统设置
    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString),
              UIApplication.shared.canOpenURL(url) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}
