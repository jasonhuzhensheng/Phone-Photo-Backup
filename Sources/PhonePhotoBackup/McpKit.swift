// McpKit.swift — 给 Jason 的 App 加 MCP 的通用代码（自包含，只依赖 Foundation / ImageIO）。
// 规范见同目录 MCP-SPEC.md。样板实现：AI作图（~/Documents/AI project/AI作图moss）。
//
// 用法（main 或 App.init 的最前面）：
//   if CommandLine.arguments.contains("--mcp") {
//       McpKit.serve(name: "diskclean", title: "AI磁盘清理", version: "1.0",
//                    instructions: "……什么时候用、先调哪个工具……",
//                    tools: [
//                        McpTool(name: "scan", description: "……", properties: ["path": .string("要扫描的目录")]) { args in
//                            .text(try doScan(args.string("path") ?? NSHomeDirectory()))
//                        },
//                    ])
//   }
//   // App 里的「设置 → MCP 接入」：McpKit.installClaude(name:) 一键写入 Claude Code + Claude 桌面版
//
// 工具需要 App 正在运行的状态时：App 开一个 127.0.0.1 的本机接口，工具里用 McpKit.request(...) 调它，
// 连不上会用 bundleID 在后台打开 App 再重试（同 AI作图）。

import Foundation
import ImageIO

// MARK: - 工具定义

enum McpParam {
    case string(String), integer(String), number(String), boolean(String)
    case stringArray(String)
    case enumeration([String], String)

    var schema: [String: Any] {
        switch self {
        case .string(let d): return ["type": "string", "description": d]
        case .integer(let d): return ["type": "integer", "description": d]
        case .number(let d): return ["type": "number", "description": d]
        case .boolean(let d): return ["type": "boolean", "description": d]
        case .stringArray(let d): return ["type": "array", "items": ["type": "string"], "description": d]
        case .enumeration(let v, let d): return ["type": "string", "enum": v, "description": d]
        }
    }
}

struct McpArgs {
    let raw: [String: Any]
    func string(_ k: String) -> String? { raw[k] as? String }
    func int(_ k: String) -> Int? { (raw[k] as? Int) ?? (raw[k] as? Double).map(Int.init) ?? (raw[k] as? String).flatMap(Int.init) }
    func double(_ k: String) -> Double? { (raw[k] as? Double) ?? (raw[k] as? Int).map(Double.init) }
    func bool(_ k: String) -> Bool? { (raw[k] as? Bool) ?? (raw[k] as? String).map { $0 == "true" } }
    func strings(_ k: String) -> [String] { raw[k] as? [String] ?? [] }
}

struct McpResult {
    var content: [[String: Any]]
    var isError = false

    static func text(_ s: String) -> McpResult { McpResult(content: [["type": "text", "text": s]]) }
    static func fail(_ s: String) -> McpResult { McpResult(content: [["type": "text", "text": s]], isError: true) }
    static func json(_ o: Any) -> McpResult { .text(McpKit.pretty(o)) }
    /// 文字 + 若干张图片预览（长边 ≤1280 的 JPEG）
    static func images(_ s: String, paths: [String], max: Int = 4) -> McpResult {
        var c: [[String: Any]] = [["type": "text", "text": s]]
        for p in paths.prefix(max) { if let b = McpKit.jpegPreview(p) { c.append(["type": "image", "mimeType": "image/jpeg", "data": b]) } }
        return McpResult(content: c)
    }

    var dict: [String: Any] { isError ? ["content": content, "isError": true] : ["content": content] }
}

struct McpTool {
    let name: String
    let description: String
    let properties: [String: McpParam]
    let required: [String]
    /// 只读工具：查询类为 true；会改东西（删除、发送、写入）的必须为 false
    let readOnly: Bool
    let run: (McpArgs) throws -> McpResult

    init(name: String, description: String, properties: [String: McpParam] = [:], required: [String] = [],
         readOnly: Bool = true, run: @escaping (McpArgs) throws -> McpResult) {
        self.name = name; self.description = description; self.properties = properties
        self.required = required; self.readOnly = readOnly; self.run = run
    }

    var schema: [String: Any] {
        var input: [String: Any] = ["type": "object", "properties": properties.mapValues { $0.schema }]
        if !required.isEmpty { input["required"] = required }
        return ["name": name, "description": description, "inputSchema": input,
                "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly]]
    }
}

// MARK: - 服务端

enum McpKit {
    nonisolated(unsafe) private static var info: [String: Any] = [:]
    nonisolated(unsafe) private static var instructions = ""
    nonisolated(unsafe) private static var tools: [McpTool] = []

    /// 标准输入输出模式：读一行 JSON-RPC、回一行。stdout 只能写协议消息，日志一律写 stderr。
    static func serve(name: String, title: String, version: String, instructions: String, tools: [McpTool]) -> Never {
        configure(name: name, title: title, version: version, instructions: instructions, tools: tools)
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let d = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            if let out = handle(msg), let o = try? JSONSerialization.data(withJSONObject: out) {
                FileHandle.standardOutput.write(o + Data("\n".utf8))
            }
        }
        exit(0)
    }

    /// 只配置不进循环：给 App 自己的 HTTP /mcp 端点用，收到请求后调 handle(_:)
    static func configure(name: String, title: String, version: String, instructions: String, tools: [McpTool]) {
        info = ["name": name, "title": title, "version": version]
        self.instructions = instructions
        self.tools = tools
    }

    /// 处理一条 JSON-RPC 消息；通知（没有 id）返回 nil
    static func handle(_ msg: [String: Any]) -> [String: Any]? {
        guard let id = msg["id"] else { return nil }
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            result = ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                      "capabilities": ["tools": [:]], "serverInfo": info, "instructions": instructions]
        case "tools/list":
            result = ["tools": tools.map(\.schema)]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard let t = tools.first(where: { $0.name == name }) else { result = McpResult.fail("未知工具 \(name)").dict; break }
            do { result = try t.run(McpArgs(raw: params["arguments"] as? [String: Any] ?? [:])).dict }
            catch { result = McpResult.fail("出错：\(error.localizedDescription)").dict }
        case "ping":
            result = [:]
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "未知方法 \(method)"]]
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    // MARK: 调用正在运行的 App（本机接口）

    /// 请求 App 的 127.0.0.1 接口；连不上就用 bundleID 在后台打开 App，最多等 wait 秒
    static func request(port: UInt16, _ path: String, body: [String: Any]? = nil, bundleID: String? = nil,
                        timeout: Double = 30, wait: Int = 40) -> [String: Any]? {
        if let r = http(port: port, path, body: body, timeout: timeout) { return r }
        guard let bundleID else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-b", bundleID]
        try? p.run(); p.waitUntilExit()
        for _ in 0..<wait {
            Thread.sleep(forTimeInterval: 1)
            if let r = http(port: port, path, body: body, timeout: timeout) { return r }
        }
        return nil
    }

    static func http(port: UInt16, _ path: String, body: [String: Any]?, timeout: Double = 30) -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        if let body {
            req.httpMethod = "POST"
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: [String: Any]?
        URLSession.shared.dataTask(with: req) { d, _, _ in
            if let d { out = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
            sem.signal()
        }.resume()
        sem.wait()
        return out
    }

    // MARK: 工具函数

    static func pretty(_ o: Any) -> String {
        guard JSONSerialization.isValidJSONObject(o),
              let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return "\(o)" }
        return String(decoding: d, as: UTF8.self)
    }

    static func jpegPreview(_ path: String, maxPixel: Int = 1280) -> String? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }

    // MARK: - 一键接入 Claude

    static var executable: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }
    static var claudeCodeConfig: String { NSHomeDirectory() + "/.claude.json" }
    static var claudeDesktopConfig: String { NSHomeDirectory() + "/Library/Application Support/Claude/claude_desktop_config.json" }

    static func isInstalled(name: String, config: String) -> Bool {
        guard let d = FileManager.default.contents(atPath: config),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
        return (o["mcpServers"] as? [String: Any])?[name] != nil
    }

    /// 写入 Claude Code（用户级）和 Claude 桌面版。改前在同目录备份 .<name>-backup。
    /// 只增改自己这一项，其他内容原样保留；文件不是合法 JSON 就不动并抛错。
    /// Claude Code 优先用它自己的 `claude mcp add` 命令（~/.claude.json 正在被 Claude Code 频繁读写，直接改容易被覆盖），
    /// 找不到 claude 命令才直接改文件。
    static func installClaude(name: String, args: [String] = ["--mcp"]) throws {
        _ = claudeCLI(["mcp", "remove", "-s", "user", name])
        if claudeCLI(["mcp", "add", "-s", "user", name, "--", executable] + args) != 0 {
            try upsert(path: claudeCodeConfig, name: name, entry: ["type": "stdio", "command": executable, "args": args], desktop: false)
        }
        try upsert(path: claudeDesktopConfig, name: name, entry: ["command": executable, "args": args], desktop: true)
    }

    static func uninstallClaude(name: String) throws {
        if claudeCLI(["mcp", "remove", "-s", "user", name]) != 0 {
            try upsert(path: claudeCodeConfig, name: name, entry: nil, desktop: false)
        }
        try upsert(path: claudeDesktopConfig, name: name, entry: nil, desktop: true)
    }

    /// 运行 claude 命令，返回退出码；找不到命令返回 -1
    @discardableResult
    static func claudeCLI(_ args: [String]) -> Int32 {
        let home = NSHomeDirectory()
        guard let bin = [home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return -1 }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func upsert(path: String, name: String, entry: [String: Any]?, desktop: Bool) throws {
        let fm = FileManager.default
        if desktop {
            let dir = (path as NSString).deletingLastPathComponent
            guard fm.fileExists(atPath: dir) else { return }   // 没装 Claude 桌面版
        }
        var root: [String: Any] = [:]
        if let d = fm.contents(atPath: path), !d.isEmpty {
            guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                throw NSError(domain: "McpKit", code: 1, userInfo: [NSLocalizedDescriptionKey: "配置文件不是有效的 JSON，没有改动：\(path)"])
            }
            root = o
            let bak = path + ".\(name)-backup"
            try? fm.removeItem(atPath: bak); try? fm.copyItem(atPath: path, toPath: bak)
        } else if entry == nil { return }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        if let entry { servers[name] = entry } else { servers.removeValue(forKey: name) }
        root["mcpServers"] = servers
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
        try out.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
