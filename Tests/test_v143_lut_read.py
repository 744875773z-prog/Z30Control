"""v1.0.45: LUT 页首屏状态+读取按钮、自动探针、相机槽位三态。"""
import os
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
def read(rel): return open(os.path.join(ROOT,rel),encoding='utf-8').read()
fails=[]
def check(name,cond):
 print(('PASS ' if cond else 'FAIL ')+name)
 if not cond: fails.append(name)
lut=read('Z30Control/Views/LUT/LutCenterView.swift')
media=read('Z30Control/Services/MediaSyncService.swift')
yml=read('project.yml'); plist=read('Z30Control/Info.plist')
# 状态卡在分段控件之后、槽位网格之前（首屏可见）
check('状态卡在槽位网格之前', lut.index('cameraStatusCard') < lut.index('slotGrid(kind:'))
check('读取按钮文案','读取相机 LUT' in lut and '正在读取相机 LUT' in lut)
check('连接状态文案齐全', all(x in lut for x in ['未连接相机，显示的是本机记录','已连接','读取完成：照片','标准 PTP 枚举没露 Z30 文件夹','上次读取']))
check('进页自动探针','onAppear' in lut and 'autoProbeIfConnected()' in lut and 'autoProbeArmed' in lut)
check('连接变化自动探针','onReceive(connection.$isConnected)' in lut and 'onReceive(usb.$isUsbConnected)' in lut)
check('结构化探针','probeLutFoldersStructured' in media and 'struct LutProbeResult' in media)
check('探针只读上限2000','infoReads < 2000' in media and '上限 2000' in media)
check('槽位三态文案', all(x in lut for x in ['相机已有','本机已导入待上传','未知 · PTP 不可见','空槽位']))
check('相机扫描持久化','camera-scan.json' in lut and 'applyCameraScan' in lut and 'lastCameraScan' in lut)
check('只认LUT/B槽位不认C','slotIndex(base, prefix: "LUT")' in lut and 'slotIndex(base, prefix: "B")' in lut and 'prefix: "C"' not in lut)
check('底部旧探针按钮已移除','直连探针（只读）' not in lut)
code='\n'.join(ln.split('//')[0] for ln in (lut+media).splitlines())
check('无 DelCstPicCtrl/0x90CE','DelCstPicCtrl' not in code and '0x90CE' not in code)
check('版本1.0.59/build 60双处','MARKETING_VERSION: 1.0.59' in yml and 'CURRENT_PROJECT_VERSION: 60' in yml and '<string>1.0.59</string>' in plist and '<string>60</string>' in plist)
check('project.yml无info块',not any(ln.strip().startswith('info:') for ln in yml.splitlines() if not ln.strip().startswith('#')))
print(f"\n{len(fails)} failures")
raise SystemExit(1 if fails else 0)
