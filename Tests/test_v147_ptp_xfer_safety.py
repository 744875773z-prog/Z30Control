"""v1.0.47: ptp-xfer 上游白名单无 LUT 目标，禁止臆造 target_id 映射。"""
import os, re
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
def read(rel): return open(os.path.join(ROOT, rel), encoding='utf-8').read()
fails = []
def check(name, cond):
    print(('PASS ' if cond else 'FAIL ') + name)
    if not cond: fails.append(name)

lut = read('Z30Control/Views/LUT/LutCenterView.swift')
uploader = read('Z30Control/Services/WonderLanternLutUploader.swift')
media = read('Z30Control/Services/MediaSyncService.swift')
yml = read('project.yml'); plist = read('Z30Control/Info.plist')
all_swift = '\n'.join(read(os.path.join(dp, f)) for dp, _, fs in os.walk(os.path.join(ROOT, 'Z30Control')) for f in fs if f.endswith('.swift'))

check('无 firstLutTargetId', 'firstLutTargetId' not in all_swift)
check('无 uploadYf4 入口', 'uploadYf4' not in all_swift)
check('无 lut01=7 映射文案', not re.search(r'lut01\s*=\s*7|7\.\.22\s*=\s*lut', all_swift, re.I))
check('无槽位推导 targetId', not re.search(r'targetId\s*=.*slot|UInt32\(slot\s*-\s*1\)', uploader))
check('上传按钮禁用', 'Button("USB 直连上传暂不可用")' in lut and '.disabled(true)' in lut)
check('禁用说明准确', '相机端 ptp-xfer 白名单暂不支持 LUT 写入，正在做带 LUT 目标的 WL.PATCH。' in lut)
check('旧上传按钮不存在', 'USB 上传到相机 LUT' not in lut and 'startUsbUpload' not in lut)
check('UI不引用uploader', 'WonderLanternLutUploader' not in lut and 'uploadWlPatch' not in lut)
check('WL.PATCH入口未暴露', all_swift.count('func uploadWlPatch') == 1 and '.uploadWlPatch(' not in all_swift)
check('上游白名单警告', all(x in uploader for x in ['7 test-pat', '8 wl-skip', '没有任何 LUT 目标']))
check('标准PTP写入测试保留', '写入测试（可逆）' in lut and 'runLutWriteTest' in media and 'WLTEST99.YF4' in media)
code = '\n'.join(ln.split('//')[0] for ln in all_swift.splitlines())
check('无 DelCstPicCtrl/0x90CE', 'DelCstPicCtrl' not in code and '0x90CE' not in code)
check('版本1.0.47/build48双处', 'MARKETING_VERSION: 1.0.47' in yml and 'CURRENT_PROJECT_VERSION: 48' in yml and '<string>1.0.47</string>' in plist and '<string>48</string>' in plist)
check('project.yml无info块', not any(ln.strip().startswith('info:') for ln in yml.splitlines() if not ln.strip().startswith('#')))
print(f"\n{len(fails)} failures")
raise SystemExit(1 if fails else 0)
