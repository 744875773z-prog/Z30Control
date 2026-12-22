"""v1.0.51: 自定义 -ptp WL.PATCH 的 lut01-16 ptp-xfer 上传 + 警告/覆盖确认。"""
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

check('lut01=7映射', 'firstLutTargetId: UInt32 = 7' in uploader and 'firstLutTargetId + UInt32(slot - 1)' in uploader)
check('lut16=22边界', '(1...16).contains(slot)' in uploader)
check('uploadYf4入口保留', 'func uploadYf4' in uploader and 'uploader.uploadYf4(' in lut)
check('自定义补丁警告', '仅适用于卡上已刷自定义 -ptp WL.PATCH（含 lut01–16 写入目标）' in lut)
check('原版误写警告', '原版补丁白名单没有 LUT 目标，id 7/8 会误写到 TEST.PAT / wl-skip，切勿在原版补丁上使用' in lut)
check('上传按钮先确认不直达', 'Button(action: { showUploadConfirm = true })' in lut and 'Button(action: startUsbUpload)' not in lut)
check('覆盖确认命名槽位', '覆盖相机 LUT%02d.YF4？' in lut and '确认覆盖 LUT%02d' in lut and 'Z30/LUT/LUT%02d.YF4' in lut)
check('确认后才上传', '.destructive(Text(String(format: "确认覆盖 LUT%02d", slot.index))) { startUsbUpload() }' in lut)
check('取消与进度保留', 'uploader.cancel()' in lut and 'ProgressView(value: uploadProgress)' in lut and 'wlAbortWrite' in uploader)
check('CRC与分块保留', 'crc32' in uploader and 'chunkSize: Int = 512 * 1024' in uploader and 'wlCommitWrite' in uploader)
check('WL.PATCH入口未暴露UI', '.uploadWlPatch(' not in all_swift)
check('标准PTP写入测试保留', '写入测试（可逆）' in lut and 'runLutWriteTest' in media)
code = '\n'.join(ln.split('//')[0] for ln in all_swift.splitlines())
check('无 DelCstPicCtrl/0x90CE', 'DelCstPicCtrl' not in code and '0x90CE' not in code)
check('版本1.0.51/build 52双处', 'MARKETING_VERSION: 1.0.51' in yml and 'CURRENT_PROJECT_VERSION: 52' in yml and '<string>1.0.51</string>' in plist and '<string>52</string>' in plist)
check('project.yml无info块', not any(ln.strip().startswith('info:') for ln in yml.splitlines() if not ln.strip().startswith('#')))
print(f"\n{len(fails)} failures")
raise SystemExit(1 if fails else 0)
