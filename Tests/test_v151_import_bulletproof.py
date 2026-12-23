"""v1.0.53: 导入按钮全兜底（版本标记/震动横幅/present 失败报错/共享导入备用通道）。"""
import pathlib, plistlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
src = (root / "Z30Control/Views/LUT/LutCenterView.swift").read_text()
app = (root / "Z30Control/App/Z30ControlApp.swift").read_text()
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

check("详情页版本号读 Bundle", "appVersionLabel" in src and "CFBundleShortVersionString" in src)
check("点击先震动+横幅再延后呈现", "UIImpactFeedbackGenerator" in src and "正在打开文件选择…" in src and "asyncAfter(deadline: .now() + 0.35)" in src)
check("取消不清空横幅", "已取消选择文件。" in src and "message = nil; return" not in src)
check("present 失败回报错含备用办法", "系统拒绝呈现文件选择器" in src and "找不到可呈现的窗口" in src and "fallbackHint" in src)
check("顶层 VC 走 foregroundActive scene+presented 链", "foregroundActive" in src and "presentedViewController" in src)
check("呈现动画中重试不静默吞", "isBeingPresented" in src and "attemptPresent(retries:" in src)
check("防重复呈现", "文件选择器已经打开了" in src)
check("共享导入备用通道 store", "receiveExternalFile" in src and "InboxImports" in src and "pendingImportName" in src)
check("详情页导入已接收文件按钮", "导入已接收文件" in src and "clearPendingOnSuccess" in src)
check("LUT 页已收到文件横幅", "已收到文件" in src)
check("App onOpenURL 接入", "onOpenURL" in app and "receiveExternalFile" in app)
check("update 主线程护栏", "Thread.isMainThread" in src)

plist = plistlib.loads((root / "Z30Control/Info.plist").read_bytes())
check("版本 1.0.55/55", plist["CFBundleShortVersionString"] == "1.0.55" and plist["CFBundleVersion"] == "56")
types = plist.get("CFBundleDocumentTypes", [])
check("文档类型 YF4/cube/NP3", types and set(types[0]["LSItemContentTypes"]) ==
      {"com.z30control.yf4", "com.z30control.cube", "com.z30control.np3"})
decls = {d["UTTypeIdentifier"] for d in plist.get("UTImportedTypeDeclarations", [])}
check("UTI 声明齐全", decls == {"com.z30control.yf4", "com.z30control.cube", "com.z30control.np3"})
yml = (root / "project.yml").read_text()
check("project.yml 版本一致", "MARKETING_VERSION: 1.0.55" in yml and "CURRENT_PROJECT_VERSION: 56" in yml)
check("无 DelCstPicCtrl", "DelCstPicCtrl" not in src)
sys.exit(1 if fails else 0)
