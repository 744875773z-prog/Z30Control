"""v1.0.53: ptp-xfer 0x9FF6 读槽位名字（read id 9..24，文件头 +48 名字）。"""
import os
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
def read(rel): return open(os.path.join(ROOT, rel), encoding='utf-8').read()
fails = []
def check(name, cond):
    print(('PASS ' if cond else 'FAIL ') + name)
    if not cond: fails.append(name)

reader = read('Z30Control/Services/WonderLanternLutNameReader.swift')
lut = read('Z30Control/Views/LUT/LutCenterView.swift')
yml = read('project.yml'); plist = read('Z30Control/Info.plist')
all_swift = '\n'.join(read(os.path.join(dp, f)) for dp, _, fs in os.walk(os.path.join(ROOT, 'Z30Control')) for f in fs if f.endswith('.swift'))

check('ReadFile操作码0x9FF6', 'readFileOpCode: UInt16 = 0x9FF6' in reader)
check('lut01 read id=9', 'firstLutReadId: UInt32 = 9' in reader and 'firstLutReadId + UInt32(slot - 1)' in reader)
check('只读80字节文件头', 'headerBytes: UInt32 = 80' in reader and '[Self.readId(forSlot: slot), 0, Self.headerBytes]' in reader)
check('名字偏移48长32', 'nameOffset = 48' in reader and 'nameBytes = 32' in reader)
check('校验ZYF4 magic', '0x5A' in reader and '0x34' in reader)
check('空槽0x2002', 'code == 0x2002' in reader and '.empty' in reader)
check('旧补丁0x201D提示更新', 'code == 0x201D' in reader and 'needsPatch' in reader and '需更新 WL.PATCH' in lut)
check('读取按钮', '读取槽位名字' in lut and 'runReadNames()' in lut)
check('USB自动读', 'autoReadNamesIfConnected()' in lut)
check('槽位卡显示相机名字', '"相机: \\(name)"' in lut)
check('空/失败区分显示', '空槽位（相机）' in lut and '读取失败' in lut)
check('名字缓存带时间', 'photoNames' in lut and 'namesReadAt' in lut and 'applySlotNames' in lut)
check('上传保留', 'uploader.uploadYf4(' in lut)
check('写入测试保留', '写入测试（可逆）' in lut)
code = '\n'.join(ln.split('//')[0] for ln in all_swift.splitlines())
check('无 DelCstPicCtrl/0x90CE', 'DelCstPicCtrl' not in code and '0x90CE' not in code)
check('版本1.0.55/build56双处', 'MARKETING_VERSION: 1.0.55' in yml and 'CURRENT_PROJECT_VERSION: 56' in yml
      and '<string>1.0.55</string>' in plist and '<string>56</string>' in plist)
print(f"\n{len(fails)} failures")
raise SystemExit(1 if fails else 0)
