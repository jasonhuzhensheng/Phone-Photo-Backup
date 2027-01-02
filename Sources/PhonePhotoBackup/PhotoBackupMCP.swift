import AppKit
import AVFoundation
import BackupCore
import Foundation
import ImageIO
import Network

// MCP for Claude (see ~/.claude/snippets/MCP-SPEC.md): `PhonePhotoBackup --mcp` speaks JSON-RPC over
// stdin/stdout; the same tools run from the command line (`--tool <name> key=value`, short command `photobackup`). Status and search read the backup manifests directly; starting a backup is forwarded
// to the running app on 127.0.0.1:47823 (launched in the background when needed), because the app
// owns the phone connection and shows progress.

enum PhotoBackupMCP {
    static let name = "photobackup"
    /// The test build (app-test.sh, sandboxed) gets its own port and settings, apart from the real app.
    static let environment = ProcessInfo.processInfo.environment
    static let port = environment["AIAPP_TEST_PORT"].flatMap { UInt16($0) } ?? 47823
    static let bundleID = "io.github.jasonhuzhensheng.PhonePhotoBackup"
    /// The app to talk to: the test build has its own identifier and must not reach the real app.
    static var runningID: String { environment["AIAPP_TEST"] != nil ? Bundle.main.bundleIdentifier ?? bundleID : bundleID }
    /// Passed when the MCP launches the app, so the app does not jump in front of the user.
    static let launchedFlag = "--launched-by-mcp"

    /// The app's settings, also when run outside the bundle (`swift run`).
    static var defaults: UserDefaults {
        if environment["AIAPP_TEST"] != nil { return .standard }
        return Bundle.main.bundleIdentifier == bundleID ? .standard : UserDefaults(suiteName: bundleID) ?? .standard
    }

    /// `--mcp`: MCP over stdio; `--tool`/`--tools`: command line (scripts, scheduled backups), then exit.
    /// Otherwise returns and the app starts normally.
    static func handleCommandLine() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        McpKit.uses = uses
        McpKit.handleCommandLine(
            name: name, title: "AI照片备份", version: version,
            instructions: """
            本机「AI照片备份」App：把 iPhone 照片视频（USB 直连或导出的文件夹）备份到本地位置。\
            先调 get_backup_status 看备份位置、已有备份和空间；find_backed_up_photos 按日期或文件名查已备份的照片视频\
            （返回路径和缩略图）；start_backup 发起一次备份，先预览，带 confirm: true 才真正开始。不上传任何内容。
            """,
            tools: tools)
    }

    /// 不调别的 App（MCP-SPEC 10j 第 5 条：登记时带 uses，没有就空数组）
    static let uses: [String] = []

    static var tools: [McpTool] {
        [
            McpTool(
                name: "get_backup_status",
                description: """
                查看备份状态：备份位置、剩余空间、每个备份文件夹的文件数/大小/上次备份时间、各文件类型的数量和大小，保存的来源文件夹、\
                是否备份后导入「照片」，备份或导入过的每部手机（型号、时间、数量、是否已完成）；App 正在运行时还返回当前进度和已连接的手机。只读，几秒内返回。
                """,
                properties: ["backup_location": .string("可选：备份位置文件夹的路径，默认用 App 里设置的")],
                meta: ["capability": "看备份状态"],
                run: status),
            McpTool(
                name: "find_backed_up_photos",
                description: """
                在已备份的照片视频里查找，按文件名/路径关键词和拍摄日期过滤，新的在前。返回备份副本的路径、\
                拍摄日期、大小，并附前几张缩略图。拍摄日期取照片 EXIF 或视频元数据（没有就用文件日期）；\
                用日期过滤时要逐个读文件头，几万张可能要几十秒。只读。
                """,
                properties: [
                    "keyword": .string("可选：文件名或手机上的路径包含的文字，如 IMG_1234、DCIM/105APPLE、.mov"),
                    "date_from": .string("可选：拍摄日期起，YYYY-MM-DD（含当天）"),
                    "date_to": .string("可选：拍摄日期止，YYYY-MM-DD（含当天）"),
                    "media": .enumeration(["all", "photo", "video"], "类型，默认 all"),
                    "limit": .integer("最多返回几条，默认 20，最多 200"),
                    "thumbnails": .integer("附几张缩略图，默认 4，最多 8，0 为不要"),
                    "backup_location": .string("可选：备份位置文件夹的路径，默认用 App 里设置的"),
                ],
                meta: ["capability": "找照片"],
                run: find),
            McpTool(
                name: "start_backup",
                description: """
                发起一次备份。不带 confirm 只预览：App 扫描来源，返回要备份多少文件、多大、多少已有备份、\
                目标位置和剩余空间（手机要几十秒）。带 confirm: true 才开始备份（只复制，不改动或删除手机和来源里的任何东西；\
                App 设置了「备份后导入照片」时会接着导入），立即返回，用 get_backup_status 看进度。\
                备份或导入过的手机不会自动重跑，要再备一次须同时带 again: true。需要 App 运行，没开会在后台打开。
                """,
                properties: [
                    "again": .boolean("这部手机以前备份或导入过时，true 才重新备份；先问过用户"),
                    "source": .enumeration(["phone", "folder"],
                                           "来源：phone = USB 连着的手机；folder = 文件夹。默认：连着手机就用手机，否则用保存的来源文件夹"),
                    "source_path": .string("可选：来源文件夹路径（只这次用，不改 App 保存的设置）；给了就按 folder 处理"),
                    "confirm": .boolean("true 才真正开始备份；不给或 false 只预览"),
                ],
                readOnly: false,
                // 只复制不删，但会写备份位置、可能接着导入「照片」：保留先预览、带 confirm 才开始
                meta: ["capability": "开始备份"],
                run: startBackup),
            McpTool(
                name: "stop_backup",
                description: """
                停掉正在跑的备份或导入。不带 confirm 只说明会停什么，带 confirm: true 才停。\
                已经存好的文件都留着，再备份时不会重复复制；停掉的备份不会自己接着跑，要用 start_backup 重新开始。
                """,
                properties: ["confirm": .boolean("true 才真正停；不给或 false 只预览"),
                             "what": .string("停哪个：backup 备份，import 导入；两个都在跑时必须给")],
                readOnly: false,
                run: stopBackup),
            McpTool(
                name: "find_duplicates",
                description: """
                在系统「照片」图库里找重复的照片和视频：逐字节相同的算确定重复；大小、尺寸、时间都一样但原件只在 iCloud、\
                没法比对的单独计数。图库大时要查几分钟：第一次调用开始查并返回进度，过一会儿再调看结果。\
                只查不删，删除只能由用户在 App 的「重复的照片和视频」窗口里点。需要 App 运行，没开会在后台打开。
                """,
                properties: ["rescan": .boolean("true 重新查一遍；默认用上次的结果"),
                             "limit": .integer("列出最大的几组，默认 20，最多 200")],
                meta: ["capability": "找重复照片"],
                run: findDuplicates),
        ]
    }

    // MARK: Tools

    static func destination(_ args: McpArgs) -> URL? {
        let path = args.string("backup_location").flatMap { $0.isEmpty ? nil : $0 } ?? defaults.string(forKey: "destinationPath")
        return path.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    }

    static func status(_ args: McpArgs) throws -> McpResult {
        var out: [String: Any] = [:]
        if let dest = destination(args) {
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: dest.path, isDirectory: &isDir) && isDir.boolValue
            out["backup_location"] = dest.path
            out["backup_location_available"] = exists
            if exists {
                if let free = (try? dest.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage {
                    out["free_space"] = bytes(free)
                }
                let backups = BackupIndex.summaries(in: dest)
                out["backups"] = backups.map {
                    ["folder": $0.name, "files": $0.fileCount, "size": bytes($0.totalBytes),
                     "last_backup": $0.updatedAt.map(stamp) ?? "unknown"] as [String: Any]
                }
                if let usage = try? BackupUsage.scan(dest) {
                    out["on_disk"] = usage.map { folder in
                        ["folder": folder.name, "files": folder.count, "size": bytes(folder.bytes),
                         "photos": folder.count(of: .photo), "videos": folder.count(of: .video),
                         "stored_in_other_backups": folder.storedElsewhere,
                         "types": folder.types.map {
                             ["type": $0.name, "files": $0.count, "size": bytes($0.bytes)] as [String: Any]
                         }] as [String: Any]
                    }
                    out["on_disk_total_size"] = bytes(usage.reduce(0) { $0 + $1.bytes })
                }
                out["total_files"] = backups.reduce(0) { $0 + $1.fileCount }
                if let last = backups.compactMap(\.updatedAt).max() { out["last_backup"] = stamp(last) }
            }
        } else {
            out["backup_location"] = "未设置（在 App 里选择备份位置）"
        }
        out["saved_source_folder"] = defaults.string(forKey: "sourcePath") ?? "未设置"
        out["import_to_photos_after_backup"] = defaults.bool(forKey: "importToPhotos")
        out["auto_backup_when_phone_connected"] = defaults.bool(forKey: "autoStartOnConnect")
        out["phones_done"] = PhoneRecords.decode(defaults.data(forKey: "phoneRecords")).filter(\.wasHandled).map(describe)
        if let live = McpKit.http(port: port, "/status", body: nil, timeout: 5) {
            out["app"] = live
        } else {
            out["app"] = appIsRunning ? "运行中（本机接口没响应）" : "没在运行"
        }
        return .json(out)
    }

    /// One phone's record, without its identifier.
    static func describe(_ phone: PhoneRecord) -> [String: Any] {
        var out: [String: Any] = ["name": phone.name, "model": phone.modelName ?? "unknown", "status": phone.statusText,
                                  "completed": phone.isComplete, "not_imported_files": phone.notImported]
        if let version = phone.systemVersion { out["ios"] = version }
        if let date = phone.backedUpAt {
            out["backed_up"] = ["at": stamp(date), "files": phone.backupFiles, "size": bytes(phone.backupBytes), "errors": phone.backupErrors] as [String: Any]
        }
        if let date = phone.importedAt {
            out["imported"] = ["at": stamp(date), "added": phone.importedNew, "already_in_photos": phone.importedKnown, "errors": phone.importErrors] as [String: Any]
        }
        return out
    }

    static func find(_ args: McpArgs) throws -> McpResult {
        guard let dest = destination(args), FileManager.default.fileExists(atPath: dest.path) else {
            return .fail("备份位置未设置或不存在。")
        }
        let keyword = args.string("keyword")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let media = args.string("media") ?? "all"
        let limit = min(max(args.int("limit") ?? 20, 1), 200)
        let thumbs = min(max(args.int("thumbnails") ?? 4, 0), 8)
        let from = try args.string("date_from").flatMap { try day($0, name: "date_from") }
        let to = try args.string("date_to").flatMap { try day($0, name: "date_to") }.map { $0.addingTimeInterval(86_400) }

        var files = BackupIndex.files(in: dest).filter { file in
            switch media {
            case "photo": file.isImage
            case "video": file.isVideo
            default: file.isImage || file.isVideo
            }
        }
        if !keyword.isEmpty {
            files = files.filter { $0.sourcePath.lowercased().contains(keyword) || $0.filename.lowercased().contains(keyword) }
        }
        files = files.filter { FileManager.default.fileExists(atPath: $0.path) }

        var matches: [(file: BackupIndex.File, date: Date?)]
        if from != nil || to != nil {
            matches = files.compactMap { file in
                guard let d = captureDate(file) else { return nil }
                if let from, d < from { return nil }
                if let to, d >= to { return nil }
                return (file, d)
            }
            matches.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        } else {
            // Phone paths (DCIM/1xxAPPLE/IMG_nnnn) grow over time: newest last.
            matches = files.reversed().map { ($0, nil) }
        }
        let total = matches.count
        let shown = matches.prefix(limit).map { m -> [String: Any] in
            let d = m.date ?? captureDate(m.file)
            return ["path": m.file.path, "phone_path": m.file.sourcePath, "backup": m.file.backup,
                    "type": m.file.isVideo ? "video" : "photo", "size": bytes(m.file.size),
                    "taken": d.map(stamp) ?? "unknown"]
        }
        var content: [[String: Any]] = [["type": "text", "text": McpKit.pretty(
            ["backup_location": dest.path, "matched": total, "returned": shown.count, "items": shown] as [String: Any])]]
        for item in shown.prefix(thumbs) {
            guard let path = item["path"] as? String else { continue }
            let data = item["type"] as? String == "video" ? videoThumbnail(path) : McpKit.jpegPreview(path, maxPixel: 512)
            if let data { content.append(["type": "image", "mimeType": "image/jpeg", "data": data]) }
        }
        return McpResult(content: content)
    }

    static func startBackup(_ args: McpArgs) throws -> McpResult {
        var body: [String: Any] = ["confirm": args.bool("confirm") ?? false, "again": args.bool("again") ?? false]
        if let s = args.string("source") { body["source"] = s }
        if let p = args.string("source_path"), !p.isEmpty { body["source_path"] = (p as NSString).expandingTildeInPath }
        guard let reply = request("/backup", body: body, timeout: 240) else {
            return .fail("连不上「AI照片备份」App（端口 \(port)）。请确认 App 已安装并能打开。")
        }
        if let error = reply["error"] as? String { return .fail(error) }
        return .json(reply)
    }

    static func stopBackup(_ args: McpArgs) -> McpResult {
        var body: [String: Any] = ["confirm": args.bool("confirm") ?? false]
        if let what = args.string("what") { body["what"] = what }
        guard let reply = McpKit.http(port: port, "/stop", body: body, timeout: 10) else {
            return .fail("「AI照片备份」App 没在运行，没有可停的备份。")
        }
        if let error = reply["error"] as? String { return .fail(error) }
        return .json(reply)
    }

    static func findDuplicates(_ args: McpArgs) -> McpResult {
        let body: [String: Any] = ["rescan": args.bool("rescan") ?? false, "limit": args.int("limit") ?? 20]
        guard let reply = request("/duplicates", body: body, timeout: 30) else {
            return .fail("连不上「AI照片备份」App。")
        }
        if let error = reply["error"] as? String { return .fail(error) }
        return .json(reply)
    }

    // MARK: Helpers

    static var appIsRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: runningID).isEmpty }

    /// Like McpKit.request, but launches the app with `launchedFlag` so it stays in the background.
    static func request(_ path: String, body: [String: Any]?, timeout: Double) -> [String: Any]? {
        if let r = McpKit.http(port: port, path, body: body, timeout: timeout) { return r }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-b", runningID, "--args", launchedFlag]
        try? p.run(); p.waitUntilExit()
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 1)
            if McpKit.http(port: port, "/status", body: nil, timeout: 3) != nil {
                return McpKit.http(port: port, path, body: body, timeout: timeout)
            }
        }
        return nil
    }

    static func day(_ s: String, name: String) throws -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: s) else {
            throw NSError(domain: name, code: 1, userInfo: [NSLocalizedDescriptionKey: "\(name) 要写成 YYYY-MM-DD"])
        }
        return d
    }

    static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    /// EXIF/TIFF date for images, QuickTime creation date for videos, else the file's own date.
    static func captureDate(_ file: BackupIndex.File) -> Date? {
        let url = URL(fileURLWithPath: file.path)
        if file.isImage, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            if let s = (exif?[kCGImagePropertyExifDateTimeOriginal] ?? tiff?[kCGImagePropertyTIFFDateTime]) as? String {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "yyyy:MM:dd HH:mm:ss"
                if let d = f.date(from: s) { return d }
            }
        } else if file.isVideo, let d = videoCreationDate(url) {
            return d
        }
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return [values?.creationDate, values?.contentModificationDate].compactMap { $0 }.min()
    }

    static func videoCreationDate(_ url: URL) -> Date? {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: Date?
        Task.detached {
            let asset = AVURLAsset(url: url)
            if let item = try? await asset.load(.creationDate) { out = try? await item.load(.dateValue) }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        return out
    }

    static func videoThumbnail(_ path: String) -> String? {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var image: CGImage?
        Task.detached {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 512, height: 512)
            image = try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        guard let image else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }
}

// MARK: - Local API in the running app (127.0.0.1 only)

///   GET  /status   current phase, progress, connected phones, last result
///   POST /backup   {source?, source_path?, confirm} — preview (scan) or start a backup
@MainActor
final class LocalAPI {
    static let shared = LocalAPI()
    private var listener: NWListener?
    private weak var model: BackupModel?

    func start(_ model: BackupModel) {
        self.model = model
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: PhotoBackupMCP.port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            Task { @MainActor in self?.receive(conn, buffer: Data()) }
        }
        l.start(queue: .main)
        listener = l
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                var buf = buffer
                if let data { buf.append(data) }
                if let req = Self.parse(buf) {
                    let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
                    let out = await self.route(req.method, req.path, body)
                    self.reply(conn, out)
                } else if done || error != nil {
                    conn.cancel()
                } else {
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    nonisolated static func parse(_ d: Data) -> (method: String, path: String, body: Data)? {
        guard let range = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: d[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return nil }
        let length = lines.compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].lowercased() == "content-length"
                ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        let body = d[range.upperBound...]
        guard body.count >= length else { return nil }
        return (String(first[0]), String(first[1]), Data(body.prefix(length)))
    }

    private func route(_ method: String, _ path: String, _ body: [String: Any]) async -> [String: Any] {
        guard let model else { return ["error": "App 还没准备好"] }
        switch (method, path) {
        case ("GET", "/status"): return model.mcpStatus()
        case ("POST", "/backup"): return await model.mcpBackup(body)
        case ("POST", "/stop"): return model.mcpStop(body)
        case ("POST", "/duplicates"): return DuplicateBrowser.shared.mcp(body)
        default: return ["error": "没有这个接口"]
        }
    }

    private func reply(_ conn: NWConnection, _ obj: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }
}

extension BackupModel {
    private static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var sourceDescription: String {
        switch source {
        case .folder(let url): "folder: \(url.path)"
        case .device(let id): "phone: \(devices.device(id)?.name ?? id)"
        case nil: "none"
        }
    }

    private func mcpTimeLeft(_ timeLeft: TimeLeft?, paused: Bool) -> [String: Any] {
        guard let timeLeft else { return ["time_left": "正在估算"] }
        // No finish time while nothing moves.
        if paused { return ["waiting_for_phone": true, "time_left_minutes": Int(timeLeft.seconds / 60)] }
        var out: [String: Any] = ["time_left_minutes": Int(timeLeft.seconds / 60), "estimated_finish": timeLeft.finishText]
        if let speed = timeLeft.bytesPerSecond { out["speed"] = Self.bytes(Int64(speed)) + "/s" }
        return out
    }

    func mcpStatus() -> [String: Any] {
        // The import is a lane of its own; `phase` names it only when nothing else runs.
        var out: [String: Any] = ["phase": isImporting && !isBusy ? "importing" : "\(phase)", "source": sourceDescription,
                                  "backup_location": destinationURL?.path ?? "none"]
        out["phones_connected"] = devices.devices.map { d -> [String: Any] in
            let state: String = switch d.state {
            case .connecting: "connecting"
            case .locked: "locked (unlock and trust this Mac)"
            case .reading(let n): "reading list (\(n) so far)"
            case .ready(let n): "ready (\(n) items)"
            case .failed(let e): "failed: \(e)"
            }
            var phone: [String: Any] = ["name": d.name, "state": state]
            if let drops = devices.drops[d.id]?.recent(), drops > 0 { phone["usb_drops_last_10_minutes"] = drops }
            let breaking = (devices.lostReading[d.id] ?? [:]).filter { $0.value > 1 }.keys.sorted()
            if !breaking.isEmpty { phone["files_that_break_the_connection"] = breaking }
            return phone
        }
        if phase == .backingUp, let plan {
            var progress: [String: Any] = ["files_done": processedFiles, "files_total": plan.files.count,
                               "bytes_done": Self.bytes(processedBytes), "bytes_total": Self.bytes(plan.totalBytes),
                               "percent": wholePercent(fractionComplete), "current_file": currentFile,
                               "continuing_interrupted": isResuming]
            progress.merge(mcpTimeLeft(timeLeft, paused: isWaitingForPhone)) { $1 }
            out["progress"] = progress
        }
        if let currentImport {
            out["import_progress"] = (["name": currentImport.name, "stage": "\(importStage)", "done": importDone,
                                       "total": importTotal] as [String: Any]).merging(mcpTimeLeft(importTimeLeft, paused: importIsWaitingForPhone)) { $1 }
            if !importQueue.isEmpty { out["import_queue"] = importQueue.map(\.name) }
        }
        let waiting = unfinishedImports.filter { !isRunningOrQueued($0) }
        if !waiting.isEmpty { out["unfinished_imports"] = waiting.map { ["name": $0.name, "backup_location": $0.destination] } }
        if !unfinished.isEmpty, !isBusy {
            out["unfinished_backups"] = unfinished.map { ["name": $0.name, "backup_location": $0.destination] }
        }
        if let report {
            out["last_result"] = ["backup_folder": report.backupDirectory.path, "copied": report.copied,
                                  "unchanged": report.unchanged, "duplicates_skipped": report.duplicates,
                                  "bytes_copied": Self.bytes(report.bytesCopied), "errors": report.errors.count,
                                  "first_errors": Array(report.errors.prefix(5)), "cancelled": report.cancelled]
        }
        if let importReport {
            out["last_import"] = ["imported": importReport.imported, "already_in_photos": importReport.alreadyInPhotos,
                                  "errors": importReport.errors.count]
        }
        if let alertMessage { out["message"] = alertMessage }
        return out
    }

    /// Preview (scan) or start a backup on behalf of Claude. Never deletes anything and skips the
    /// review of large videos (which is only for deleting through Photos).
    func mcpStop(_ body: [String: Any]) -> [String: Any] {
        let running = [phase == .backingUp ? "backup" : nil, isImporting ? "import" : nil].compactMap { $0 }
        guard !running.isEmpty else { return ["error": "现在没有在跑的备份或导入。"] }
        let wanted = body["what"] as? String
        if wanted == nil, running.count > 1 {
            return ["error": "备份和导入都在跑，用 what 说明停哪个：backup 或 import。", "running": running]
        }
        let target = wanted ?? running[0]
        guard running.contains(target) else { return ["error": "\(target) 现在没有在跑。", "running": running] }
        let what = target == "import" ? "导入" : "备份"
        guard body["confirm"] as? Bool == true else {
            return ["status": "正在\(what)，带 confirm: true 才会停。已经存好的文件会留着。", "files_done": target == "import" ? importDone : processedFiles]
        }
        if target == "import" {
            stopImport()
            return ["status": "已停止导入。已经导入的都留着，再导入时会跳过。"]
        }
        cancel()
        return ["status": "已停止\(what)。已经存好的文件都留着，用 start_backup 可以接着备。"]
    }

    func mcpBackup(_ body: [String: Any]) async -> [String: Any] {
        let confirm = body["confirm"] as? Bool ?? false
        guard !isBusy else { return ["error": "App 正忙（\(phase)），稍后再试；用 get_backup_status 看进度。"] }
        guard review == nil, !confirmingStart, !confirmingImport else {
            return ["error": "App 里有一个对话框在等用户操作，请先在 App 里处理。"]
        }
        guard destinationURL != nil else { return ["error": "还没设置备份位置，请先在 App 里选择备份位置。"] }

        let wanted = body["source"] as? String
        if let path = body["source_path"] as? String {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                return ["error": "来源文件夹不存在：\(path)"]
            }
            if sourceURL?.path != path { setSource(URL(fileURLWithPath: path, isDirectory: true), remember: false) }
        } else if wanted == "phone" || (wanted == nil && !devices.devices.isEmpty) {
            guard let phone = devices.devices.first else { return ["error": "没有连接手机。用数据线连上并解锁手机后再试。"] }
            if case .device(let id) = source, id == phone.id {} else { setSourceDevice(phone.id) }
        } else {
            guard let saved = UserDefaults.standard.string(forKey: "sourcePath"),
                  FileManager.default.fileExists(atPath: saved) else {
                return ["error": "没有连接手机，也没有保存的来源文件夹；可以用 source_path 指定一个文件夹。"]
            }
            if sourceURL?.path != saved { setSource(URL(fileURLWithPath: saved, isDirectory: true)) }
        }

        alertMessage = nil
        await waitForEarlierPhones()
        guard !isBusy else { return ["error": "App 正忙，稍后再试。"] }
        scan()
        let deadline = Date.now.addingTimeInterval(200)
        while phase == .scanning, Date.now < deadline { try? await Task.sleep(for: .milliseconds(200)) }
        guard phase == .ready, let plan else {
            if phase == .scanning { return ["error": "扫描超时（手机文件很多时会这样），稍后再试。"] }
            return ["error": alertMessage ?? "扫描失败。"]
        }

        let existing = plan.likelyDuplicates
        var summary: [String: Any] = [
            "source": sourceDescription,
            "backup_folder": plan.backupDirectory.path,
            "files": plan.files.count,
            "size": Self.bytes(plan.totalBytes),
            "already_backed_up_estimate": ["files": existing.count, "size": Self.bytes(existing.bytes)],
            "import_to_photos_after_backup": importToPhotos,
        ]
        if let freeSpace { summary["free_space"] = Self.bytes(freeSpace) }
        if let sourcePhone {
            summary["done_before"] = PhotoBackupMCP.describe(sourcePhone)
            if confirm, body["again"] as? Bool != true {
                return ["error": "这部手机已经处理过（\(sourcePhone.statusText)），没有开始。确实要重新备份，再带上 again: true。"]
            }
        }
        guard confirm else {
            summary["status"] = "预览：还没开始。确认后用 confirm: true 再调一次。"
            return summary
        }
        startBackup()
        summary["status"] = phase == .backingUp ? "已开始备份，用 get_backup_status 看进度。" : "没能开始（\(phase)）。"
        return summary
    }
}

// MARK: - One-click setup (app menu)

extension PhotoBackupMCP {
    /// Registers `--mcp` with the MCP gateway (MCP-SPEC 6; Claude reaches it through the gateway).
    @MainActor static func connectToClaude() {
        let alert = NSAlert()
        do {
            McpKit.installGateway(name: name, title: "AI照片备份", version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            try McpKit.installCLI(name: name)
            alert.messageText = String(localized: "Connected to Claude")
            alert.informativeText = String(localized: "Claude Code and the Claude desktop app can now check backups, find backed-up photos and start a backup (after a preview you confirm). Restart Claude to load it. The same tools are available in Terminal as the photobackup command.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.addButton(withTitle: String(localized: "Disconnect"))
            if alert.runModal() == .alertSecondButtonReturn {
                try McpKit.uninstallClaude(name: name)
                McpKit.uninstallCLI(name: name)
            }
        } catch {
            alert.messageText = String(localized: "Could not connect to Claude")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
