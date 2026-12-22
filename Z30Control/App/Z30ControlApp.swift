//
//  Z30ControlApp.swift
//  Z30Control
//
//  应用程序主入口 (集成全局主题管理器)
//

import SwiftUI

@main
public struct Z30ControlApp: App {
    @StateObject private var themeManager = ThemeManager.shared
    // v1.0.19：方向锁（取景页强制横屏）要走 AppDelegate
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    public init() {}
    
    public var body: some Scene {
        WindowGroup {
            RootTabView()
                .preferredColorScheme(themeManager.colorScheme)
                .onOpenURL { url in
                    // v1.0.51 备用导入：文件 App 里共享/打开 .YF4 到本 App。
                    LutLibraryStore.shared.receiveExternalFile(url)
                }
        }
    }
}
