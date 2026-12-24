"""v1.0.53: 读名字竞态修复+诊断。"""
import pathlib,sys
root=pathlib.Path(__file__).resolve().parent.parent
view=(root/'Z30Control/Views/LUT/LutCenterView.swift').read_text()
reader=(root/'Z30Control/Services/WonderLanternLutNameReader.swift').read_text()
yml=(root/'project.yml').read_text(); plist=(root/'Z30Control/Info.plist').read_text()
fails=[]
def check(name,cond):
    print(('PASS ' if cond else 'FAIL ')+name)
    if not cond: fails.append(name)
check('版本1.0.57/build57双处','MARKETING_VERSION: 1.0.57' in yml and 'CURRENT_PROJECT_VERSION: 58' in yml and '<string>1.0.57</string>' in plist and '<string>58</string>' in plist)
check('排队pendingNamesRead','pendingNamesRead = true' in view and 'if pendingNamesRead { runReadNames() }' in view)
check('探针不与读名字并发','!nameReader.isReading else { return }' in view)
check('汇总成功x/16','成功 \\(ok)/16' in reader and 'uploadPrefix + WonderLanternLutNameReader.summary(results)' in view)
check('可复制读名字详情','读名字详情' in view and '复制读名字报告' in view and 'static func report' in reader)
check('每槽响应码字节','responseCode' in reader and 'payloadBytes' in reader)
check('超时8秒','0x9FF6 超时' in reader)
check('DeviceBusy重试','code == 0x2019' in reader)
check('暂停取景','pauseLiveViewFetching()' in reader and 'resumeLiveViewFetching()' in reader)
check('绿按钮永远可点排队','点我排队再读' in view and 'disabled(!usb.isUsbConnected || nameReader.isReading)' not in view)
check('无DelCstPicCtrl','DelCstPicCtrl' not in view+reader)
print(f"{11-len(fails)}/11 passed"); sys.exit(1 if fails else 0)
