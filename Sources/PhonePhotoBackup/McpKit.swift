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
// 同一套工具同时提供命令行（推荐写法，替代上面的 if）：
//   McpKit.handleCommandLine(name: ..., title: ..., version: ..., instructions: ..., tools: [...])
//   放在 main / App.init 最前面：带 --mcp 进 MCP 模式，带 --tool / --tools 跑命令行后退出，都没有就直接返回、照常启动 App。
//     App --tools                                列出工具和参数
//     App --tool scan path=~/Downloads limit=20  调一个工具（值按 JSON 解析：数字、true/false、[..] 数组，其余当字符串）
//     App --tool scan --args '{"path":"/tmp"}'   用 JSON 传参数
//     App --tool scan ... --json                 输出完整结果 JSON（脚本用）
//   改东西的工具同样先预览，带 confirm=true 才执行。出错退出码 1；图片保存到临时目录并打印路径。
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

    // MARK: 命令行入口（同一套工具）

    /// 带 --mcp：进 MCP 模式（不返回）；带 --tool / --tools：跑命令行并退出；都没有：直接返回，照常启动 App。
    static func handleCommandLine(name: String, title: String, version: String, instructions: String,
                                  tools: @autoclosure () -> [McpTool]) {
        let argv = CommandLine.arguments
        if argv.contains("--mcp") { serve(name: name, title: title, version: version, instructions: instructions, tools: tools()) }
        guard argv.contains("--tool") || argv.contains("--tools") else { return }
        configure(name: name, title: title, version: version, instructions: instructions, tools: tools())
        exit(runCLI(Array(argv.dropFirst())))
    }

    static func runCLI(_ argv: [String]) -> Int32 {
        let out = FileHandle.standardOutput
        func say(_ s: String) { out.write(Data((s + "\n").utf8)) }

        if argv.contains("--tools") || argv.last == "--tool" {
            say("\(info["title"] ?? "")（\(info["name"] ?? "")）的工具：\n")
            for t in tools {
                let req = Set(t.required)
                say("\(t.name)\(t.readOnly ? "" : "  [会改东西：先预览，confirm=true 才执行]")")
                say("  \(t.description.replacingOccurrences(of: "\n", with: "\n  "))")
                for (k, p) in t.properties.sorted(by: { $0.key < $1.key }) {
                    let s = p.schema
                    say("    \(k)=<\(s["type"] ?? "")>\(req.contains(k) ? "（必填）" : "")  \(s["description"] ?? "")")
                }
                say("")
            }
            return 0
        }

        guard let i = argv.firstIndex(of: "--tool"), i + 1 < argv.count else { log("用法：--tool <工具名> [参数=值…] [--args JSON] [--json]"); return 2 }
        let name = argv[i + 1]
        guard let tool = tools.first(where: { $0.name == name }) else {
            log("未知工具 \(name)。可用：\(tools.map(\.name).joined(separator: "、"))"); return 2
        }
        var args: [String: Any] = [:]
        var jsonOut = false
        var rest = Array(argv[(i + 2)...])
        while !rest.isEmpty {
            let a = rest.removeFirst()
            if a == "--json" { jsonOut = true; continue }
            if a == "--args", !rest.isEmpty {
                let s = rest.removeFirst()
                guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { log("--args 不是 JSON 对象"); return 2 }
                args.merge(o) { _, b in b }
                continue
            }
            guard let eq = a.firstIndex(of: "=") else { log("参数要写成 名=值：\(a)"); return 2 }
            let k = String(a[..<eq]), v = String(a[a.index(after: eq)...])
            args[k] = parseValue(v, type: tool.properties[k]?.schema["type"] as? String)
        }
        if let missing = tool.required.first(where: { args[$0] == nil }) { log("缺少必填参数 \(missing)"); return 2 }

        let result: McpResult
        do { result = try tool.run(McpArgs(raw: args)) } catch { result = .fail("出错：\(error.localizedDescription)") }

        if jsonOut {
            say(pretty(result.dict))
        } else {
            for c in result.content {
                if c["type"] as? String == "text", let t = c["text"] as? String { say(t) }
                else if c["type"] as? String == "image", let b = c["data"] as? String, let d = Data(base64Encoded: b) {
                    let ext = (c["mimeType"] as? String)?.contains("png") == true ? "png" : "jpg"
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(info["name"] ?? "mcp")-\(UUID().uuidString.prefix(8)).\(ext)")
                    try? d.write(to: url)
                    say("[图片] \(url.path)")
                }
            }
        }
        return result.isError ? 1 : 0
    }

    /// 在 ~/.local/bin/<name> 装一个短命令：`<name> <工具> 参数=值…`、`<name> --tools`。
    /// 只是转发到 App 可执行文件，App 挪位置或重装后再调一次即可。已有同名的非本工具文件时不覆盖并抛错。
    static func installCLI(name: String) throws {
        let dir = NSHomeDirectory() + "/.local/bin"
        let path = dir + "/" + name
        let marker = "# McpKit CLI shim"
        if let old = try? String(contentsOfFile: path, encoding: .utf8), !old.contains(marker) {
            throw NSError(domain: "McpKit", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(path) 已存在且不是 McpKit 装的，没有覆盖"])
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        \(marker)（\(info["title"] ?? name)）
        APP='\(executable.replacingOccurrences(of: "'", with: "'\\''"))'
        case "$1" in
          ""|-h|--help|--tools) exec "$APP" --tools ;;
          --*) exec "$APP" "$@" ;;
          *) exec "$APP" --tool "$@" ;;
        esac

        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    static func uninstallCLI(name: String) {
        let path = NSHomeDirectory() + "/.local/bin/" + name
        if let s = try? String(contentsOfFile: path, encoding: .utf8), s.contains("# McpKit CLI shim") {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// 命令行值：按参数类型转换；没有类型时尝试 JSON（数字、布尔、数组），否则当字符串。~ 开头展开成家目录。
    static func parseValue(_ v: String, type: String?) -> Any {
        let s = v.hasPrefix("~") ? (v as NSString).expandingTildeInPath : v
        switch type {
        case "string": return s
        case "integer": return Int(s) ?? s
        case "number": return Double(s) ?? s
        case "boolean": return ["true", "1", "yes", "y"].contains(s.lowercased())
        case "array":
            if let a = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Any] { return a }
            return s.split(separator: ",").map { String($0).hasPrefix("~") ? (String($0) as NSString).expandingTildeInPath : String($0) }
        default:
            if let o = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed), !(o is String) { return o }
            return s
        }
    }

    // MARK: 调用正在运行的 App（本机接口）

    /// 请求 App 的 127.0.0.1 接口；连不上就用 bundleID 在后台打开 App（不弹窗口），最多等 wait 秒
    static func request(port: UInt16, _ path: String, body: [String: Any]? = nil, bundleID: String? = nil,
                        timeout: Double = 30, wait: Int = 40) -> [String: Any]? {
        if let r = http(port: port, path, body: body, timeout: timeout) { return r }
        guard let bundleID else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-j", "-b", bundleID, "--args", "--background"]   // 后台拉起：不弹窗口、不抢焦点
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
