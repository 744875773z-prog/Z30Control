"""v1.0.53: 下载库 34 预设直装 + 手机端 cube->YF4 转换。"""
import pathlib, plistlib, sys, json
root = pathlib.Path(__file__).resolve().parent.parent
view = (root / "Z30Control/Views/LUT/LutCenterView.swift").read_text()
conv = (root / "Z30Control/Services/CubeToYf4Converter.swift").read_text()
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

meta = json.loads((root / "Z30Control/Resources/presets.json").read_text())
bin_size = (root / "Z30Control/Resources/presets.bin").stat().st_size
check("34 预设齐全", len(meta) == 34)
check("presets.bin 约5.5MB", 5_000_000 < bin_size < 6_000_000)
check("Ektar 在库且 grid 精确", any(m["id"] == "kodak-ektar-100" and m["gridDiffs"] == 0 for m in meta))
check("31/34 grid 精确", sum(1 for m in meta if m["gridDiffs"] == 0) >= 31)
check("每预设带1024头模板", all(len(m["header"]) == 2048 for m in meta))
check("转换器文件尺寸常量", "67_109_888" in conv and "67_108_864" in conv)
check("payload 整数算法对齐打包器", "91881" in conv and "116130" in conv and "(blend(p0, p1, fz) + 128) / 257" in conv)
check("sha256 回填头+16", "seek(toFileOffset: 16)" in conv and "SHA256" in conv)
check("raw deflate 解压", "COMPRESSION_ZLIB" in conv and "inflateRawDeflate" in conv)
check("cube 解析对齐", "LUT_3D_SIZE" in conv and "DOMAIN" in conv)
check("下载库直装入口", "installPreset" in view and "装到槽位" in view and "PresetInstallView" in view)
check("选槽显示相机当前名字", "cameraName(index)" in view and "photoNames" in view)
check("确认覆盖后生成上传删临时", "确认覆盖 LUT" in view and "temporaryDirectory" in view and "removeItem(at: tmp)" in view)
check("装完自动刷新名字", view.count("lutUploadDidFinish") >= 3)
check("自带 cube 转换上传", "convertCubeThenUpload" in view and "转换 .cube 并上传" in view)
check("旧需导入文案已撤", "需导入 .cube" not in view)
plist = plistlib.loads((root / "Z30Control/Info.plist").read_bytes())
check("版本 1.0.62/62", plist["CFBundleShortVersionString"] == "1.0.62" and plist["CFBundleVersion"] == "63")
yml = (root / "project.yml").read_text()
check("project.yml 版本一致", "MARKETING_VERSION: 1.0.62" in yml and "CURRENT_PROJECT_VERSION: 63" in yml)
check("无 DelCstPicCtrl", "DelCstPicCtrl" not in view + conv)
sys.exit(1 if fails else 0)
