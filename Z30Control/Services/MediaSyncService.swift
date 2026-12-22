//
//  MediaSyncService.swift
//  Z30Control
//
//  串行下载队列、防并发拥塞与“相机按保护键自动速传”引擎（v1.0.3 修复版）
//  本次修复：
//  1. fetchAllObjectHandles 改为真实调用：GetStorageIDs -> GetObjectHandles
//     -> 逐个 GetObjectInfo，之前是凭空编造 1001...1060 号假句柄和假文件名。
//  2. downloadSingleObject 改为真实调用 GetObject 下载原图并存入相册，
//     之前是等 0.6 秒就谎报成功，什么都没下载。
//  3. loadNextPage 改为从真实拉取的列表分页，之前按假句柄编造文件名和大小。
//  4. 新增 downloadAndSaveToPhotos：供图库详情页“保存原图”按钮真实下载。
//  5. 传输速度按真实字节数/耗时计算，之前是写死的 19.2 MB/s。
//  注意：GetObjectInfo 逐个串行拉取是刻意的——PTP 同一时间只允许一个
//  事务在途，并发拉取会让相机回 DeviceBusy (0x2019)。
//

import Foundation
import Combine
import ImageCaptureCore
#if canImport(Photos)
import Photos
#endif

public struct FastTransferStats {
    public var completedCount: Int = 0
    public var pendingCount: Int = 0
    public var failedCount: Int = 0
    public var protectedCount: Int = 0
    public var indexedTotalFiles: Int = 0
}

public final class MediaSyncService: ObservableObject {
    
    public static let shared = MediaSyncService()
    
    // MARK: - 发布属性
    @Published public var mediaItems: [CameraMediaItem] = []
    @Published public var stats: FastTransferStats = FastTransferStats()
    @Published public var isAutoTransferEnabled: Bool = true
    @Published public var currentTransferSpeedMBps: Double = 0.0
    @Published public var isDownloadingActive: Bool = false
    @Published public var isSyncingIndex: Bool = false
    @Published public var currentTransferFileName: String = ""
    
    // 串行下载任务队列 (严格防并发打崩相机固件)
    private var pendingDownloadQueue: [UInt32] = []
    private var processedProtectedIDs = Set<UInt32>()
    private let queueLock = NSLock()
    private let transferQueue = DispatchQueue(label: "com.z30control.transfer.serial", qos: .utility)
    
    // 真实从相机拉取的完整列表（最新在前），分页从这里取
    private var fetchedItems: [CameraMediaItem] = []

    // v1.0.17：图库缩略图与下载兜底用的文件名→PTP 句柄映射表。
    // ICC 目录列出来的项目没有句柄，靠这张表把文件名翻译成句柄，
    // 再用 PTP GetThumb 取缩略图、GetObject 取原图。
    private var filenameHandleMap: [String: UInt32] = [:]
    private var handleMapLoading = false

    // 缩略图缓存（按项目 id，存 JPEG 数据）+ 在途去重 + 等映射表的挂起请求。
    // PTP 同一时间只允许一个事务在途，并发取图会让相机回 DeviceBusy，
    // 所以取图走串行队列，一次只取一张。
    private var thumbCache: [UInt32: Data] = [:]
    private var thumbInFlight: Set<UInt32> = []
    private var thumbWaiters: [UInt32: [(Data?) -> Void]] = [:]
    private var thumbPending: [(item: CameraMediaItem, completion: (Data?) -> Void)] = []
    private let thumbQueue = DispatchQueue(label: "com.z30control.thumbs.serial", qos: .utility)

    // v1.0.19：钉住刚拍的照片——拍后复查插进来的项目，在下一次目录刷新
    // （ICC 目录投递慢、新文件还没进目录）时会被整表替换冲掉，图库里
    // 就看不到刚拍的照片。钉住的项目在刷新后重新合并到列表最前面，
    // 直到它出现在目录里为止（最多钉 50 张）。
    private var pinnedCapturedItems: [CameraMediaItem] = []

    // v1.0.19：等句柄映射表建好的回调（批量删除要用映射表翻译句柄）。
    private var handleMapWaiters: [() -> Void] = []
    
    private var ptpClient: PtpIpClient { CameraConnectionService.shared.client }
    
    public init() {
        // 初始真实空状态，等待连接相机真实介质
        self.mediaItems = []
        self.stats = FastTransferStats()
    }
    
    // v1.0.39：新照片出现时的轻量观察者（拍后滤镜版保存用）。
    // Wi-Fi 的 ObjectAdded 事件、USB 拍后复查插进图库的新对象都走这里；
    // 只通知句柄，不下载、不改列表。观察者自己负责线程切换。
    private var objectAddedObservers: [UUID: (UInt32) -> Void] = [:]
    private let objectAddedObserversLock = NSLock()

    public func addObjectAddedObserver(_ observer: @escaping (UInt32) -> Void) -> UUID {
        objectAddedObserversLock.lock()
        defer { objectAddedObserversLock.unlock() }
        let id = UUID()
        objectAddedObservers[id] = observer
        return id
    }

    public func removeObjectAddedObserver(_ id: UUID) {
        objectAddedObserversLock.lock()
        defer { objectAddedObserversLock.unlock() }
        objectAddedObservers.removeValue(forKey: id)
    }

    private func notifyObjectAdded(_ handle: UInt32) {
        objectAddedObserversLock.lock()
        let observers = Array(objectAddedObservers.values)
        objectAddedObserversLock.unlock()
        for o in observers { o(handle) }
    }

    // MARK: - 捕获相机保护事件
    public func handlePtpEvent(eventCode: UInt16, objectId: UInt32) {
        // v1.0.39：先通知观察者（拍后滤镜版保存），不管自动速传开没开。
        if eventCode == PtpEventCode.objectAdded.rawValue {
            notifyObjectAdded(objectId)
        }
        guard isAutoTransferEnabled else { return }
        
        // 0x4007 (ObjectInfoChanged - 标记保护 🔒) 或 0x4002 (拍摄新照片)
        if eventCode == PtpEventCode.objectInfoChanged.rawValue || eventCode == PtpEventCode.objectAdded.rawValue {
            enqueueProtectedItem(objectId: objectId)
        }
    }
    
    // MARK: - 保护项入队 (防抖去重)
    private func enqueueProtectedItem(objectId: UInt32) {
        queueLock.lock()
        defer { queueLock.unlock() }
        
        guard !processedProtectedIDs.contains(objectId) else { return }
        processedProtectedIDs.insert(objectId)
        
        pendingDownloadQueue.append(objectId)
        
        DispatchQueue.main.async {
            self.stats.protectedCount += 1
            self.stats.pendingCount = self.pendingDownloadQueue.count
        }
        
        // 触发队列消费
        processNextInQueue()
    }
    
    // MARK: - 串行队列消费调度器
    private func processNextInQueue() {
        transferQueue.async { [weak self] in
            guard let self = self else { return }
            
            self.queueLock.lock()
            guard !self.isDownloadingActive, !self.pendingDownloadQueue.isEmpty else {
                self.queueLock.unlock()
                return
            }
            
            let nextId = self.pendingDownloadQueue.removeFirst()
            self.isDownloadingActive = true
            self.queueLock.unlock()
            
            DispatchQueue.main.async {
                self.stats.pendingCount = self.pendingDownloadQueue.count
                self.currentTransferFileName = self.fetchedItems.first(where: { $0.id == nextId })?.filename ?? "DSC_\(nextId).JPG"
            }
            
            // 执行单张下载任务
            self.downloadSingleObject(objectId: nextId) { success in
                self.queueLock.lock()
                self.isDownloadingActive = false
                self.queueLock.unlock()
                
                DispatchQueue.main.async {
                    if success {
                        self.stats.completedCount += 1
                        
                        if let idx = self.mediaItems.firstIndex(where: { $0.id == nextId }) {
                            self.mediaItems[idx].isProtected = true
                            self.mediaItems[idx].isDownloaded = true
                        }
                    } else {
                        self.stats.failedCount += 1
                    }
                }
                
                // 递归继续消费队列中的下一个任务，直至全部完成
                self.processNextInQueue()
            }
        }
    }
    
    // MARK: - 执行单张照片下载并安全存入系统相册
    private func downloadSingleObject(objectId: UInt32, completion: @escaping (Bool) -> Void) {
        let started = Date()
        ptpClient.getObject(handle: objectId) { [weak self] data in
            guard let self = self, let data = data else { completion(false); return }
            let filename = self.fetchedItems.first(where: { $0.id == objectId })?.filename ?? "DSC_\(objectId).JPG"
            self.saveDataToPhotosOrFiles(data, filename: filename) { outcome in
                let ok = outcome != .failed
                if ok {
                    let elapsed = Date().timeIntervalSince(started)
                    if elapsed > 0 {
                        let mbps = Double(data.count) / elapsed / 1_000_000
                        DispatchQueue.main.async { self.currentTransferSpeedMBps = mbps }
                    }
                }
                completion(ok)
            }
        }
    }
    
    /// 图库详情页“保存原图”调用：真实从相机下载并存入相册/文稿
    /// v1.0.17：取一张图库项目的原图数据（JPEG/NEF/视频都原样返回）。
    /// USB：先走 ICC 下载；ICC 下不来（-9934）就按句柄走 PTP GetObject
    /// （句柄优先用项目自带的，没有就查文件名→句柄映射表）。
    /// Wi-Fi：直接 PTP GetObject。任何路都保证调一次 completion。
    public func downloadOriginalData(item: CameraMediaItem, completion: @escaping (Data?) -> Void) {
        if let usbName = item.usbFilename {
            UsbCameraManager.shared.downloadUSBFile(named: usbName) { [weak self] data in
                guard let self = self else { completion(nil); return }
                if let data = data { completion(data); return }
                let handle = item.ptpHandle ?? self.filenameHandleMap[item.filename]
                guard let handle = handle else { completion(nil); return }
                UsbCameraManager.shared.downloadRawObjectData(handle: handle, filename: item.filename) { raw in
                    completion(raw)
                }
            }
            return
        }
        ptpClient.getObject(handle: item.id) { data in
            completion(data)
        }
    }

    public func downloadAndSaveToPhotos(item: CameraMediaItem, completion: @escaping (PhotoSaveOutcome) -> Void) {
        // v1.0.17：下载收敛到 downloadOriginalData。之前这里 ICC 失败且
        // 项目没句柄时直接没了下文，completion 永远不调，详情页按钮
        // “正在从相机下载…”转到天荒地老。现在任何结果都有答复。
        downloadOriginalData(item: item) { [weak self] data in
            guard let self = self, let data = data else { completion(.failed); return }
            self.saveDataToPhotosOrFiles(data, filename: item.filename) { outcome in
                if outcome != .failed {
                    DispatchQueue.main.async {
                        if let idx = self.mediaItems.firstIndex(where: { $0.id == item.id }) {
                            self.mediaItems[idx].isDownloaded = true
                        }
                        self.stats.completedCount += 1
                    }
                }
                completion(outcome)
            }
        }
    }

    /// v1.0.18：拍完照直接进图库——速传删了，成片不再先下载再进速传，
    /// 而是查到新文件就直接插进图库列表最前面（文件名去重，重复的不插）。
    /// 插进来的项目和 ICC 目录列出来的一样用文件名哈希做 id，目录刷新
    /// 后两者是同一张，不会重复；缩略图靠句柄（有就直接取，没句柄就等映射表）。
    public func insertCapturedItem(filename: String, sizeBytes: UInt64, ptpHandle: UInt32? = nil, usbFilename: String? = nil) {
        let ext = (filename as NSString).pathExtension.lowercased()
        let item = CameraMediaItem(
            id: UInt32(truncatingIfNeeded: filename.hashValue),
            filename: filename,
            sizeBytes: sizeBytes,
            format: Self.format(for: ext),
            captureDate: Date(),
            usbFilename: usbFilename ?? filename,
            ptpHandle: ptpHandle
        )
        DispatchQueue.main.async {
            guard !self.fetchedItems.contains(where: { $0.filename == filename }) else { return }
            self.fetchedItems.insert(item, at: 0)
            self.mediaItems.insert(item, at: 0)
            self.stats.indexedTotalFiles = self.fetchedItems.count
            // v1.0.39：USB 拍后复查插进来的新对象也通知观察者（拍后滤镜版保存认新照片用）。
            if let handle = ptpHandle { self.notifyObjectAdded(handle) }
            // v1.0.19：钉住刚拍的照片，防下一次目录刷新把它冲掉。
            if !self.pinnedCapturedItems.contains(where: { $0.filename == filename }) {
                self.pinnedCapturedItems.insert(item, at: 0)
                if self.pinnedCapturedItems.count > 50 { self.pinnedCapturedItems.removeLast() }
            }
        }
    }

    /// v1.0.19：目录刷新时把钉住的刚拍照片合并回列表最前面（目录里还没
    /// 有它才补）；已经进目录的就不再钉住。调用方都在主线程。
    private func mergePinned(into ordered: [CameraMediaItem]) -> [CameraMediaItem] {
        let missing = pinnedCapturedItems.filter { p in
            !ordered.contains(where: { $0.filename == p.filename })
        }
        pinnedCapturedItems.removeAll { p in
            ordered.contains(where: { $0.filename == p.filename })
        }
        return missing + ordered
    }

    /// v1.0.18：批量保存（图库多选）。一张一张串行下，防 PTP 拥塞；
    /// 每下一张调一次 progress（已下张数/总数），最后调 completion（成功张数/总数）。
    public func saveItems(_ items: [CameraMediaItem], progress: @escaping (Int, Int) -> Void, completion: @escaping (_ succeeded: Int, _ documents: Int, _ total: Int) -> Void) {
        var succeeded = 0
        var documents = 0
        func next(_ index: Int) {
            guard index < items.count else { completion(succeeded, documents, items.count); return }
            progress(index + 1, items.count)
            downloadAndSaveToPhotos(item: items[index]) { outcome in
                if outcome != .failed {
                    succeeded += 1
                    if outcome == .documents { documents += 1 }
                }
                next(index + 1)
            }
        }
        next(0)
    }

    /// v1.0.18：批量取原图数据（图库多选分享）。串行下，下不到的跳过，
    /// 最后一起调 completion。
    public func downloadItemsData(_ items: [CameraMediaItem], completion: @escaping ([(filename: String, data: Data)]) -> Void) {
        var results: [(filename: String, data: Data)] = []
        func next(_ index: Int) {
            guard index < items.count else { completion(results); return }
            downloadOriginalData(item: items[index]) { data in
                if let data = data { results.append((filename: items[index].filename, data: data)) }
                next(index + 1)
            }
        }
        next(0)
    }

    /// v1.0.19：批量删除机内照片（图库多选）。一张一张串行删，防 PTP 拥塞；
    /// 每删一张调一次 progress（已删张数/总数），最后调 completion（成功张数/总数）。
    /// 删掉的立刻从列表、缩略图缓存和已拍钉住列表里去掉。句柄优先用项目
    /// 自带的，没有就查文件名→句柄映射表；映射表还没建好就等它建好再删
    /// （建表只跑一次，不会每张都等）。
    public func deleteItems(_ items: [CameraMediaItem], progress: @escaping (Int, Int) -> Void, completion: @escaping (Int, Int) -> Void) {
        let needsMap = items.contains { $0.ptpHandle == nil && filenameHandleMap[$0.filename] == nil }
        if needsMap && UsbCameraManager.shared.isUsbConnected {
            handleMapWaiters.append { [weak self] in
                guard let self = self else { return }
                self.deleteItemsResolved(items, progress: progress, completion: completion)
            }
            ensureFilenameHandleMap()
            return
        }
        deleteItemsResolved(items, progress: progress, completion: completion)
    }

    private func deleteItemsResolved(_ items: [CameraMediaItem], progress: @escaping (Int, Int) -> Void, completion: @escaping (Int, Int) -> Void) {
        var succeeded = 0
        func next(_ index: Int) {
            guard index < items.count else { completion(succeeded, items.count); return }
            progress(index + 1, items.count)
            let item = items[index]
            deleteOne(item) { ok in
                if ok {
                    succeeded += 1
                    DispatchQueue.main.async {
                        self.mediaItems.removeAll { $0.filename == item.filename }
                        self.fetchedItems.removeAll { $0.filename == item.filename }
                        self.thumbCache.removeValue(forKey: item.id)
                        self.pinnedCapturedItems.removeAll { $0.filename == item.filename }
                        self.stats.indexedTotalFiles = self.fetchedItems.count
                    }
                }
                next(index + 1)
            }
        }
        next(0)
    }

    private func deleteOne(_ item: CameraMediaItem, completion: @escaping (Bool) -> Void) {
        if UsbCameraManager.shared.isUsbConnected {
            guard let handle = item.ptpHandle ?? filenameHandleMap[item.filename] else {
                completion(false)
                return
            }
            UsbCameraManager.shared.deleteObject(handle: handle, completion: completion)
            return
        }
        // Wi-Fi：句柄就是 PTP 列卡时的 id（映射表兜底）
        let handle = item.ptpHandle ?? filenameHandleMap[item.filename] ?? item.id
        ptpClient.deleteObject(handle: handle) { ok, _ in completion(ok) }
    }
    
    /// v1.0.39：拍后滤镜版保存用——把已渲染好的图片数据存进系统相册，
    /// 复用图库批量保存同一条存相册通道（PHPhotoLibrary）。
    public func saveImageDataToPhotos(_ data: Data, filename: String, completion: @escaping (Bool) -> Void) {
        saveDataToPhotosOrFiles(data, filename: filename) { outcome in
            completion(outcome == .photos)
        }
    }

    /// v1.0.41：保存结果——进了系统相册 / 相册拒收后存到 App 文稿目录 / 彻底失败。
    /// NEF 走相册 fileURL 通道；相册不认才走文稿目录兜底，调用方按 .documents 提示用户。
    /// 必须是 public：downloadAndSaveToPhotos 是公开方法，参数不能用内部类型。
    public enum PhotoSaveOutcome {
        case photos
        case documents
        case failed
    }

    /// v1.0.41：JPEG/视频直接存入系统相册；NEF 用 fileURL 通道以 RAW 原样存入
    /// 相册（iOS 27 官方支持 Z30 的 NEF，相册能存能显示），相册拒收才退回 App
    /// 文稿目录。成败以 performChanges 回调为准。
    private func saveDataToPhotosOrFiles(_ data: Data, filename: String, completion: @escaping (PhotoSaveOutcome) -> Void) {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ext == "nef" {
            saveNEFToPhotos(data, filename: filename, completion: completion)
            return
        }
        let isVideo = (ext == "mov" || ext == "mp4")
        PHPhotoLibrary.shared().performChanges({
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: isVideo ? .video : .photo, data: data, options: nil)
        }) { success, _ in
            completion(success ? .photos : .failed)
        }
    }

    /// v1.0.41：NEF 进相册——先写临时 .NEF 文件，再用 fileURL 通道加为 .photo
    /// 资源。相册不认（performChanges 回 false）就退回文稿目录。临时文件在回调里删掉。
    private func saveNEFToPhotos(_ data: Data, filename: String, completion: @escaping (PhotoSaveOutcome) -> Void) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("NEF")
        do {
            try data.write(to: tempURL)
        } catch {
            completion(saveToDocuments(data, filename: filename) ? .documents : .failed)
            return
        }
        PHPhotoLibrary.shared().performChanges({
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .photo, fileURL: tempURL, options: nil)
        }) { [weak self] success, _ in
            try? FileManager.default.removeItem(at: tempURL)
            guard let self = self else {
                // 服务是单例，正常走不到这里；走到了也按失败报，不谎报成功。
                completion(.failed)
                return
            }
            if success {
                completion(.photos)
                return
            }
            completion(self.saveToDocuments(data, filename: filename) ? .documents : .failed)
        }
    }

    /// v1.0.41：文稿目录兜底——只有相册拒收 NEF 时才走这里。
    private func saveToDocuments(_ data: Data, filename: String) -> Bool {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        do {
            try data.write(to: dir.appendingPathComponent(filename))
            return true
        } catch {
            return false
        }
    }
    
    // MARK: - 从相机拉取文件索引（真实 PTP 调用）
    
    /// 供连接成功后与图库页主动调用：刷新相机卡内文件列表
    public func refreshIndexFromCamera() {
        // v1.0.4：USB 下图库之前永远 0 张——它只走 Wi-Fi PTP/IP。
        // USB 时直接用 ImageCaptureCore 的卡目录。
        if UsbCameraManager.shared.isUsbConnected {
            refreshFromUSB()
            return
        }
        fetchAllObjectHandles()
    }

    /// USB：把 ImageCaptureCore 的卡目录映射成图库列表
    public func refreshFromUSB() {
        let files = UsbCameraManager.shared.usbMediaFiles
        // v1.0.14：ICC 目录还没到（刚连上、目录投递慢）时，图库之前直接显示
        // 0 张。目录为空就改走 PTP 直接列卡，不用等目录。
        guard !files.isEmpty else {
            refreshFromUSBViaPTP()
            return
        }
        // v1.0.17：ICC 列出来的项目没有 PTP 句柄，缩略图和下载兜底都得靠
        // 文件名→句柄映射表。后台建表，不堵列表显示。
        ensureFilenameHandleMap()
        let items: [CameraMediaItem] = files.map { file in
            let name = file.name ?? "DSC_NEW.JPG"
            let ext = (name as NSString).pathExtension.lowercased()
            return CameraMediaItem(
                id: UInt32(truncatingIfNeeded: name.hashValue),
                filename: name,
                sizeBytes: UInt64(file.fileSize),
                format: Self.format(for: ext),
                captureDate: file.creationDate ?? Date(),
                isProtected: false,
                usbFilename: name
            )
        }
        // 文件名 DSC_xxxx 递增即拍摄顺序，倒序后最新在前
        let ordered = items.sorted(by: { $0.filename > $1.filename })
        DispatchQueue.main.async {
            // v1.0.19：钉住的刚拍照片合并回来（目录投递慢时它还没进目录）。
            let merged = self.mergePinned(into: ordered)
            self.fetchedItems = merged
            self.isSyncingIndex = false
            self.stats.indexedTotalFiles = merged.count
            self.currentPage = 0
            self.hasMorePages = true
            self.mediaItems.removeAll()
            self.loadNextPage()
        }
    }

    /// USB 图库兜底：ICC 目录为空时，用 PTP 直接列卡里的文件。
    /// 这里的 item.id 就是 PTP 对象句柄，下载时 ICC 找不到就走 PTP 取原图。
    private func refreshFromUSBViaPTP() {
        guard !isSyncingIndex else { return }
        isSyncingIndex = true
        UsbCameraManager.shared.fetchCardItemsViaPTP { [weak self] entries in
            guard let self = self else { return }
            let items: [CameraMediaItem] = entries.map { e in
                let ext = (e.filename as NSString).pathExtension.lowercased()
                return CameraMediaItem(
                    id: e.handle,
                    filename: e.filename,
                    sizeBytes: e.sizeBytes,
                    format: Self.format(for: ext),
                    captureDate: Date(),
                    isProtected: false,
                    usbFilename: e.filename,
                    ptpHandle: e.handle
                )
            }
            DispatchQueue.main.async {
                // v1.0.19：钉住的刚拍照片合并回来（PTP 列卡还没看到它时）。
                let merged = self.mergePinned(into: items)
                self.fetchedItems = merged
                self.isSyncingIndex = false
                self.stats.indexedTotalFiles = merged.count
                self.currentPage = 0
                self.hasMorePages = true
                self.mediaItems.removeAll()
                self.loadNextPage()
            }
        }
    }

    /// v1.0.17：后台建文件名→句柄映射表（卡里最新 1000 个对象）。
    /// 一次建表，多处用：缩略图、图库下载兜底。建表时不堵界面；
    /// 建好后把等映射表的缩略图请求一起放掉。
    public func ensureFilenameHandleMap() {
        guard UsbCameraManager.shared.isUsbConnected else { return }
        guard !handleMapLoading else { return }
        handleMapLoading = true
        UsbCameraManager.shared.fetchCardItemsViaPTP(limit: 1000) { [weak self] entries in
            guard let self = self else { return }
            var map: [String: UInt32] = [:]
            for e in entries { map[e.filename] = e.handle }
            DispatchQueue.main.async {
                self.filenameHandleMap = map
                self.handleMapLoading = false
                // v1.0.19：等映射表的批量删除一起放掉。
                let waiters = self.handleMapWaiters
                self.handleMapWaiters = []
                for w in waiters { w() }
                let pending = self.thumbPending
                self.thumbPending = []
                for p in pending { self.thumbnail(for: p.item, completion: p.completion) }
            }
        }
    }

    /// v1.0.17：取一张图库项目的缩略图数据（懒加载，格子露出来时才取）。
    /// 有句柄的直接取；ICC 项目没句柄就等映射表建好再按文件名翻译；
    /// 映射表还在建就先挂起，建好后统一放掉。结果走缓存，同一张不重复取。
    /// v1.0.19：修了两个让格子永久占位图的 bug——(1) 挂起的请求在映射表
    /// 建好后重跑时被 thumbInFlight 挡住（挂起前没摘掉），completion 永远
    /// 不调，上面几行就一直是占位图，下面滚动后才出现的格子反而能显示；
    /// (2) 同一张图第二个来取的直接被丢掉，现在排队等第一个的结果。
    public func thumbnail(for item: CameraMediaItem, completion: @escaping (Data?) -> Void) {
        if let cached = thumbCache[item.id] { completion(cached); return }
        if thumbInFlight.contains(item.id) {
            thumbWaiters[item.id, default: []].append(completion)
            return
        }
        thumbInFlight.insert(item.id)
        let finish: (Data?) -> Void = { [weak self] data in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.thumbInFlight.remove(item.id)
                if let data = data { self.thumbCache[item.id] = data }
                completion(data)
                let waiters = self.thumbWaiters.removeValue(forKey: item.id) ?? []
                for w in waiters { w(data) }
            }
        }
        let fetch: (UInt32) -> Void = { [weak self] handle in
            guard let self = self else { return }
            self.thumbQueue.async {
                UsbCameraManager.shared.fetchThumbnailData(handle: handle) { data in
                    finish(data)
                }
            }
        }
        if let handle = item.ptpHandle { fetch(handle); return }
        if let handle = filenameHandleMap[item.filename] { fetch(handle); return }
        guard UsbCameraManager.shared.isUsbConnected else {
            finish(nil)
            return
        }
        // 挂起前先把 inFlight 摘掉，不然映射表建好后重跑会被挡住。
        thumbInFlight.remove(item.id)
        thumbPending.append((item: item, completion: completion))
        ensureFilenameHandleMap()
    }

    private static func format(for ext: String) -> MediaFormatType {
        switch ext {
        case "nef": return .rawNEF
        case "mov": return .videoMOV
        case "mp4": return .videoMP4
        default: return .jpeg
        }
    }

    /// 读存储卡容量与电量（USB 与 Wi-Fi 各走各的真读，读不到就保持未知、不编数）
    public func refreshStorageFromCamera() {
        if UsbCameraManager.shared.isUsbConnected {
            UsbCameraManager.shared.refreshStorageInfo()
            UsbCameraManager.shared.refreshBatteryLevel()
            return
        }
        guard ptpClient.isSessionOpen else { return }
        ptpClient.getStorageIDs { [weak self] ids in
            guard let self = self, let first = ids.first else { return }
            self.ptpClient.getStorageInfo(storageID: first) { info in
                guard let info = info else { return }
                let state = CameraConnectionService.shared.cameraState
                DispatchQueue.main.async {
                    state.cardTotalGB = Double(info.maxCapacity) / 1_000_000_000
                    state.cardUsedGB = Double(info.maxCapacity - info.freeBytes) / 1_000_000_000
                    state.remainingShots = info.freeImages == 0xFFFFFFFF
                        ? Int(info.freeBytes / 25_000_000)
                        : Int(info.freeImages)
                    state.storageKnown = true
                }
            }
        }
        ptpClient.getDevicePropValue(code: 0x5001) { data in
            guard let data = data, let first = data.first else { return }
            let state = CameraConnectionService.shared.cameraState
            DispatchQueue.main.async {
                state.batteryPercentage = Int(first)
                state.batteryKnown = true
            }
        }
    }
    
    /// 初始化从相机拉取对象句柄列表 (倒序排序，最新照片在前)
    public func fetchAllObjectHandles(completion: @escaping (Int) -> Void = { _ in }) {
        guard !isSyncingIndex else { return }
        guard ptpClient.isSessionOpen else { completion(0); return }
        isSyncingIndex = true
        ptpClient.getStorageIDs { [weak self] storageIDs in
            guard let self = self else { return }
            let storageID = storageIDs.first ?? 0xFFFFFFFF
            self.ptpClient.getObjectHandles(storageID: storageID) { handles in
                // PTP 句柄按拍摄顺序递增，倒序后最新照片在前
                let ordered = handles.sorted(by: >)
                self.allRemoteHandles = ordered
                self.fetchInfoSequentially(handles: ordered, index: 0, accumulated: []) { items in
                    DispatchQueue.main.async {
                        // v1.0.19：钉住的刚拍照片合并回来。
                        let merged = self.mergePinned(into: items)
                        self.fetchedItems = merged
                        self.isSyncingIndex = false
                        self.stats.indexedTotalFiles = ordered.count
                        self.currentPage = 0
                        self.hasMorePages = true
                        self.mediaItems.removeAll()
                        self.loadNextPage()
                        completion(ordered.count)
                    }
                }
            }
        }
    }
    
    /// 逐个串行拉取 GetObjectInfo（刻意串行，避免 DeviceBusy）
    private func fetchInfoSequentially(handles: [UInt32], index: Int, accumulated: [CameraMediaItem], done: @escaping ([CameraMediaItem]) -> Void) {
        guard index < handles.count else { done(accumulated); return }
        ptpClient.getObjectInfo(handle: handles[index]) { [weak self] info in
            guard let self = self else { return }
            var next = accumulated
            if let info = info { next.append(Self.makeItem(from: info)) }
            self.fetchInfoSequentially(handles: handles, index: index + 1, accumulated: next, done: done)
        }
    }
    
    private static func makeItem(from info: PtpObjectInfo) -> CameraMediaItem {
        let ext = (info.filename as NSString).pathExtension.lowercased()
        return CameraMediaItem(
            id: info.handle,
            filename: info.filename,
            sizeBytes: info.sizeBytes,
            format: Self.format(for: ext),
            captureDate: info.captureDate ?? Date(),
            isProtected: info.protectionStatus != 0,
            thumbData: nil,
            isDownloaded: false
        )
    }
    
    // MARK: - v1.0.6：图库一次上全部（之前每页只上 30 张，又没有任何地方翻页，
    // 图库永远只看到前 30 张。列表本身只是文件名/大小/日期，全部放内存没压力；
    // 视图是 LazyVGrid/LazyVStack，只渲染看得见的行，不会卡）
    @Published public var hasMorePages: Bool = true
    @Published public var isLoadingMore: Bool = false
    private var allRemoteHandles: [UInt32] = []
    private var currentPage: Int = 0

    /// 上全部剩余项（不再按 30 张分页）
    public func loadNextPage() {
        guard !isLoadingMore, hasMorePages else { return }
        isLoadingMore = true

        let remaining = Array(fetchedItems.dropFirst(mediaItems.count))
        guard !remaining.isEmpty else {
            hasMorePages = false
            isLoadingMore = false
            return
        }

        DispatchQueue.main.async {
            self.mediaItems.append(contentsOf: remaining)
            self.currentPage += 1
            self.isLoadingMore = false
            self.hasMorePages = false
        }
    }
}

// MARK: - LUT 深探针（只读，v1.0.44）

/// 一次只读深探针的结构化结果：界面靠 filenames 填充槽位，靠 deepReport 展示详情。
public struct LutProbeResult {
    public var transport: String          // "USB" / "Wi-Fi" / ""
    public var objectCount: Int
    public var filenames: [String]
    public var errorMessage: String?
    public var deepReport: String = ""
    public var report: String {
        if !deepReport.isEmpty { return deepReport }
        if let errorMessage = errorMessage { return errorMessage }
        let upper = filenames.map { $0.uppercased() }
        let yf4 = upper.filter { $0.hasSuffix(".YF4") }
        let folders = upper.filter { ["Z30", "LUT", "NP3", "DCIM"].contains($0) }
        var lines = ["\(transport) 只读探针：共看到 \(objectCount) 个对象。"]
        lines.append("文件夹名：\(folders.isEmpty ? "没看到 Z30/LUT/NP3/DCIM" : folders.joined(separator: "、"))")
        lines.append(".YF4 文件：\(yf4.isEmpty ? "没看到" : yf4.prefix(20).joined(separator: "、"))")
        if yf4.isEmpty && folders.isEmpty {
            lines.append("结论：标准 PTP 枚举不露 Z30 文件夹；下一步需写入测试或 WonderLantern 侧支持。")
        } else {
            lines.append("结论：PTP 能看到相关对象，下一版可做小文件写入验证。")
        }
        return lines.joined(separator: "\n")
    }
}

private struct DeepProbeObject {
    var handle: UInt32
    var storageID: UInt32
    var format: UInt16
    var protection: UInt16
    var compressedSize: UInt32
    var parentObject: UInt32
    var associationType: UInt16
    var associationDesc: UInt32
    var filename: String
    var captureDate: String
    var modificationDate: String
    var isFolder: Bool { format == 0x3001 || associationType != 0 }
}

/// v1.0.44 深探针执行器。只发只读操作码：
/// GetDeviceInfo 0x1001 / GetStorageIDs 0x1004 / GetStorageInfo 0x1005 /
/// GetObjectHandles 0x1007 / GetObjectInfo 0x1008。
/// 绝不上传、删除或写相机。PTP 单事务，全部串行。
private final class DeepLutProbeRunner {
    typealias RawCommand = (UInt16, [UInt32], @escaping (Data?, UInt16?, String) -> Void) -> Void

    private let transport: String
    private let raw: RawCommand
    private var completion: ((LutProbeResult) -> Void)?

    private var deviceLines: [String] = []
    private var storageLines: [String] = []
    private var variantLines: [String] = []
    private var walkLines: [String] = []
    private var storageIDs: [UInt32] = []
    private var orderedHandles: [UInt32] = []
    private var seenHandles = Set<UInt32>()
    private var handleStorage: [UInt32: UInt32] = [:]
    private var objects: [UInt32: DeepProbeObject] = [:]
    private var infoReads = 0
    private var infoTruncated = false
    private var folderQueue: [DeepProbeObject] = []
    private var queuedFolders = Set<UInt32>()
    private var visitedFolders = Set<UInt32>()

    init(transport: String, raw: @escaping RawCommand) {
        self.transport = transport
        self.raw = raw
    }

    func start(completion: @escaping (LutProbeResult) -> Void) {
        self.completion = completion
        readDeviceInfo { [weak self] in
            self?.readStorageIDs()
        }
    }

    // MARK: 步骤 1：GetDeviceInfo
    private func readDeviceInfo(done: @escaping () -> Void) {
        raw(0x1001, []) { [weak self] data, code, diag in
            guard let self = self else { done(); return }
            self.deviceLines.append("GetDeviceInfo 0x1001：响应 \(Self.codeText(code))，数据 \(data?.count ?? 0) 字节（\(diag)）")
            if let data = data, let parsed = Self.parseDeviceInfo(data) {
                self.deviceLines.append(contentsOf: parsed)
            } else {
                self.deviceLines.append("DeviceInfo 数据集解析失败（可能为空或布局不同）。")
            }
            done()
        }
    }

    // MARK: 步骤 2：GetStorageIDs + GetStorageInfo
    private func readStorageIDs() {
        raw(0x1004, []) { [weak self] data, code, diag in
            guard let self = self else { return }
            self.storageIDs = data.map { Self.parseUInt32Array($0) } ?? []
            self.storageLines.append("GetStorageIDs 0x1004：响应 \(Self.codeText(code))，存储 \(self.storageIDs.count) 个：\(self.storageIDs.map { Self.hex32($0) }.joined(separator: "、"))（\(diag)）")
            self.readStorageInfos(index: 0)
        }
    }

    private func readStorageInfos(index: Int) {
        guard index < storageIDs.count else { runVariants(); return }
        let storage = storageIDs[index]
        raw(0x1005, [storage]) { [weak self] data, code, diag in
            guard let self = self else { return }
            var line = "GetStorageInfo \(Self.hex32(storage))：响应 \(Self.codeText(code))，数据 \(data?.count ?? 0) 字节"
            if let data = data, let info = Self.parseStorageInfo(data) { line += "；\(info)" }
            line += "（\(diag)）"
            self.storageLines.append(line)
            self.readStorageInfos(index: index + 1)
        }
    }

    // MARK: 步骤 3：GetObjectHandles 四种变体（每存储）
    private func runVariants() {
        var tasks: [(storage: UInt32, format: UInt32, parent: UInt32)] = []
        for storage in storageIDs {
            tasks.append((storage, 0, 0))
            tasks.append((storage, 0, 0xFFFFFFFF))
            tasks.append((storage, 0x3001, 0))
            tasks.append((storage, 0x3001, 0xFFFFFFFF))
        }
        if tasks.isEmpty {
            variantLines.append("没有可枚举的存储，跳过 GetObjectHandles 变体。")
            finish()
            return
        }
        runVariant(tasks: tasks, index: 0)
    }

    private func runVariant(tasks: [(storage: UInt32, format: UInt32, parent: UInt32)], index: Int) {
        guard index < tasks.count else {
            readObjectInfos(handles: orderedHandles, index: 0) { [weak self] in
                guard let self = self else { return }
                self.enqueueFolders(from: Array(self.objects.values))
                self.walkFolders()
            }
            return
        }
        let task = tasks[index]
        raw(0x1007, [task.storage, task.format, task.parent]) { [weak self] data, code, diag in
            guard let self = self else { return }
            let handles = data.map { Self.parseUInt32Array($0) } ?? []
            let newCount = handles.filter { !self.seenHandles.contains($0) }.count
            for handle in handles { self.remember(handle: handle, storage: task.storage) }
            self.variantLines.append("GetObjectHandles storage=\(Self.hex32(task.storage)) format=\(Self.hex32(task.format)) parent=\(Self.hex32(task.parent))：响应 \(Self.codeText(code))，句柄 \(handles.count) 个（新增 \(newCount)）（\(diag)）")
            self.runVariant(tasks: tasks, index: index + 1)
        }
    }

    private func remember(handle: UInt32, storage: UInt32) {
        if handleStorage[handle] == nil { handleStorage[handle] = storage }
        if !seenHandles.contains(handle) {
            seenHandles.insert(handle)
            orderedHandles.append(handle)
        }
    }

    // MARK: 步骤 4：逐个 GetObjectInfo（总上限 2000）
    private func readObjectInfos(handles: [UInt32], index: Int, done: @escaping () -> Void) {
        guard index < handles.count else { done(); return }
        let handle = handles[index]
        if objects[handle] != nil {
            readObjectInfos(handles: handles, index: index + 1, done: done)
            return
        }
        guard infoReads < 2000 else {
            infoTruncated = true
            done()
            return
        }
        infoReads += 1
        raw(0x1008, [handle]) { [weak self] data, code, _ in
            guard let self = self else { done(); return }
            if let data = data, code == 0x2001 || code == nil,
               let object = Self.parseObjectInfo(data, handle: handle,
                                                 fallbackStorage: self.handleStorage[handle] ?? 0) {
                self.objects[handle] = object
            }
            self.readObjectInfos(handles: handles, index: index + 1, done: done)
        }
    }

    // MARK: 步骤 5：文件夹父目录遍历（最多 64 个文件夹）
    private func enqueueFolders(from list: [DeepProbeObject]) {
        for object in list where object.isFolder && !queuedFolders.contains(object.handle)
            && !visitedFolders.contains(object.handle) {
            queuedFolders.insert(object.handle)
            folderQueue.append(object)
        }
    }

    private func walkFolders() {
        guard visitedFolders.count < 64, !folderQueue.isEmpty else {
            if !folderQueue.isEmpty {
                walkLines.append("文件夹遍历达到 64 个上限，剩余 \(folderQueue.count) 个未走。")
            }
            finish()
            return
        }
        let folder = folderQueue.removeFirst()
        queuedFolders.remove(folder.handle)
        visitedFolders.insert(folder.handle)
        let storage = folder.storageID != 0 ? folder.storageID : (handleStorage[folder.handle] ?? storageIDs.first ?? 0)
        raw(0x1007, [storage, 0, folder.handle]) { [weak self] data, code, diag in
            guard let self = self else { return }
            let handles = data.map { Self.parseUInt32Array($0) } ?? []
            let newHandles = handles.filter { !self.seenHandles.contains($0) }
            for handle in handles { self.remember(handle: handle, storage: storage) }
            self.walkLines.append("遍历文件夹 \(folder.filename) handle=\(Self.hex32(folder.handle)) parent=\(Self.hex32(folder.parentObject)) storage=\(Self.hex32(storage))：GetObjectHandles(format=0,parent=handle) 响应 \(Self.codeText(code))，子对象 \(handles.count) 个（新增 \(newHandles.count)）（\(diag)）")
            self.readObjectInfos(handles: handles, index: 0) { [weak self] in
                guard let self = self else { return }
                self.enqueueFolders(from: handles.compactMap { self.objects[$0] })
                self.walkFolders()
            }
        }
    }

    // MARK: 报告
    private func finish() {
        let sorted = objects.values.sorted { $0.handle < $1.handle }
        let filenames = sorted.map { $0.filename }
        let folders = sorted.filter { $0.isFolder }
        let yf4 = sorted.filter { $0.filename.uppercased().hasSuffix(".YF4") }
        let interesting = sorted.filter { object in
            let upper = object.filename.uppercased()
            return upper.contains("YF4") || upper.contains("Z30") || upper.contains("LUT")
                || upper.contains("NP3") || upper.contains("DCIM")
        }
        let mediaExtensions: Set<String> = ["JPG", "JPEG", "NEF", "MOV", "MP4"]
        let nonMedia = sorted.filter { object in
            if object.isFolder { return false }
            let ext = (object.filename as NSString).pathExtension.uppercased()
            return !mediaExtensions.contains(ext)
        }
        var extCounts: [String: Int] = [:]
        var formatCounts: [UInt16: Int] = [:]
        for object in sorted {
            let ext = (object.filename as NSString).pathExtension.uppercased()
            extCounts[ext.isEmpty ? "(无扩展名)" : ext, default: 0] += 1
            formatCounts[object.format, default: 0] += 1
        }

        var lines: [String] = []
        lines.append("Z30Control LUT 深探针报告（只读）")
        lines.append("传输：\(transport)；唯一句柄 \(orderedHandles.count) 个；ObjectInfo 成功解析 \(sorted.count) 个（读取 \(infoReads) 次，上限 2000\(infoTruncated ? "，已截断" : "")）。")
        lines.append("")
        lines.append("[DeviceInfo]")
        lines.append(contentsOf: deviceLines)
        lines.append("")
        lines.append("[Storage]")
        lines.append(contentsOf: storageLines)
        lines.append("")
        lines.append("[GetObjectHandles 变体]")
        lines.append(contentsOf: variantLines)
        lines.append("")
        lines.append("[文件夹遍历]")
        lines.append(contentsOf: walkLines.isEmpty ? ["没有发现 Association/文件夹对象，未能遍历父目录。"] : walkLines)
        lines.append("")
        lines.append("[对象概况]")
        lines.append("扩展名统计：\(extCounts.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: "、"))")
        lines.append("ObjectFormat 统计：\(formatCounts.sorted { $0.key < $1.key }.map { "\(Self.hex16($0.key))×\($0.value)" }.joined(separator: "、"))")
        lines.append("文件夹/Association \(folders.count) 个：")
        lines.append(contentsOf: folders.prefix(100).map { Self.objectLine($0) })
        if folders.count > 100 { lines.append("…文件夹只列前 100 个。") }
        lines.append("非 JPG/NEF/MOV/MP4 文件 \(nonMedia.count) 个：")
        lines.append(contentsOf: nonMedia.prefix(100).map { Self.objectLine($0) })
        if nonMedia.count > 100 { lines.append("…非媒体文件只列前 100 个。") }
        lines.append("含 YF4/Z30/LUT/NP3/DCIM 的名字 \(interesting.count) 个：")
        lines.append(contentsOf: interesting.prefix(100).map { Self.objectLine($0) })
        if interesting.count > 100 { lines.append("…相关名字只列前 100 个。") }
        lines.append("")
        if !yf4.isEmpty {
            lines.append("结论：PTP 能看到 .YF4（\(yf4.count) 个），槽位已按文件名填充；下一版可做小文件写入验证。")
        } else if !folders.isEmpty {
            lines.append("结论：PTP 能看到文件夹/Association，但本次枚举没看到 .YF4；下一步需写入测试或 WonderLantern 侧支持。")
        } else {
            lines.append("结论：标准 PTP 枚举不露 Z30 文件夹；下一步需写入测试或 WonderLantern 侧支持。")
        }
        lines.append("说明：本探针只读，未上传、未删除、未写相机。")

        completion?(LutProbeResult(transport: transport, objectCount: orderedHandles.count,
                                   filenames: filenames, errorMessage: nil,
                                   deepReport: lines.joined(separator: "\n")))
        completion = nil
    }

    private static func objectLine(_ object: DeepProbeObject) -> String {
        var line = "- \(object.filename) handle=\(hex32(object.handle)) parent=\(hex32(object.parentObject)) storage=\(hex32(object.storageID)) format=\(hex16(object.format)) protection=\(object.protection) size=\(object.compressedSize) associationType=\(object.associationType) associationDesc=\(hex32(object.associationDesc))"
        if !object.captureDate.isEmpty { line += " capture=\(object.captureDate)" }
        if !object.modificationDate.isEmpty { line += " modified=\(object.modificationDate)" }
        return line
    }

    // MARK: 解析工具
    private static func hex16(_ value: UInt16) -> String { String(format: "0x%04X", value) }
    private static func hex32(_ value: UInt32) -> String { String(format: "0x%08X", value) }
    private static func codeText(_ code: UInt16?) -> String {
        guard let code = code else { return "无响应码" }
        return hex16(code) + (code == 0x2001 ? " OK" : "")
    }
    private static func u16(_ data: Data, _ offset: Int) -> UInt16? {
        guard offset + 2 <= data.count else { return nil }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }
    private static func u32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        return UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }
    private static func u64(_ data: Data, _ offset: Int) -> UInt64? {
        guard offset + 8 <= data.count else { return nil }
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(data[offset + i]) << (8 * i) }
        return value
    }
    private static func ptpString(_ data: Data, _ offset: Int) -> (String, Int)? {
        guard offset < data.count else { return nil }
        let count = Int(data[offset])
        if count == 0 { return ("", offset + 1) }
        let bytes = count * 2
        guard offset + 1 + bytes <= data.count else { return nil }
        let raw = data.subdata(in: (offset + 1)..<(offset + 1 + bytes))
        guard let text = String(data: raw, encoding: .utf16LittleEndian) else { return nil }
        return (text.trimmingCharacters(in: .controlCharacters), offset + 1 + bytes)
    }
    private static func parseUInt32Array(_ data: Data) -> [UInt32] {
        guard let count = u32(data, 0) else { return [] }
        var result: [UInt32] = []
        var offset = 4
        for _ in 0..<count {
            guard let value = u32(data, offset) else { break }
            result.append(value)
            offset += 4
        }
        return result
    }
    private static func parseUInt16Array(_ data: Data, _ offset: Int) -> ([UInt16], Int)? {
        guard let count = u32(data, offset) else { return nil }
        var result: [UInt16] = []
        var cursor = offset + 4
        for _ in 0..<count {
            guard let value = u16(data, cursor) else { return nil }
            result.append(value)
            cursor += 2
        }
        return (result, cursor)
    }

    private static func parseDeviceInfo(_ data: Data) -> [String]? {
        var cursor = 0
        guard let standard = u16(data, cursor) else { return nil }
        cursor += 2
        guard let vendorID = u32(data, cursor) else { return nil }
        cursor += 4
        guard let vendorVersion = u16(data, cursor) else { return nil }
        cursor += 2
        guard let (vendorDesc, afterDesc) = ptpString(data, cursor) else { return nil }
        cursor = afterDesc
        guard let functionalMode = u16(data, cursor) else { return nil }
        cursor += 2
        guard let (operations, afterOps) = parseUInt16Array(data, cursor) else { return nil }
        cursor = afterOps
        var lines: [String] = []
        lines.append("StandardVersion=\(hex16(standard)) VendorExtensionID=\(hex32(vendorID)) VendorExtensionVersion=\(hex16(vendorVersion)) FunctionalMode=\(functionalMode)")
        if !vendorDesc.isEmpty { lines.append("VendorExtensionDesc：\(vendorDesc)") }
        let wanted: [(UInt16, String)] = [
            (0x100C, "SendObjectInfo"), (0x100D, "SendObject"),
            (0x1007, "GetObjectHandles"), (0x1008, "GetObjectInfo"),
            (0x100B, "DeleteObject")
        ]
        lines.append("支持操作 \(operations.count) 个；关键操作：" + wanted.map {
            "\($0.1) \(hex16($0.0))=\(operations.contains($0.0) ? "支持" : "未列出")"
        }.joined(separator: "；"))
        let vendorOps = operations.filter { $0 >= 0x9000 && $0 <= 0x9FFF }.sorted()
        lines.append("厂商操作 0x90xx/0x92xx 等（0x9000–0x9FFF）共 \(vendorOps.count) 个：" +
            vendorOps.prefix(80).map { hex16($0) }.joined(separator: "、") +
            (vendorOps.count > 80 ? "…（只列前 80 个）" : ""))
        // 后续数组与字符串尽力解析，失败不影响操作码结论。
        let arrayNames = ["EventsSupported", "DevicePropertiesSupported", "CaptureFormats", "ImageFormats"]
        for name in arrayNames {
            guard let (values, next) = parseUInt16Array(data, cursor) else { return lines }
            lines.append("\(name)：\(values.count) 个")
            cursor = next
        }
        for name in ["Manufacturer", "Model", "DeviceVersion", "SerialNumber"] {
            guard let (value, next) = ptpString(data, cursor) else { return lines }
            if !value.isEmpty { lines.append("\(name)：\(value)") }
            cursor = next
        }
        return lines
    }

    private static func parseStorageInfo(_ data: Data) -> String? {
        guard data.count >= 26,
              let storageType = u16(data, 0), let filesystemType = u16(data, 2),
              let access = u16(data, 4), let maxCapacity = u64(data, 6),
              let freeBytes = u64(data, 14), let freeImages = u32(data, 22) else { return nil }
        var parts = ["StorageType=\(storageType)", "FilesystemType=\(filesystemType)",
                     "AccessCapability=\(access)", "MaxCapacity=\(maxCapacity)",
                     "FreeSpaceInBytes=\(freeBytes)", "FreeSpaceInImages=\(freeImages)"]
        var cursor = 26
        if let (desc, next) = ptpString(data, cursor) {
            if !desc.isEmpty { parts.append("StorageDescription=\(desc)") }
            cursor = next
            if let (label, _) = ptpString(data, cursor), !label.isEmpty {
                parts.append("VolumeLabel=\(label)")
            }
        }
        return parts.joined(separator: "，")
    }

    private static func parseObjectInfo(_ data: Data, handle: UInt32, fallbackStorage: UInt32) -> DeepProbeObject? {
        // 标准布局：52 字节固定头 + 文件名/日期字符串。
        if data.count >= 53,
           let storage = u32(data, 0), let format = u16(data, 4),
           let protection = u16(data, 6), let size = u32(data, 8),
           let parent = u32(data, 38), let associationType = u16(data, 42),
           let associationDesc = u32(data, 44),
           let (filename, afterName) = ptpString(data, 52), !filename.isEmpty {
            var capture = ""
            var modified = ""
            if let (value, next) = ptpString(data, afterName) {
                capture = value
                if let (value2, _) = ptpString(data, next) { modified = value2 }
            }
            return DeepProbeObject(handle: handle, storageID: storage, format: format,
                                   protection: protection, compressedSize: size,
                                   parentObject: parent, associationType: associationType,
                                   associationDesc: associationDesc, filename: filename,
                                   captureDate: capture, modificationDate: modified)
        }
        // 模拟器简化布局兼容：格式 U32 在偏移 4，文件名在偏移 14。
        if data.count >= 15, let format32 = u32(data, 4),
           let protection = u16(data, 8), let size = u32(data, 10),
           let (filename, _) = ptpString(data, 14), !filename.isEmpty {
            return DeepProbeObject(handle: handle, storageID: fallbackStorage,
                                   format: UInt16(format32 & 0xFFFF), protection: protection,
                                   compressedSize: size, parentObject: 0,
                                   associationType: 0, associationDesc: 0,
                                   filename: filename, captureDate: "", modificationDate: "")
        }
        return nil
    }
}

extension MediaSyncService {
    /// v1.0.44 深探针：DeviceInfo + 全部存储 + 四种 GetObjectHandles 变体 +
    /// Association 父目录遍历。只读，不上传、不删除、不写相机。
    public func probeLutFoldersStructured(completion: @escaping (LutProbeResult) -> Void) {
        if UsbCameraManager.shared.isUsbConnected {
            let runner = DeepLutProbeRunner(transport: "USB") { opCode, params, done in
                UsbCameraManager.shared.sendReadOnlyPTPDataCommand(opCode: opCode, params: params, completion: done)
            }
            runner.start { result in
                completion(result)
                _ = runner
            }
            return
        }
        guard ptpClient.isSessionOpen else {
            completion(LutProbeResult(transport: "", objectCount: 0, filenames: [],
                errorMessage: "还没连相机。先用 USB-C 或 Wi-Fi 热点连上，再点读取。"))
            return
        }
        let client = ptpClient
        let runner = DeepLutProbeRunner(transport: "Wi-Fi") { opCode, params, done in
            client.sendDataRequest(opCode: opCode, params: params) { data, code in
                done(data, code, "PTP/IP 数据 \(data?.count ?? 0) 字节")
            }
        }
        runner.start { result in
            completion(result)
            _ = runner
        }
    }

    /// 旧接口保留：只回报告字符串。
    public func probeLutFolders(completion: @escaping (String) -> Void) {
        probeLutFoldersStructured { completion($0.report) }
    }
}

// MARK: - LUT 写入测试（可逆，v1.0.45，USB only）

/// 一次可逆写入测试的结果：report 可复制，summary 是 A/B/C 一行结论。
public struct LutWriteTestResult {
    public var report: String
    public var summary: String
}

/// v1.0.45 分阶段可逆写入测试执行器。
/// 安全红线（代码层强制，不靠界面文案）：
/// - 只删本测试 SendObjectInfo 返回句柄、且 GetObjectInfo 文件名与唯一测试名
///   完全一致的对象；删除前逐个核对句柄+文件名。
/// - 允许删除的名字只有 ZWLTEST1.TXT / ZWLTEST2.TXT / WLTEST99.YF4 / ZWLTEST。
/// - Z30、LUT 两个 Association 永远不删（哪怕是本测试新建的），
///   LUT01–16 / B01–16 永远不碰。
/// - 任一阶段硬失败即停后续阶段，但仍尝试清理已创建的测试对象。
private final class LutWriteTestRunner {
    typealias RawCommand = (UInt16, [UInt32], Data?,
                            @escaping (Data?, UInt16?, [UInt32], String) -> Void) -> Void

    private struct CreatedObject {
        var handle: UInt32
        var name: String
        var isFolder: Bool
    }

    /// 唯一允许删除的名字集合。Z30 / LUT 不在其中，永远删不掉。
    private static let deletableNames: Set<String> = [
        "ZWLTEST1.TXT", "ZWLTEST2.TXT", "WLTEST99.YF4", "ZWLTEST"
    ]

    private let raw: RawCommand
    private let progress: (String) -> Void
    private var completion: ((LutWriteTestResult) -> Void)?
    private var lines: [String] = []
    private var storage: UInt32 = 0
    private var dcimHandle: UInt32 = 0
    private var photoFolderHandle: UInt32 = 0
    private var rootFolders: [DeepProbeObject] = []
    private var created: [CreatedObject] = []
    private var stageA: Bool?
    private var stageB: Bool?
    private var stageC: Bool?
    private var finished = false

    init(raw: @escaping RawCommand, progress: @escaping (String) -> Void) {
        self.raw = raw
        self.progress = progress
    }

    func start(completion: @escaping (LutWriteTestResult) -> Void) {
        self.completion = completion
        lines.append("Z30Control LUT 写入测试报告（可逆，USB）")
        lines.append("说明：只上传唯一命名的 64 字节测试文件，读回校验后只删本测试创建的对象；不碰现有照片/LUT，永不删除 Z30/LUT 文件夹。")
        progress("写入测试：定位存储与照片文件夹…")
        locateFolders()
    }

    // MARK: 定位：存储 + DCIM + 照片文件夹（枚举，不写死句柄）

    private func locateFolders() {
        raw(0x1004, [], nil) { [weak self] data, code, params, diag in
            guard let self = self else { return }
            self.logOp("GetStorageIDs", 0x1004, [], code, params, diag)
            let ids = data.map { Self.parseUInt32Array($0) } ?? []
            guard code == 0x2001, let first = ids.first else {
                self.stageA = false
                self.finish()
                return
            }
            self.storage = first
            self.lines.append("存储：\(Self.hex32(first))（共 \(ids.count) 个）")
            self.enumerateFolders(parent: 0) { [weak self] folders in
                guard let self = self else { return }
                self.rootFolders = folders
                self.lines.append("根目录文件夹：\(folders.map { "\($0.filename)=\(Self.hex32($0.handle))" }.joined(separator: "、"))")
                guard let dcim = folders.first(where: { $0.filename.uppercased() == "DCIM" }) else {
                    self.lines.append("没找到 DCIM 文件夹，阶段 A 无法进行。")
                    self.stageA = false
                    self.finish()
                    return
                }
                self.dcimHandle = dcim.handle
                self.enumerateFolders(parent: dcim.handle) { [weak self] subfolders in
                    guard let self = self else { return }
                    self.lines.append("DCIM 子文件夹：\(subfolders.map { "\($0.filename)=\(Self.hex32($0.handle))" }.joined(separator: "、"))")
                    let photo = subfolders.first(where: { $0.filename.uppercased().contains("NZ") })
                        ?? subfolders.first
                    self.photoFolderHandle = photo?.handle ?? dcim.handle
                    self.lines.append("照片文件夹：\(photo?.filename ?? "DCIM（兜底）") handle=\(Self.hex32(self.photoFolderHandle))")
                    self.runStageA()
                }
            }
        }
    }

    private func enumerateFolders(parent: UInt32, done: @escaping ([DeepProbeObject]) -> Void) {
        raw(0x1007, [storage, 0x3001, parent], nil) { [weak self] data, code, params, diag in
            guard let self = self else { done([]); return }
            self.logOp("GetObjectHandles(Association,parent=\(Self.hex32(parent)))",
                       0x1007, [self.storage, 0x3001, parent], code, params, diag)
            let handles = data.map { Self.parseUInt32Array($0) } ?? []
            self.readInfos(handles: handles, index: 0, collected: [], done: done)
        }
    }

    private func readInfos(handles: [UInt32], index: Int,
                           collected: [DeepProbeObject],
                           done: @escaping ([DeepProbeObject]) -> Void) {
        guard index < handles.count else { done(collected); return }
        objectInfo(handle: handles[index], log: false) { [weak self] object, _ in
            guard let self = self else { done(collected); return }
            var next = collected
            if let object = object { next.append(object) }
            self.readInfos(handles: handles, index: index + 1, collected: next, done: done)
        }
    }

    private func objectInfo(handle: UInt32, log: Bool,
                            done: @escaping (DeepProbeObject?, UInt16?) -> Void) {
        raw(0x1008, [handle], nil) { [weak self] data, code, params, diag in
            guard let self = self else { done(nil, code); return }
            if log { self.logOp("GetObjectInfo(\(Self.hex32(handle)))", 0x1008, [handle], code, params, diag) }
            let object = data.flatMap {
                Self.parseObjectInfo($0, handle: handle, fallbackStorage: self.storage)
            }
            done(object, code)
        }
    }

    // MARK: 阶段 A：照片文件夹上传小文件 → 读回 → 删除

    private func runStageA() {
        progress("写入测试阶段 A：照片文件夹上传 ZWLTEST1.TXT…")
        lines.append("")
        lines.append("[阶段 A] 照片文件夹上传 64 字节 ZWLTEST1.TXT")
        createFile(name: "ZWLTEST1.TXT", parent: photoFolderHandle) { [weak self] handle in
            guard let self = self else { return }
            guard let handle = handle else {
                self.stageA = false
                self.finish()
                return
            }
            self.deleteVerified(handle: handle, name: "ZWLTEST1.TXT") { [weak self] ok in
                guard let self = self else { return }
                self.stageA = ok
                self.lines.append("阶段 A \(ok ? "通过" : "失败（删除/确认消失未完成）")")
                if ok { self.runStageB() } else { self.finish() }
            }
        }
    }

    // MARK: 阶段 B：DCIM 下建 ZWLTEST 文件夹 → 内传文件 → 全删

    private func runStageB() {
        progress("写入测试阶段 B：建 ZWLTEST 文件夹…")
        lines.append("")
        lines.append("[阶段 B] DCIM 下新建 Association 文件夹 ZWLTEST，内传 ZWLTEST2.TXT")
        createFolder(name: "ZWLTEST", parent: dcimHandle, registerDeletable: true) { [weak self] folder in
            guard let self = self else { return }
            guard let folder = folder else {
                self.stageB = false
                self.finish()
                return
            }
            self.createFile(name: "ZWLTEST2.TXT", parent: folder) { [weak self] file in
                guard let self = self else { return }
                guard let file = file else {
                    self.stageB = false
                    self.finish()
                    return
                }
                self.deleteVerified(handle: file, name: "ZWLTEST2.TXT") { [weak self] fileOK in
                    guard let self = self else { return }
                    guard fileOK else {
                        self.stageB = false
                        self.finish()
                        return
                    }
                    // 文件夹只在确认已空 + 名字核对后才删（deleteVerified 内强制）。
                    self.deleteVerified(handle: folder, name: "ZWLTEST") { [weak self] folderOK in
                        guard let self = self else { return }
                        self.stageB = folderOK
                        self.lines.append("阶段 B \(folderOK ? "通过" : "失败（ZWLTEST 文件夹未删净）")")
                        if folderOK { self.runStageC() } else { self.finish() }
                    }
                }
            }
        }
    }

    // MARK: 阶段 C：Z30/LUT 路径（永不删这两个文件夹，只删测试文件）

    private func runStageC() {
        progress("写入测试阶段 C：尝试 Z30/LUT 路径…")
        lines.append("")
        lines.append("[阶段 C] 解析/创建根目录 Z30 → LUT，内传 WLTEST99.YF4（永不删除 Z30/LUT 文件夹）")
        resolveOrCreateFolder(name: "Z30", parent: 0, existing: rootFolders) { [weak self] z30 in
            guard let self = self else { return }
            guard let z30 = z30 else {
                self.stageC = false
                self.lines.append("阶段 C 失败：拿不到 Z30 文件夹句柄。")
                self.finish()
                return
            }
            self.enumerateFolders(parent: z30) { [weak self] subfolders in
                guard let self = self else { return }
                self.lines.append("Z30 子文件夹：\(subfolders.map { "\($0.filename)=\(Self.hex32($0.handle))" }.joined(separator: "、"))")
                self.resolveOrCreateFolder(name: "LUT", parent: z30, existing: subfolders) { [weak self] lut in
                    guard let self = self else { return }
                    guard let lut = lut else {
                        self.stageC = false
                        self.lines.append("阶段 C 失败：拿不到 LUT 文件夹句柄。")
                        self.finish()
                        return
                    }
                    self.createFile(name: "WLTEST99.YF4", parent: lut) { [weak self] file in
                        guard let self = self else { return }
                        guard let file = file else {
                            self.stageC = false
                            self.finish()
                            return
                        }
                        self.deleteVerified(handle: file, name: "WLTEST99.YF4") { [weak self] ok in
                            guard let self = self else { return }
                            self.stageC = ok
                            self.lines.append("阶段 C \(ok ? "通过" : "失败（测试文件未删净）")")
                            self.finish()
                        }
                    }
                }
            }
        }
    }

    private func resolveOrCreateFolder(name: String, parent: UInt32,
                                       existing: [DeepProbeObject],
                                       done: @escaping (UInt32?) -> Void) {
        if let found = existing.first(where: { $0.filename.uppercased() == name }) {
            lines.append("\(name) 文件夹已在 PTP 枚举中可见：handle=\(Self.hex32(found.handle))（不删除）")
            done(found.handle)
            return
        }
        lines.append("\(name) 文件夹枚举不可见，尝试 SendObjectInfo 创建 Association（parent=\(Self.hex32(parent))）…")
        // registerDeletable=false：Z30/LUT 永不进入可删除清单。
        createFolder(name: name, parent: parent, registerDeletable: false, done: done)
    }

    // MARK: 上传文件 / 建文件夹

    /// SendObjectInfo + SendObject + GetObjectInfo 核对 + GetObject 读回逐字节比对。
    /// 成功回新句柄（已登记可删除）；任一步失败回 nil，已创建对象留待清理。
    private func createFile(name: String, parent: UInt32, done: @escaping (UInt32?) -> Void) {
        let payload = Self.testPayload(name: name)
        let dataset = Self.objectInfoDataset(storage: storage, format: 0x3000,
                                             size: UInt32(payload.count), parent: parent,
                                             associationType: 0, filename: name)
        lines.append("上传 \(name)（\(payload.count) 字节，format=0x3000 Undefined）到 parent=\(Self.hex32(parent))")
        raw(0x100C, [storage, parent], dataset) { [weak self] _, code, params, diag in
            guard let self = self else { done(nil); return }
            self.logOp("SendObjectInfo(\(name))", 0x100C, [self.storage, parent], code, params, diag)
            guard code == 0x2001 else {
                self.lines.append("SendObjectInfo 被拒：响应 \(Self.codeText(code))，\(name) 未创建。")
                done(nil)
                return
            }
            guard params.count >= 3, params[2] != 0 else {
                self.lines.append("SendObjectInfo 响应 OK 但没返回新句柄（参数 \(params.count) 个）；按安全规则不猜句柄、不删除，停止本阶段。")
                done(nil)
                return
            }
            let handle = params[2]
            self.lines.append("相机返回新句柄：storage=\(Self.hex32(params[0])) parent=\(Self.hex32(params[1])) handle=\(Self.hex32(handle))")
            self.created.append(CreatedObject(handle: handle, name: name, isFolder: false))
            self.raw(0x100D, [], payload) { [weak self] _, sendCode, sendParams, sendDiag in
                guard let self = self else { done(nil); return }
                self.logOp("SendObject(\(name))", 0x100D, [], sendCode, sendParams, sendDiag)
                guard sendCode == 0x2001 else {
                    self.lines.append("SendObject 被拒：响应 \(Self.codeText(sendCode))。")
                    done(nil)
                    return
                }
                self.objectInfo(handle: handle, log: true) { [weak self] object, infoCode in
                    guard let self = self else { done(nil); return }
                    guard infoCode == 0x2001, let object = object else {
                        self.lines.append("上传后 GetObjectInfo 读不到 \(name)。")
                        done(nil)
                        return
                    }
                    self.lines.append("GetObjectInfo 核对：filename=\(object.filename) size=\(object.compressedSize) format=\(Self.hex16(object.format)) parent=\(Self.hex32(object.parentObject))")
                    guard object.filename.uppercased() == name.uppercased(),
                          object.compressedSize == UInt32(payload.count) else {
                        self.lines.append("文件名/大小与预期不符，停止本阶段（清理时仍按名字核对后删除）。")
                        done(nil)
                        return
                    }
                    self.raw(0x1009, [handle], nil) { [weak self] data, getCode, getParams, getDiag in
                        guard let self = self else { done(nil); return }
                        self.logOp("GetObject(\(name))", 0x1009, [handle], getCode, getParams, getDiag)
                        guard getCode == 0x2001, let data = data, data == payload else {
                            self.lines.append("读回校验失败：响应 \(Self.codeText(getCode))，读回 \(data?.count ?? 0) 字节，逐字节比对\(data == payload ? "一致" : "不一致")。")
                            done(nil)
                            return
                        }
                        self.lines.append("读回 \(data.count) 字节，逐字节一致。")
                        done(handle)
                    }
                }
            }
        }
    }

    /// Association 文件夹创建：SendObjectInfo 即完成，不发 SendObject。
    private func createFolder(name: String, parent: UInt32, registerDeletable: Bool,
                              done: @escaping (UInt32?) -> Void) {
        let dataset = Self.objectInfoDataset(storage: storage, format: 0x3001,
                                             size: 0, parent: parent,
                                             associationType: 1, filename: name)
        lines.append("创建文件夹 \(name)（format=0x3001 Association，associationType=1 GenericFolder）parent=\(Self.hex32(parent))")
        raw(0x100C, [storage, parent], dataset) { [weak self] _, code, params, diag in
            guard let self = self else { done(nil); return }
            self.logOp("SendObjectInfo(文件夹 \(name))", 0x100C, [self.storage, parent], code, params, diag)
            guard code == 0x2001 else {
                self.lines.append("创建文件夹 \(name) 被拒：响应 \(Self.codeText(code))。")
                done(nil)
                return
            }
            guard params.count >= 3, params[2] != 0 else {
                self.lines.append("创建文件夹 \(name) 响应 OK 但没返回句柄（参数 \(params.count) 个），停止本阶段。")
                done(nil)
                return
            }
            let handle = params[2]
            self.lines.append("文件夹 \(name) 句柄=\(Self.hex32(handle))（storage=\(Self.hex32(params[0])) parent=\(Self.hex32(params[1]))）")
            if registerDeletable {
                self.created.append(CreatedObject(handle: handle, name: name, isFolder: true))
            }
            self.objectInfo(handle: handle, log: true) { [weak self] object, infoCode in
                guard let self = self else { done(nil); return }
                if let object = object {
                    self.lines.append("GetObjectInfo 核对：filename=\(object.filename) format=\(Self.hex16(object.format)) associationType=\(object.associationType) parent=\(Self.hex32(object.parentObject))")
                } else {
                    self.lines.append("文件夹 \(name) GetObjectInfo 未解析（响应 \(Self.codeText(infoCode))），继续以返回句柄为准。")
                }
                done(handle)
            }
        }
    }

    // MARK: 安全删除（唯一删除入口）

    /// 删除前三重核对：句柄必须在本测试创建清单里、名字必须在允许集合、
    /// GetObjectInfo 文件名必须与预期完全一致；文件夹还必须确认已空。
    /// Z30 / LUT 名字被显式拒绝，永远删不掉。
    private func deleteVerified(handle: UInt32, name: String, done: @escaping (Bool) -> Void) {
        let upper = name.uppercased()
        guard upper != "Z30", upper != "LUT", Self.deletableNames.contains(upper) else {
            lines.append("拒绝删除 \(name)：不在允许删除的测试名集合内（Z30/LUT 永不删除）。")
            done(false)
            return
        }
        guard let entry = created.first(where: { $0.handle == handle && $0.name.uppercased() == upper }) else {
            lines.append("拒绝删除 \(name) handle=\(Self.hex32(handle))：不在本测试创建清单里。")
            done(false)
            return
        }
        objectInfo(handle: handle, log: true) { [weak self] object, code in
            guard let self = self else { done(false); return }
            guard code == 0x2001, let object = object,
                  object.filename.uppercased() == upper else {
                self.lines.append("删除前核对失败：GetObjectInfo 文件名=\(object?.filename ?? "读不到")，预期 \(name)，不删除。")
                done(false)
                return
            }
            if entry.isFolder {
                self.raw(0x1007, [self.storage, 0, handle], nil) { [weak self] data, listCode, listParams, listDiag in
                    guard let self = self else { done(false); return }
                    self.logOp("GetObjectHandles(查 \(name) 是否已空)", 0x1007,
                               [self.storage, 0, handle], listCode, listParams, listDiag)
                    let children = data.map { Self.parseUInt32Array($0) } ?? []
                    guard listCode == 0x2001, children.isEmpty else {
                        self.lines.append("文件夹 \(name) 未确认已空（子对象 \(children.count) 个），不删除。")
                        done(false)
                        return
                    }
                    self.performDelete(handle: handle, name: name, done: done)
                }
            } else {
                self.performDelete(handle: handle, name: name, done: done)
            }
        }
    }

    private func performDelete(handle: UInt32, name: String, done: @escaping (Bool) -> Void) {
        raw(0x100B, [handle], nil) { [weak self] _, code, params, diag in
            guard let self = self else { done(false); return }
            self.logOp("DeleteObject(\(name))", 0x100B, [handle], code, params, diag)
            guard code == 0x2001 else {
                self.lines.append("DeleteObject \(name) 被拒：响应 \(Self.codeText(code))。")
                done(false)
                return
            }
            self.objectInfo(handle: handle, log: true) { [weak self] object, infoCode in
                guard let self = self else { done(false); return }
                let gone = infoCode != 0x2001 || object == nil
                if gone {
                    self.created.removeAll { $0.handle == handle }
                    self.lines.append("\(name) 已删除并确认消失（GetObjectInfo 响应 \(Self.codeText(infoCode))）。")
                } else {
                    self.lines.append("\(name) DeleteObject 回 OK 但 GetObjectInfo 仍能读到，未确认消失。")
                }
                done(gone)
            }
        }
    }

    // MARK: 清理与收尾

    private func finish() {
        guard !finished else { return }
        finished = true
        cleanup(index: created.count - 1) { [weak self] in
            guard let self = self else { return }
            let summary = self.summaryText()
            self.lines.append("")
            self.lines.append(summary)
            self.lines.append("说明：本测试只删自己创建并逐个核对过名字的测试对象；Z30/LUT 文件夹与现有照片/LUT 未被删除或覆盖。")
            self.progress(summary)
            self.completion?(LutWriteTestResult(report: self.lines.joined(separator: "\n"),
                                                summary: summary))
            self.completion = nil
        }
    }

    /// 逆序清理仍登记在案的测试对象（文件先于其文件夹）。
    private func cleanup(index: Int, done: @escaping () -> Void) {
        guard index >= 0, index < created.count else { done(); return }
        let entry = created[index]
        lines.append("清理：尝试删除残留测试对象 \(entry.name) handle=\(Self.hex32(entry.handle))")
        deleteVerified(handle: entry.handle, name: entry.name) { [weak self] _ in
            guard let self = self else { done(); return }
            self.cleanup(index: min(index - 1, self.created.count - 1), done: done)
        }
    }

    private func summaryText() -> String {
        func text(_ value: Bool?) -> String {
            guard let value = value else { return "未跑" }
            return value ? "通过" : "失败"
        }
        let conclusion: String
        if stageC == true {
            conclusion = "可直连上传到 Z30/LUT"
        } else if stageA == true && stageB == true {
            conclusion = "只能写 DCIM（Z30/LUT 路径未通）"
        } else if stageA == true {
            conclusion = "只能写 DCIM 照片目录（建文件夹未通）"
        } else {
            conclusion = "相机拒绝写入"
        }
        return "汇总：A \(text(stageA))，B \(text(stageB))，C \(text(stageC))。结论：\(conclusion)。"
    }

    // MARK: 数据集与解析工具

    /// 标准 ObjectInfo 数据集：52 字节固定头 + 文件名/日期/关键词 PTP 字符串，
    /// 字段偏移与深探针解析器一致。
    private static func objectInfoDataset(storage: UInt32, format: UInt16, size: UInt32,
                                          parent: UInt32, associationType: UInt16,
                                          filename: String) -> Data {
        var data = Data()
        func u16(_ value: UInt16) { var v = value.littleEndian; data.append(Data(bytes: &v, count: 2)) }
        func u32(_ value: UInt32) { var v = value.littleEndian; data.append(Data(bytes: &v, count: 4)) }
        u32(storage)          // 0  StorageID
        u16(format)           // 4  ObjectFormat
        u16(0)                // 6  ProtectionStatus
        u32(size)             // 8  ObjectCompressedSize
        u16(0)                // 12 ThumbFormat
        u32(0)                // 14 ThumbCompressedSize
        u32(0)                // 18 ThumbPixWidth
        u32(0)                // 22 ThumbPixHeight
        u32(0)                // 26 ImagePixWidth
        u32(0)                // 30 ImagePixHeight
        u32(0)                // 34 ImageBitDepth
        u32(parent)           // 38 ParentObject
        u16(associationType)  // 42 AssociationType
        u32(0)                // 44 AssociationDesc
        u32(0)                // 48 SequenceNumber
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        let now = formatter.string(from: Date())
        data.append(ptpString(filename))  // 52 Filename
        data.append(ptpString(now))       // CaptureDate
        data.append(ptpString(now))       // ModificationDate
        data.append(ptpString(""))        // Keywords
        return data
    }

    /// PTP 字符串：首字节为字符数（含结尾空字符），UTF-16LE。
    private static func ptpString(_ text: String) -> Data {
        if text.isEmpty { return Data([0]) }
        var data = Data([UInt8(text.utf16.count + 1)])
        data.append(text.data(using: .utf16LittleEndian) ?? Data())
        data.append(Data([0, 0]))
        return data
    }

    private static func testPayload(name: String) -> Data {
        var text = "Z30Control write test \(name)\n"
        while text.utf8.count < 64 { text += "." }
        return Data(text.utf8.prefix(64))
    }

    private func logOp(_ name: String, _ op: UInt16, _ params: [UInt32],
                       _ code: UInt16?, _ responseParams: [UInt32], _ diag: String) {
        var line = "\(name) \(Self.hex16(op))"
        if !params.isEmpty {
            line += " 参数 [" + params.map { Self.hex32($0) }.joined(separator: ", ") + "]"
        }
        line += "：响应 \(Self.codeText(code))"
        if !responseParams.isEmpty {
            line += "，返回参数 [" + responseParams.map { Self.hex32($0) }.joined(separator: ", ") + "]"
        }
        line += "（\(diag)）"
        lines.append(line)
    }

    private static func hex16(_ value: UInt16) -> String { String(format: "0x%04X", value) }
    private static func hex32(_ value: UInt32) -> String { String(format: "0x%08X", value) }
    private static func codeText(_ code: UInt16?) -> String {
        guard let code = code else { return "无响应码" }
        return hex16(code) + (code == 0x2001 ? " OK" : "")
    }
    private static func u16(_ data: Data, _ offset: Int) -> UInt16? {
        guard offset + 2 <= data.count else { return nil }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }
    private static func u32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        return UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }
    private static func ptpString(_ data: Data, _ offset: Int) -> (String, Int)? {
        guard offset < data.count else { return nil }
        let count = Int(data[offset])
        if count == 0 { return ("", offset + 1) }
        let bytes = count * 2
        guard offset + 1 + bytes <= data.count else { return nil }
        let raw = data.subdata(in: (offset + 1)..<(offset + 1 + bytes))
        guard let text = String(data: raw, encoding: .utf16LittleEndian) else { return nil }
        return (text.trimmingCharacters(in: .controlCharacters), offset + 1 + bytes)
    }
    private static func parseUInt32Array(_ data: Data) -> [UInt32] {
        guard let count = u32(data, 0) else { return [] }
        var result: [UInt32] = []
        var offset = 4
        for _ in 0..<count {
            guard let value = u32(data, offset) else { break }
            result.append(value)
            offset += 4
        }
        return result
    }
    private static func parseObjectInfo(_ data: Data, handle: UInt32,
                                        fallbackStorage: UInt32) -> DeepProbeObject? {
        guard data.count >= 53,
              let storage = u32(data, 0), let format = u16(data, 4),
              let protection = u16(data, 6), let size = u32(data, 8),
              let parent = u32(data, 38), let associationType = u16(data, 42),
              let associationDesc = u32(data, 44),
              let (filename, _) = ptpString(data, 52), !filename.isEmpty else { return nil }
        _ = fallbackStorage
        return DeepProbeObject(handle: handle, storageID: storage, format: format,
                               protection: protection, compressedSize: size,
                               parentObject: parent, associationType: associationType,
                               associationDesc: associationDesc, filename: filename,
                               captureDate: "", modificationDate: "")
    }
}

extension MediaSyncService {
    /// v1.0.45 可逆写入测试：USB only，界面确认后才调用。
    /// Wi-Fi 不跑（写入路径未验证，避免半成品对象留在卡里）。
    public func runLutWriteTest(progress: @escaping (String) -> Void,
                                completion: @escaping (LutWriteTestResult) -> Void) {
        guard UsbCameraManager.shared.isUsbConnected else {
            let summary = "汇总：A 未跑，B 未跑，C 未跑。结论：写入测试只支持 USB 连接。"
            completion(LutWriteTestResult(
                report: "Z30Control LUT 写入测试报告（可逆，USB）\n未连接 USB 相机，未发送任何写入命令。\n\(summary)",
                summary: summary))
            return
        }
        UsbCameraManager.shared.pauseLiveViewFetching()
        let runner = LutWriteTestRunner(raw: { opCode, params, outData, done in
            UsbCameraManager.shared.sendRawPTPCommand(opCode: opCode, params: params,
                                                      outData: outData, completion: done)
        }, progress: progress)
        runner.start { result in
            DispatchQueue.main.async { UsbCameraManager.shared.resumeLiveViewFetching() }
            completion(result)
            _ = runner
        }
    }
}
