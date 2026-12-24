//
//  SettingsSheetView.swift
//  Z30Control
//
//  v1.0.57：统一设置与诊断页（iOS 14+ 兼容）。
//  汇总版本信息、连接状态、调色缓存清理、一键复制诊断报告与系统权限入口。
//

import SwiftUI
import UIKit

public struct SettingsSheetView: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var connectionService = CameraConnectionService.shared
    @ObservedObject private var usbCamera = UsbCameraManager.shared
    @ObservedObject private var syncService = MediaSyncService.shared

    @State private var cacheBytes: Int64 = 0
    @State private var toastText: String?

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.57"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "58"
        return "\(short) (Build \(build))"
    }

    private var isConnected: Bool {
        connectionService.isConnected || connectionService.cameraState.isConnected || usbCamera.isUsbConnected
    }

    public init() {}

    public var body: some View {
        NavigationView {
            List {
                // 1. 设备与连接状态
                Section(header: Text("连接状态")) {
                    HStack {
                        Text("当前状态")
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isConnected ? NikonTheme.readyGreen : Color.gray.opacity(0.5))
                                .frame(width: 8, height: 8)
                            Text(isConnected ? "已连接" : "未连接")
                                .foregroundColor(isConnected ? NikonTheme.readyGreen : NikonTheme.textSecondary)
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    HStack {
                        Text("机型")
                        Spacer()
                        Text(connectionService.selectedModel)
                            .foregroundColor(NikonTheme.textSecondary)
                    }
                    HStack {
                        Text("USB 硬件会话")
                        Spacer()
                        Text(usbCamera.isUsbConnected ? usbCamera.connectedDeviceName : "未就绪")
                            .foregroundColor(NikonTheme.textSecondary)
                    }
                    Button(action: openSystemSettings) {
                        HStack {
                            Image(systemName: "gearshape")
                                .foregroundColor(NikonTheme.accentBlue)
                            Text("打开 iOS 系统权限设置")
                                .foregroundColor(NikonTheme.textPrimary)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 12))
                                .foregroundColor(NikonTheme.textTertiary)
                        }
                    }
                }

                // 2. 存储与缓存管理
                Section(header: Text("存储与缓存"), footer: Text("调色台原图已改为临时落盘缓存（防多图闪退），清理不会影响手机相册和已保存的预设配方。")) {
                    HStack {
                        Text("调色临时缓存")
                        Spacer()
                        Text(formatBytes(cacheBytes))
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundColor(NikonTheme.textSecondary)
                    }
                    Button(action: clearCaches) {
                        HStack {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                            Text("清理临时缓存")
                                .foregroundColor(.red)
                        }
                    }
                }

                // 3. 诊断与反馈
                Section(header: Text("诊断信息"), footer: Text("遇到连接失败、取景异常或参数不同步时，点击下方复制诊断报告以便排查。")) {
                    if !usbCamera.ptpDiagnostic.isEmpty {
                        Text(usbCamera.ptpDiagnostic)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(usbCamera.ptpDiagnosticIsError ? .red : NikonTheme.textSecondary)
                    }
                    Button(action: copyDiagnostics) {
                        HStack {
                            Image(systemName: "doc.on.doc")
                                .foregroundColor(NikonTheme.accentBlue)
                            Text("一键复制诊断报告")
                                .foregroundColor(NikonTheme.accentBlue)
                        }
                    }
                }

                // 4. 关于
                Section(header: Text("关于")) {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(appVersion)
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundColor(NikonTheme.textSecondary)
                    }
                    HStack {
                        Text("相册已索引文件")
                        Spacer()
                        Text("\(syncService.mediaItems.count) 项")
                            .foregroundColor(NikonTheme.textSecondary)
                    }
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationBarTitle("设置与诊断", displayMode: .inline)
            .navigationBarItems(trailing: Button("完成") {
                presentationMode.wrappedValue.dismiss()
            })
            .onAppear {
                cacheBytes = ColorGradeEngine.tempCacheSizeBytes()
            }
            .alert(isPresented: Binding(
                get: { toastText != nil },
                set: { if !$0 { toastText = nil } }
            )) {
                Alert(title: Text("提示"), message: Text(toastText ?? ""), dismissButton: .default(Text("好的")))
            }
        }
    }

    private func clearCaches() {
        ColorGradeEngine.shared.clearAllCaches()
        cacheBytes = ColorGradeEngine.tempCacheSizeBytes()
        NikonTheme.triggerHaptic(style: .medium)
        toastText = "临时缓存已清理完成。"
    }

    private func copyDiagnostics() {
        let state = connectionService.cameraState
        let report = [
            "Z30Control \(appVersion)",
            "System: iOS \(UIDevice.current.systemVersion) (\(UIDevice.current.model))",
            "Memory: \(ProcessInfo.processInfo.physicalMemory / 1024 / 1024) MB",
            "Connected: \(isConnected) | USB: \(usbCamera.isUsbConnected) (\(usbCamera.connectedDeviceName))",
            "Model: \(connectionService.selectedModel) | TargetIP: \(connectionService.targetIP)",
            "Status: \(connectionService.statusMessage)",
            "Params: mode=\(state.exposureMode.rawValue) shutter=\(state.shutterSpeed) aperture=\(state.aperture) iso=\(state.isoActual)",
            "StorageKnown: \(state.storageKnown) (\(state.cardUsedGB)/\(state.cardTotalGB)GB) | BatteryKnown: \(state.batteryKnown) (\(state.batteryPercentage)%)",
            "GalleryItems: \(syncService.mediaItems.count) | Saved: \(syncService.stats.completedCount)",
            "LastPTPDiag: \(usbCamera.ptpDiagnostic.isEmpty ? "无" : usbCamera.ptpDiagnostic)"
        ].joined(separator: "\n")
        UIPasteboard.general.string = report
        NikonTheme.triggerHaptic(style: .light)
        toastText = "诊断报告已复制到剪贴板。"
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString),
              UIApplication.shared.canOpenURL(url) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }
}
