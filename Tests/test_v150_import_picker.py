import pathlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
src = (root/"Z30Control/Views/LUT/LutCenterView.swift").read_text()
fails=[]
def check(name, cond):
    print(("PASS " if cond else "FAIL ")+name)
    if not cond: fails.append(name)
check("导入按钮走 UIKit 直呈 presentPicker", "presentPicker()" in src)
check("无嵌套 sheet showPicker", "showPicker" not in src)
check("UIDocumentPicker UTType.data asCopy", "forOpeningContentTypes: [UTType.data], asCopy: true" in src)
check("最顶层 VC present", "topViewController" in src and "top.present(picker" in src)
check("取消回调处理", "documentPickerWasCancelled" in src)
check("导入流式拷贝非整读内存", "copyItem(at: url, to: dest)" in src)
check("导入反馈内联显示", "正在导入" in src and "已导入" in src)
yml=(root/"project.yml").read_text(); plist=(root/"Z30Control/Info.plist").read_text()
check("版本 1.0.51/52 两处一致", "MARKETING_VERSION: 1.0.51" in yml and "CURRENT_PROJECT_VERSION: 52" in yml and "<string>1.0.51</string>" in plist and "<string>52</string>" in plist)
sys.exit(1 if fails else 0)
