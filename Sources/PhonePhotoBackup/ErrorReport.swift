import BackupCore
import Foundation

/// 备份引擎自己出的错报给 AI网关的统一错误队列（MCP-SPEC 11），反复出现的网关会交给 Claude 修。
/// 经 MCP 调用直接返回的错网关自己记，这里不报。用户停止、手机没连上 / 没解锁 / 拔掉、
/// 选错文件夹、备份时源文件被改这些不是代码问题，不报。
/// 只报错误描述，文件名、路径一律去掉，不带照片内容。
enum ErrorReport {
    /// 整次备份失败
    static func note(_ what: String, _ error: Error, context: String? = nil) {
        if error is CancellationError { return }
        if (error as? URLError)?.code == .cancelled { return }
        if error is DeviceBrowser.DeviceError { return }
        if error is PhotoLibraryImporter.ImportError { return }   // 没给「照片」权限
        var transient = error is URLError
        if let b = error as? BackupError {
            switch b.kind {
            case .sourceMissing, .sourceNotFolder, .overlap, .sourceChanged: return
            case .downloadIncomplete: transient = true
            default: break
            }
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) { return }
        send(what, scrub(error.localizedDescription), transient: transient, context: context)
    }

    /// 备份跑完但有文件没备上：report.errors 每条是「相对路径: 错误」，去掉路径后按错误归类，各报一条。
    static func noteFileErrors(_ what: String, _ errors: [String], total: Int) {
        guard !errors.isEmpty else { return }
        let skip = [DeviceBrowser.DeviceError.disconnected, .notReady, .fileMissing].compactMap(\.errorDescription)
            + [BackupError(.sourceChanged), BackupError(.sourceMissing)].compactMap(\.errorDescription)
            + [ConnectionLost()].compactMap(\.errorDescription)   // 手机自己断开，不是代码问题
        let transientText = BackupError(.downloadIncomplete).errorDescription ?? ""
        var groups: [String: Int] = [:]
        for e in errors {
            let msg = e.range(of: ": ").map { String(e[$0.upperBound...]) } ?? e
            if skip.contains(msg) { continue }
            groups[scrub(msg), default: 0] += 1
        }
        for (msg, n) in groups.sorted(by: { $0.value > $1.value }).prefix(3) {
            send(what, msg, transient: msg == transientText,
                 context: "这次 \(total) 个文件里有 \(errors.count) 个没成功，其中这种错误 \(n) 个。")
        }
    }

    /// 去掉错误描述里引号中的文件名和绝对路径
    private static func scrub(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "“[^”]*”", with: "“…”", options: .regularExpression)
        out = out.replacingOccurrences(of: "\"[^\"]*\"", with: "\"…\"", options: .regularExpression)
        out = out.replacingOccurrences(of: "/[^\\s:：，,]+", with: "/…", options: .regularExpression)
        return String(out.prefix(500))
    }

    private static func send(_ what: String, _ msg: String, transient: Bool, context: String?) {
        NSLog("AI照片备份 %@ 出错：%@ %@", what, msg, context ?? "")
        McpKit.reportError(app: "photobackup", kind: what, error: msg, transient: transient, context: """
        AI照片备份（PhonePhotoBackup）后台任务出错：\(what)。\(context ?? "")
        引擎在 Sources/BackupCore/（BackupEngine.swift 文件夹备份，StagedBackup.swift 手机直连备份，PhotosImport.swift / DirectImport.swift 导入照片图库，
        PhoneReview.swift 手机查重，BackupVideos.swift 备份里的视频，AppUpdate.swift 更新），
        手机读取在 Sources/PhonePhotoBackup/DeviceBrowser.swift，调用处 BackupModel.swift、Updater.swift、ReviewView.swift、BackupVideosView.swift。
        测试只能用临时模拟文件（见 AGENTS.md），不要读真实照片。
        """)
    }
}
