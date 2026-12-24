"""v1.0.45: LUT 只读深探针（DeviceInfo/存储/四变体/父目录遍历/可复制报告）。"""
import os, re
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
def read(rel): return open(os.path.join(ROOT, rel), encoding='utf-8').read()
fails = []
def check(name, cond):
    print(('PASS ' if cond else 'FAIL ') + name)
    if not cond: fails.append(name)

media = read('Z30Control/Services/MediaSyncService.swift')
lut = read('Z30Control/Views/LUT/LutCenterView.swift')
usb = read('Z30Control/Services/UsbCameraManager.swift')
yml = read('project.yml'); plist = read('Z30Control/Info.plist')
probe = media[media.index('DeepLutProbeRunner'):media.index('// MARK: - LUT 写入测试')]

check('DeviceInfo只读命令', 'raw(0x1001' in probe and 'parseDeviceInfo' in probe)
check('关键操作存在性报告', all(x in probe for x in ['SendObjectInfo', 'SendObject', 'GetObjectHandles', 'GetObjectInfo', 'DeleteObject', '0x100C', '0x100D', '0x100B']))
check('厂商操作清单', '0x9000' in probe and '0x9FFF' in probe and 'prefix(80)' in probe)
check('全部存储+StorageInfo', 'raw(0x1004' in probe and 'raw(0x1005' in probe and 'VolumeLabel' in probe and 'FreeSpaceInBytes' in probe)
check('四种枚举变体', all(x in probe for x in ['(storage, 0, 0)', '(storage, 0, 0xFFFFFFFF)', '(storage, 0x3001, 0)', '(storage, 0x3001, 0xFFFFFFFF)']))
check('变体计数与响应码', 'GetObjectHandles storage=' in probe and '句柄' in probe and 'codeText(code)' in probe)
check('ObjectInfo全字段', all(x in probe for x in ['storageID', 'associationType', 'associationDesc', 'parentObject', 'compressedSize', 'protection', 'captureDate', 'modificationDate']))
check('ObjectInfo上限2000', 'infoReads < 2000' in probe)
check('文件夹遍历上限64', 'visitedFolders.count < 64' in probe and 'parent=folder.handle' in probe.replace(' ', '') or 'folder.handle])' in probe)
check('报告分类', all(x in probe for x in ['文件夹/Association', '非 JPG/NEF/MOV/MP4', '含 YF4/Z30/LUT/NP3/DCIM']))
check('结论不夸大', '标准 PTP 枚举不露 Z30 文件夹；下一步需写入测试或 WonderLantern 侧支持' in probe)
check('USB只读入口', 'sendReadOnlyPTPDataCommand' in usb and 'sendReadOnlyPTPDataCommand' in media)
check('WiFi走sendDataRequest', 'client.sendDataRequest' in media)
# 深探针实际发出的操作码只能是只读五件套
sent = set(re.findall(r'raw\((0x[0-9A-Fa-f]+)', probe))
check('只发只读操作码', sent <= {'0x1001', '0x1004', '0x1005', '0x1007', '0x1008'}, )
print('sent opcodes:', sorted(sent))
check('探针详情与复制', '探针详情' in lut and 'UIPasteboard.general.string' in lut and '复制探针报告' in lut)
check('报告持久化', 'deepReport' in lut and 'camera-scan.json' in lut)
check('首屏状态卡保留', lut.index('cameraStatusCard') < lut.index('slotGrid(kind:') and '读取相机 LUT' in lut)
code = '\n'.join(ln.split('//')[0] for ln in (lut + media + usb).splitlines())
check('无 DelCstPicCtrl/0x90CE', 'DelCstPicCtrl' not in code and '0x90CE' not in code)
check('版本1.0.59/build 60双处', 'MARKETING_VERSION: 1.0.59' in yml and 'CURRENT_PROJECT_VERSION: 60' in yml and '<string>1.0.59</string>' in plist and '<string>60</string>' in plist)
check('project.yml无info块', not any(ln.strip().startswith('info:') for ln in yml.splitlines() if not ln.strip().startswith('#')))
print(f"\n{len(fails)} failures")
raise SystemExit(1 if fails else 0)
