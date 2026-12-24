"""v1.0.53: 上传成功自动刷新槽位名字 + 忙碌标志防卡死（绿按钮永远可点）。"""
import pathlib, plistlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
src = (root / "Z30Control/Views/LUT/LutCenterView.swift").read_text()
reader = (root / "Z30Control/Services/WonderLanternLutNameReader.swift").read_text()
uploader = (root / "Z30Control/Services/WonderLanternLutUploader.swift").read_text()
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

check("上传成功通知主页刷新", "lutUploadDidFinish" in src and "NotificationCenter.default.post(name: .lutUploadDidFinish" in src)
check("主页收到通知重读16槽", "publisher(for: .lutUploadDidFinish)" in src and "runReadNames(afterUploadSlot:" in src)
check("状态卡带上传成功前缀", "上传成功，" in src and "正在自动刷新槽位名字" in src)
check("详情页上传成功横幅显示新名字", "uploadSuccessText" in src and "现在是：" in src and "uploadDoneAt" in src)
check("已上传文件清待上传提示", "uploadedFileName" in src and "hasPendingUpload" in src and "markUploaded" in src)
check("新导入重置已上传标记", src.count("record.uploadedFileName = nil") >= 2)
check("绿按钮永远可点无disabled", "点我排队再读" in src and ".disabled(!usb.isUsbConnected || nameReader.isReading)" not in src)
check("读名字忙时排队不丢弃", "pendingNamesRead = true" in src and "if pendingNamesRead { runReadNames() }" in src)
check("探针/写入看门狗复位", "probeGeneration" in src and "writeGeneration" in src and "探针超时已复位" in src)
check("读名字超时中止整轮", "已中止本轮" in reader and "code == nil" in reader)
check("读名字45秒挂死强制复位", "readingStartedAt" in reader and "> 45" in reader)
check("上传各阶段超时", "sendTimed" in uploader and "timeout: 15" in uploader and "timeout: 30" in uploader and "timeout: 60" in uploader and "timeout: 10" in uploader)
check("上传finish只执行一次", "finishedOnce" in uploader and "abortThenFinish" in uploader)
check("isUploading出口复位", uploader.count("self.isUploading = false") >= 5)

plist = plistlib.loads((root / "Z30Control/Info.plist").read_bytes())
check("版本 1.0.60/61", plist["CFBundleShortVersionString"] == "1.0.60" and plist["CFBundleVersion"] == "61")
yml = (root / "project.yml").read_text()
check("project.yml 版本一致", "MARKETING_VERSION: 1.0.60" in yml and "CURRENT_PROJECT_VERSION: 61" in yml)
check("无 DelCstPicCtrl", "DelCstPicCtrl" not in src + reader + uploader)
sys.exit(1 if fails else 0)
