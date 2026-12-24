//
//  RootTabView.swift
//  Z30Control
//
//  5 大核心 Tab 导航底座 (控制 / 实时取景 / 图库 / 调色 / LUT)
//  v1.0.18：速传页签删了——拍完照直接进图库，在图库里选图保存/分享。
//  v1.0.54：新增独立「调色」Tab，旧图库编辑器撤掉。
//  完美贴底无悬空、状态栏/灵动岛避让无重叠、纯白蓝调对齐网页版
//

import SwiftUI

public enum MainTabItem: Int, CaseIterable {
    case control = 0      // 控制
    case liveView = 1     // 实时取景
    case gallery = 2      // 图库
    case grade = 3        // 调色（v1.0.54 新增，旧图库编辑入口撤掉）
    case lut = 4          // LUT（照片 LUT / 下载库）

    var title: String {
        switch self {
        case .control: return "控制"
        case .liveView: return "实时取景"
        case .lut: return "LUT"
        case .grade: return "调色"
        case .gallery: return "图库"
        }
    }

    var iconName: String {
        switch self {
        case .control: return "camera.fill"
        case .liveView: return "viewfinder"
        case .lut: return "paintpalette.fill"
        case .grade: return "slider.horizontal.3"
        case .gallery: return "photo.stack.fill"
        }
    }
}

public struct RootTabView: View {
    @ObservedObject private var connectionService = CameraConnectionService.shared
    @ObservedObject private var usbCamera = UsbCameraManager.shared
    @ObservedObject private var gradeInbox = GradeInbox.shared
    private var cameraState: CameraState { connectionService.cameraState }
    @State private var selectedTab: MainTabItem = .control
    
    public init() {}
    
    public var body: some View {
        GeometryReader { geometry in
            let bottomSafeArea = bottomSafeInset(geometry)

            VStack(spacing: 0) {
                // v1.0.11：顶部留白只靠系统安全区，不再手动加占位块。
                // 教训：根视图默认就被系统按安全区往下顶一次（灵动岛约 59pt），
                // 之前又手动加了一个同等高度的白色占位块，两个叠加导致空隙约 130pt。
                // v1.0.9 用 ignoresSafeArea(.top) 修了控制页，却把取景页自己的
                // safeAreaInsets.top 归零，取景页顶栏直接顶到手机状态栏上重叠。
                // 正确修法：删掉手动占位块和 ignoresSafeArea，只留系统安全区。
                // MARK: - 主页面分发区
                Group {
                    switch selectedTab {
                    case .control:
                        ControlDashboardView(cameraState: cameraState)
                    case .liveView:
                        LiveViewMonitorView(cameraState: cameraState, onExitToControl: {
                            selectedTab = .control
                        })
                    case .gallery:
                        CameraGalleryView()
                    case .grade:
                        ColorGradeView()
                    case .lut:
                        LutCenterView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(selectedTab)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.18), value: selectedTab)

                // MARK: - 底部 TabBar (绝对贴底，绝不悬空)
                // v1.0.21：横屏也不隐藏了。之前横屏自动隐藏，进取景页强制横屏
                // 后底栏直接没了，只能点返回回控制页；用户要的是“底栏依旧存在，
                // 只有画面横过来”。底栏仍在 VStack 流内，页面内容不会被盖住。
                pureWhiteBlueTabBar(bottomInset: bottomSafeArea)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                (selectedTab == .liveView ? Color.black : Color.white)
                    .ignoresSafeArea()
            )
        }
        .onChange(of: gradeInbox.pending?.filename) { filename in
            if filename != nil { selectedTab = .grade }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .ignoresSafeArea(.container, edges: .bottom) // 底部直通物理边缘
    }
    
    // v1.0.26：iOS 14 没有 GeometryProxy.safeAreaInsets（iOS 15 才有）。
    // 14 上从当前窗口拿；mini 5 有 Home 键，本来就是 0。
    private func bottomSafeInset(_ geometry: GeometryProxy) -> CGFloat {
        if #available(iOS 15, *) {
            return geometry.safeAreaInsets.bottom
        } else {
            let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene
            return windowScene?.windows.first?.safeAreaInsets.bottom ?? 0
        }
    }

    // v1.0.26：ultraThinMaterial 是 iOS 15 才有的；14 上用半透明白底，
    // 样子接近，mini 5 上能看。
    private func tabBarCapsuleBackground() -> some View {
        Group {
            if #available(iOS 15, *) {
                Capsule().fill(.ultraThinMaterial)
            } else {
                Capsule().fill(Color.white.opacity(0.88))
            }
        }
    }

    // MARK: - 悬浮玻璃底栏（v1.0.9：贴底白条 → 苹果风毛玻璃胶囊，往上抬一点）
    // 旧版是全宽白条 + 底部 34pt 白块贴着屏幕底，看着笨重；新版是悬浮胶囊：
    // ultraThinMaterial 毛玻璃底 + 白色细描边 + 柔和阴影，选中项是蓝色实心胶囊
    // （白字），未选中灰字；底部留 bottomInset + 10pt，整体比原来抬高约 10pt。
    // 注意：底栏仍在 VStack 流内（不是 overlay），页面内容不会被盖住。
    private func pureWhiteBlueTabBar(bottomInset: CGFloat) -> some View {
        let isConnected = connectionService.isConnected || cameraState.isConnected || usbCamera.isUsbConnected
        return GeometryReader { geo in
            let count = CGFloat(MainTabItem.allCases.count)
            let slotWidth = (geo.size.width - 16) / count
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(NikonTheme.accentBlue)
                    .frame(width: slotWidth, height: 50)
                    .offset(x: 8 + slotWidth * CGFloat(selectedTab.rawValue))
                    .animation(.spring(response: 0.34, dampingFraction: 0.72), value: selectedTab)
                HStack(spacing: 0) {
                    ForEach(MainTabItem.allCases, id: \.self) { tab in
                        let isSelected = (selectedTab == tab)
                        Button(action: {
                            NikonTheme.triggerHaptic(style: .light)
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) {
                                selectedTab = tab
                            }
                        }) {
                            VStack(spacing: 2) {
                                ZStack(alignment: .topTrailing) {
                                    Image(systemName: tab.iconName)
                                        .font(.system(size: 18, weight: isSelected ? .bold : .medium))
                                        .foregroundColor(isSelected ? .white : NikonTheme.textTertiary)
                                        .scaleEffect(isSelected ? 1.08 : 0.94)
                                    // 轻量全局连接状态点（仅在控制页签右上角提示，绿=在线 / 灰=未连）
                                    if tab == .control {
                                        Circle()
                                            .fill(isConnected ? NikonTheme.readyGreen : Color.gray.opacity(0.45))
                                            .frame(width: 7, height: 7)
                                            .offset(x: 6, y: -2)
                                    }
                                }
                                Text(tab.title)
                                    .font(.system(size: 9, weight: isSelected ? .bold : .medium))
                                    .foregroundColor(isSelected ? .white : NikonTheme.textTertiary)
                                    .lineLimit(1)
                            }
                            .animation(.spring(response: 0.34, dampingFraction: 0.62), value: selectedTab)
                            .frame(width: slotWidth, height: 50)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityLabel(Text(tab.title))
                    }
                }
                .padding(.horizontal, 8)
            }
        }
        .frame(height: 50)
        .padding(.vertical, 6)
        .background(tabBarCapsuleBackground())
        .overlay(Capsule().stroke(Color.white.opacity(0.55), lineWidth: 0.8))
        .shadow(color: Color.black.opacity(0.14), radius: 12, x: 0, y: 4)
        .padding(.horizontal, 16)
        .padding(.bottom, bottomInset + 10)
        .frame(maxWidth: 420)
    }
}
