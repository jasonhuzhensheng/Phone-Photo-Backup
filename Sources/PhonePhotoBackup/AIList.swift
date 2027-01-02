// AIList.swift — 所有 App 共用的列表：多列表格 AITable 和单列行 AIRows，样子和用法完全一样。
// 规范见同目录 LIST-SPEC.md。改这一个文件，所有 App 的列表跟着变；App 里不要再直接写 Table / List 做内容列表。
// 依赖：只 import SwiftUI / AppKit，自包含。系统要求 macOS 14.4 起（表头对齐要 macOS 15，旧系统自动退回靠左）。
// 用法：把本文件复制进项目（和 McpKit.swift、ReopenHere.swift 一样），然后：
//
//   // 多列表格
//   AITable(id: "files", rows: files, selection: .multi($selection), columns: [
//       .text("名称", id: "name") { $0.name },
//       .number("大小", id: "size", width: .fixed(90), sortBy: { $0.size }) { Fmt.size($0.size) },
//       AIListColumn("状态", id: "state", width: .fixed(90)) { f in AIListTag(f.state) },
//   ])
//   .search { $0.name }                       // 顶上出统一的搜索框，按这段文字筛
//   .sorted(by: "name")                       // 默认排序（用户点表头后记住他的选择）
//   .pinnedFirst { $0.isFolder }              // 文件夹永远排前面
//   .rowMenu { rows in Button("删除…") { ask(rows) } }   // 右键菜单，rows 是右键点中的那几行
//   .onOpen { rows in open(rows) }            // 双击和回车
//   .onDelete { rows in ask(rows) }           // Delete 键
//   .empty("空文件夹", systemImage: "folder", hint: "把文件拖进来")
//   .loading(model.loading).failed(model.error) { reload() }
//   .loadMore(hasMore: more, loading: loadingMore) { fetchNext() }
//   .onReorder(movable: { !$0.running }) { rows, move in store.reorder(rows.map(\.id), move) }   // 手工排序（排队的列表）
//
//   // 单列行（一行里多行文字、标签、按钮），后面能接的东西和上面一模一样
//   AIRows(id: "tasks", rows: tasks, selection: .single($current)) { t in TaskRow(task: t) }
//       .search { $0.title }.rowMenu { ... }.onOpen { ... }
//   // 分组：AIRows(id:sections:) 传 [AIListSection]；组名右边要按钮接 .accessory { }，组名下面要一行进度或说明接 .note { }
//
// 注意：
//   1. id 每个列表起一个不重复的英文名：列的显示/隐藏、列宽、排序都按它存在 UserDefaults（AIList.<id>.…）。
//   2. .search / .rowMenu 这些要直接接在 AITable / AIRows 后面，写在 .frame、.padding 等系统修饰符之前。
//   3. 不传 selection 时列表自己记选中，点一下照样选中、右键和键盘照样能用。
//   4. 行里的次要文字用 .aiSecondary()，数字用 .aiNumber()，图标加名字用 AIListLabel，小标签用 AIListTag，不要自己配颜色字号。
//   5. 表格里系统不提供悬停变色（和访达一样），两种形态都不做悬停高亮，保持一致。
//   6. 列宽、显示哪些列是按 id 记的：同一个列表用在宽窄不同的几个地方，每处用不同的 id；列的组成不同也用不同的 id
//      （系统的 Table 建好后不会增减列，列变了本组件会重建表格）。
//   7. 2026-12-20 在 AI存储云 上实测过：显示、选中、排序、搜索、筛选无结果、Esc 清搜索、输入字母跳转、回车主操作。
//      鼠标双击、右键、Delete、表头点击、「⋯」菜单当时屏幕锁着没能点，用的是系统原生接口。
//   8. 手工排序（.onReorder）：拖动换位（AIRows；AITable 先不支持拖动），右键自动多出「排到最前 / 上移 / 下移 / 排到最后」，
//      键盘 ⌥↑ ⌥↓ 上下移、⌥⌘↑ ⌥⌘↓ 到最前最后。列表只告诉 App「哪几行、往哪挪」，真正的顺序由 App 改并存盘；
//      App 用 AIListOrder.moved 算新顺序，和列表判断「能不能挪」用的是同一个函数。搜索或按别的列排序时自动停用并在顶上提示。

import SwiftUI
import AppKit

/// 组件自带的文字：键就是中文原文。只有中文的 App 什么都不用做；中英双语的 App 在 en.lproj/Localizable.strings 里写 "搜索" = "Search"; 这样的行。
func aiListText(_ key: String) -> String { Bundle.main.localizedString(forKey: key, value: key, table: nil) }

// MARK: - 统一的数值（改这里，所有列表一起变）

/// 行距：所有列表共用一个设置（AIList.density），在任意列表右上角的「⋯」里改。
enum AIListDensity: String, CaseIterable, Identifiable {
    case compact, standard, roomy
    var id: String { rawValue }
    var title: String { aiListText(["compact": "紧凑", "standard": "标准", "roomy": "宽松"][rawValue] ?? rawValue) }
    /// 表格单元格上下各加多少（系统行高 24 起）
    var tablePadding: CGFloat { self == .compact ? 0 : self == .standard ? 2 : 5 }
    /// 单列行上下各加多少
    var rowPadding: CGFloat { self == .compact ? 1 : self == .standard ? 4 : 7 }
    static let key = "AIList.density"
}

enum AIListMetrics {
    /// 正文 13 号（系统 body），次要说明 11 号（系统 caption）
    static let font: Font = .body
    static let captionFont: Font = .caption
    static let barPaddingH: CGFloat = 10
    static let barPaddingV: CGFloat = 6
    static let searchWidth: CGFloat = 240
    static let iconWidth: CGFloat = 18
}

extension View {
    /// 次要文字：系统次要色
    func aiSecondary() -> some View { foregroundStyle(.secondary) }
    /// 数字：等宽数字、次要色
    nonisolated func aiNumber() -> some View { monospacedDigit().foregroundStyle(.secondary) }
}

/// 图标加一行名字（名称列、行标题都用它）
struct AIListLabel: View {
    let title: String
    let systemImage: String
    var tint: Color = .secondary
    init(_ title: String, systemImage: String, tint: Color = .secondary) {
        self.title = title; self.systemImage = systemImage; self.tint = tint
    }
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).foregroundStyle(tint).frame(width: AIListMetrics.iconWidth)
            Text(title).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// 小标签（状态、类型）
struct AIListTag: View {
    let text: String
    var color: Color = .secondary
    init(_ text: String, color: Color = .secondary) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(AIListMetrics.captionFont).foregroundStyle(color).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.12), in: Capsule())
    }
}

/// 统一样式的搜索框。列表自带的就是它；App 里别处要放搜索框也用它，样子才一样。
struct AISearchField: View {
    @Binding var text: String
    var prompt = "搜索"
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain).focused($focused)
                .onExitCommand {
                    if !text.isEmpty { text = "" }
                    else if NSApp.keyWindow?.sheetParent != nil { dismiss() }   // 在弹窗里：没字可清就关弹窗，和「取消」一样
                    else { focused = false }
                }
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("清除搜索")
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(focused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor)))
        // ⌘F 跳到搜索框
        .background(Button("") { focused = true }.keyboardShortcut("f", modifiers: .command).opacity(0).frame(width: 0, height: 0))
    }
}

// MARK: - 选中、分组、列

/// 选中方式：不关心（列表自己记）、单选、多选
enum AIListSelection<ID: Hashable> {
    case own
    case single(Binding<ID?>)
    case multi(Binding<Set<ID>>)
}

/// AIRows 的一组
struct AIListSection<Row: Identifiable>: Identifiable {
    let id: String
    var title: String
    var systemImage: String?
    /// 组名后面带不带「（几项）」
    var showsCount: Bool
    var rows: [Row]
    /// 组名右边的小按钮（全选、全不选……）
    var accessory: AnyView?
    /// 组名下面的一行说明（进度、出错、这组是空的）。给了 accessory 或 note 的组，没有内容也照样显示
    var note: AnyView?
    init(_ title: String, id: String? = nil, systemImage: String? = nil, showsCount: Bool = true, rows: [Row]) {
        self.id = id ?? title; self.title = title; self.systemImage = systemImage; self.showsCount = showsCount; self.rows = rows
    }
    var header: String { showsCount ? String(format: aiListText("%1$@（%2$lld）"), title, Int64(rows.count)) : title }
    func accessory<A: View>(@ViewBuilder _ content: () -> A) -> Self {
        var x = self; x.accessory = AnyView(content()); return x
    }
    func note<N: View>(@ViewBuilder _ content: () -> N) -> Self {
        var x = self; x.note = AnyView(content()); return x
    }
}

/// 表格的一列
struct AIListColumn<Row: Identifiable>: Identifiable {
    enum Width {
        /// 弹性列（名称这类）：几个弹性列平分剩下的宽度。ideal 一般不给，给了窗口窄时会挤出横向滚动条
        case flex(min: CGFloat = 120, ideal: CGFloat? = nil)
        /// 固定宽度（大小、日期、状态）
        case fixed(CGFloat)
        case range(min: CGFloat, ideal: CGFloat, max: CGFloat)
        var values: (CGFloat?, CGFloat?, CGFloat?) {
            switch self {
            case .flex(let a, let b): (a, b, nil)
            case .fixed(let w): (w, w, w)
            case .range(let a, let b, let c): (a, b, c)
            }
        }
    }
    enum Align { case leading, center, trailing
        var frame: Alignment { self == .leading ? .leading : self == .center ? .center : .trailing }
    }

    let id: String
    let title: String
    var width: Width
    var align: Align
    /// 能不能被用户隐藏（名称列一般不能）
    var hideable: Bool
    /// 升序比较；nil = 这一列不能排序
    var less: ((Row, Row) -> Bool)?
    var cell: (Row) -> AnyView

    init<V: View>(_ title: String, id: String? = nil, width: Width = .flex(), align: Align = .leading,
                  hideable: Bool = true, @ViewBuilder cell: @escaping (Row) -> V) {
        self.id = id ?? title; self.title = title; self.width = width; self.align = align
        self.hideable = hideable; self.cell = { AnyView(cell($0)) }
    }

    /// 让这一列可以排序：给一个能比大小的值
    func sortable<C: Comparable>(by key: @escaping (Row) -> C) -> Self {
        var c = self; c.less = { key($0) < key($1) }; return c
    }
    /// 按文字排序（和访达一样：不分大小写，数字按大小，file2 排在 file10 前）
    func sortable(byText key: @escaping (Row) -> String) -> Self {
        var c = self; c.less = { key($0).localizedStandardCompare(key($1)) == .orderedAscending }; return c
    }

    /// 一行文字的列，默认可按这段文字排序
    static func text(_ title: String, id: String? = nil, width: Width = .flex(), secondary: Bool = false,
                     hideable: Bool = true, sortable: Bool = true, _ value: @escaping (Row) -> String) -> Self {
        let c = AIListColumn(title, id: id, width: width, hideable: hideable) { row in
            Text(value(row)).lineLimit(1).truncationMode(.middle).foregroundStyle(secondary ? .secondary : .primary)
        }
        return sortable ? c.sortable(byText: value) : c
    }
    /// 数字列：靠右、等宽数字、次要色；sortBy 给真正的数值
    static func number<C: Comparable>(_ title: String, id: String? = nil, width: Width = .fixed(90),
                                      sortBy: @escaping (Row) -> C, _ text: @escaping (Row) -> String) -> Self {
        AIListColumn(title, id: id, width: width, align: .trailing) { row in
            Text(text(row)).lineLimit(1).aiNumber()
        }.sortable(by: sortBy)
    }
}

/// AIRows 的排序选项（单列行没有表头，排序放在「⋯」菜单里）
struct AIListSortChoice<Row> {
    let id: String
    let title: String
    let less: (Row, Row) -> Bool
    init<C: Comparable>(_ title: String, id: String? = nil, by key: @escaping (Row) -> C) {
        self.id = id ?? title; self.title = title; self.less = { key($0) < key($1) }
    }
    init(_ title: String, id: String? = nil, byText key: @escaping (Row) -> String) {
        self.id = id ?? title; self.title = title
        self.less = { key($0).localizedStandardCompare(key($1)) == .orderedAscending }
    }
}

/// 表格用的排序器（系统表头点击排序要它）
struct AIListSort<Row>: SortComparator, Hashable, @unchecked Sendable {
    var column: String
    var order: Foundation.SortOrder = .forward
    var less: ((Row, Row) -> Bool)?
    func compare(_ a: Row, _ b: Row) -> ComparisonResult {
        guard let less else { return .orderedSame }
        let up = less(a, b), down = less(b, a)
        if up == down { return .orderedSame }
        return (up == (order == .forward)) ? .orderedAscending : .orderedDescending
    }
    static func == (a: Self, b: Self) -> Bool { a.column == b.column && a.order == b.order }
    func hash(into h: inout Hasher) { h.combine(column); h.combine(order == .forward) }
}

// MARK: - 手工排序

/// 往哪挪：最前、最后、上移一位、下移一位、放到某一行前面 / 后面
enum AIListMove<ID: Hashable>: Equatable {
    case first, last, up, down
    case before(ID), after(ID)
    /// 换一种 id（列表行的 id 换成 App 里任务的 id）
    func map<T: Hashable>(_ f: (ID) -> T) -> AIListMove<T> {
        switch self {
        case .first: .first
        case .last: .last
        case .up: .up
        case .down: .down
        case .before(let i): .before(f(i))
        case .after(let i): .after(f(i))
        }
    }
}

/// 手工排序的算法（纯函数，没有界面）。列表用它判断「能不能这样挪」，App 用它算新顺序，两边结果一致。
enum AIListOrder {
    /// order：现在的顺序；moving：要挪的（可以多个，挪完保持它们之间原来的先后，挨在一起）；
    /// fixed：不能动的（比如正在做的那条），它们留在原来的位置上，别的行也不能挤到它们的位置。
    /// 返回新顺序；挪不了（已经在头 / 尾、要挪的里有固定的、目标不在列表里或是固定的、顺序没变）返回 nil。
    static func moved<ID: Hashable>(_ order: [ID], moving: [ID], to move: AIListMove<ID>, fixed: Set<ID> = []) -> [ID]? {
        let pick = Set(moving)
        guard !pick.isEmpty, pick.isDisjoint(with: fixed) else { return nil }
        let free = order.filter { !fixed.contains($0) }
        let block = free.filter { pick.contains($0) }
        guard block.count == pick.count else { return nil }
        var rest = free.filter { !pick.contains($0) }
        let at: Int
        switch move {
        case .first: at = 0
        case .last: at = rest.count
        case .up:
            guard let p = free.firstIndex(of: block[0]) else { return nil }
            at = max(0, p - 1)
        case .down:
            guard let p = free.lastIndex(of: block[block.count - 1]) else { return nil }
            at = min(rest.count, free[..<p].filter { !pick.contains($0) }.count + 1)
        case .before(let t):
            guard let i = rest.firstIndex(of: t) else { return nil }
            at = i
        case .after(let t):
            guard let i = rest.firstIndex(of: t) else { return nil }
            at = i + 1
        }
        rest.insert(contentsOf: block, at: at)
        var next = rest.makeIterator()
        let out = order.map { fixed.contains($0) ? $0 : (next.next() ?? $0) }
        return out == order ? nil : out
    }

    /// 把新顺序套回完整的数组：all 里属于 order 的那些元素按 order 重新排，占的还是它们原来的那些位置；别的元素不动。
    /// 例：数组里混着「做完的、在做的、排队的」，只把排队的那几个换位。
    static func placed<T, ID: Hashable>(_ all: [T], id: (T) -> ID, order: [ID]) -> [T] {
        let want = Set(order)
        var by: [ID: T] = [:]
        for x in all where want.contains(id(x)) { by[id(x)] = x }
        var next = order.compactMap { by[$0] }.makeIterator()
        return all.map { want.contains(id($0)) ? (next.next() ?? $0) : $0 }
    }
}

/// .onReorder 的配置
struct AIListReorderConfig<Row: Identifiable> {
    /// 只能在同一组里换位。nil = 按列表的分组（AIRows 的 section、AIGrid 的分组）；返回 nil 的行不参与排序
    var group: ((Row) -> String?)?
    /// 这一行能不能动（正在做的那条不能）
    var movable: (Row) -> Bool
    /// 用户挪了：哪几行（按显示顺序）、往哪挪。App 在这里改顺序并存盘
    var action: ([Row], AIListMove<Row.ID>) -> Void
}

/// 列表和网格共用：判断能不能挪、右键菜单、键盘、拖放
struct AIListReorderState<Row: Identifiable> {
    let listID: String
    let cfg: AIListReorderConfig<Row>
    /// 现在显示的行，按显示顺序
    let rows: [Row]
    /// 每行在列表的哪一组（cfg.group 没给时用）
    let sectionOf: [Row.ID: String]
    /// 现在不能调顺序的原因（正在搜索、按别的排序）；nil = 可以
    let blocked: String?

    func group(_ r: Row) -> String? {
        if let g = cfg.group { return g(r) }
        return sectionOf[r.id] ?? ""
    }
    private func ok(_ r: Row) -> Bool { group(r) != nil && cfg.movable(r) }

    /// 这几行能不能这样挪
    func can(_ picked: [Row], _ move: AIListMove<Row.ID>) -> Bool {
        guard blocked == nil, let first = picked.first, let g = group(first), picked.allSatisfy({ group($0) == g }) else { return false }
        let peers = rows.filter { group($0) == g }
        let fixed = Set(peers.filter { !cfg.movable($0) }.map(\.id))
        return AIListOrder.moved(peers.map(\.id), moving: picked.map(\.id), to: move, fixed: fixed) != nil
    }
    @discardableResult func run(_ picked: [Row], _ move: AIListMove<Row.ID>) -> Bool {
        guard can(picked, move) else { return false }
        cfg.action(picked, move)
        return true
    }

    /// 右键菜单里自动多出来的四项。vertical：行列表写「上移 / 下移」，网格写「前移 / 后移」
    @MainActor @ViewBuilder func menu(_ picked: [Row], vertical: Bool = true) -> some View {
        if picked.contains(where: ok) {
            Divider()
            if let blocked {
                Button(blocked) {}.disabled(true)
            } else {
                Button("排到最前") { run(picked, .first) }.disabled(!can(picked, .first))
                Button(vertical ? "上移" : "前移") { run(picked, .up) }.disabled(!can(picked, .up))
                Button(vertical ? "下移" : "后移") { run(picked, .down) }.disabled(!can(picked, .down))
                Button("排到最后") { run(picked, .last) }.disabled(!can(picked, .last))
            }
        }
    }

    /// 键盘：⌥↑ 上移、⌥↓ 下移、⌥⌘↑ 最前、⌥⌘↓ 最后（网格里 ⌥← ⌥→ 也算）。不是这几个键返回 nil
    func key(_ press: KeyPress, selected: [Row]) -> KeyPress.Result? {
        let m = press.modifiers
        guard m.contains(.option), !m.contains(.control), !m.contains(.shift) else { return nil }
        let up = press.key == .upArrow || press.key == .leftArrow
        guard up || press.key == .downArrow || press.key == .rightArrow else { return nil }
        // 选的不是排队里的行（比如正在做的那一组）：不管，交回列表默认处理。
        // 是排队里的但动不了（做到一半的固定行）：run 会不成，响一声，选中留在原地，不落到列表默认的「跳到头 / 尾」
        guard selected.contains(where: { group($0) != nil }) else { return nil }
        let move: AIListMove<Row.ID> = m.contains(.command) ? (up ? .first : .last) : (up ? .up : .down)
        if !run(selected, move) { NSSound.beep() }
        return .handled
    }

    // 拖放：拖的是一段文字「AIList.reorder␟列表 id␟行 id」，别的列表、别的 App 认不出来就不会收
    private static var mark: String { "AIList.reorder" }
    private func token(_ r: Row) -> String { String(describing: r.id) }
    /// 这一行拖起来带的文字；不能拖返回 nil
    func payload(_ r: Row) -> String? {
        guard blocked == nil, ok(r) else { return nil }
        return [Self.mark, listID, token(r)].joined(separator: "\u{1F}")
    }
    /// 这一行收不收别的行放上来
    func accepts(_ r: Row) -> Bool { blocked == nil && ok(r) }
    /// 把拖着的行放到 target 上：从上面拖下来的放在它后面，从下面拖上来的放在它前面。
    /// 拖的那行在选中的几行里，就把选中的（同一组、能动的）一起挪
    func drop(_ text: String, onto target: Row, selection: Set<Row.ID>) -> Bool {
        let p = text.components(separatedBy: "\u{1F}")
        guard p.count == 3, p[0] == Self.mark, p[1] == listID,
              let from = rows.firstIndex(where: { token($0) == p[2] }),
              let to = rows.firstIndex(where: { $0.id == target.id }), from != to else { return false }
        let dragged = rows[from], g = group(dragged)
        var picked = [dragged]
        if selection.count > 1, selection.contains(dragged.id) {
            picked = rows.filter { selection.contains($0.id) && group($0) == g && cfg.movable($0) }
        }
        return run(picked, from < to ? .after(target.id) : .before(target.id))
    }
}

/// 一行的拖放：能拖的行可以拖起来，能收的行在别的行拖到上面时描一圈强调色
private struct AIListDragRow: ViewModifier {
    let payload: String?
    let accepts: Bool
    let drop: (String) -> Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        if payload == nil && !accepts {
            content
        } else {
            source(content)
                .overlay { if targeted { RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2) } }
                .dropDestination(for: String.self) { items, _ in
                    guard accepts, let t = items.first else { return false }
                    return drop(t)
                } isTargeted: { targeted = $0 && accepts }
        }
    }
    @ViewBuilder private func source(_ content: Content) -> some View {
        if let payload {
            content.draggable(payload) {
                Label("调顺序", systemImage: "arrow.up.arrow.down").font(AIListMetrics.captionFont).padding(6)
            }
        } else { content }
    }
}

extension View {
    /// 列表、网格的一行 / 一格接上拖放排序（AIRows、AIGrid 自己会加，App 不用调）
    func aiReorderDrag<Row: Identifiable>(_ state: AIListReorderState<Row>?, _ row: Row, selection: Set<Row.ID>) -> some View {
        modifier(AIListDragRow(payload: state?.payload(row), accepts: state?.accepts(row) ?? false,
                               drop: { state?.drop($0, onto: row, selection: selection) ?? false }))
    }
}

// MARK: - 两种形态共用的配置和修饰符

/// 搜索的规则：空格隔开的几个词都要出现，不分大小写。App 要自己算「筛出来的是哪些」时用它，结果和列表里一致。
enum AIListFilter {
    static func terms(_ query: String) -> [String] {
        query.split(whereSeparator: { $0 == " " || $0 == "　" }).map(String.init)
    }
    static func matches(_ text: String, _ query: String) -> Bool {
        terms(query).allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }
}

struct AIListConfig<Row: Identifiable> {
    var searchKey: ((Row) -> String)?
    var searchBinding: Binding<String>?
    var searchPrompt = aiListText("搜索")
    var typeSelectKey: ((Row) -> String)?
    var menu: (([Row]) -> AnyView)?
    var open: (([Row]) -> Void)?
    var delete: (([Row]) -> Void)?
    var space: (([Row]) -> Void)?
    var emptyTitle = aiListText("这里还没有内容")
    var emptyIcon = "tray"
    var emptyHint: String?
    var loading = false
    var error: String?
    var retry: (() -> Void)?
    var hasMore = false
    var loadingMore = false
    var loadMore: (() -> Void)?
    var counts: (shown: Int, total: Int)?
    var manySections = false
    var scrollTarget: Binding<Row.ID?>?
    var focusOnAppear = false
    var zebra = true
    var showsBar = true
    var accessory: AnyView?
    var defaultSort: (id: String, ascending: Bool)?
    var pinKey: ((Row) -> Bool)?
    var sortChoices: [AIListSortChoice<Row>] = []
    var reorder: AIListReorderConfig<Row>?

    var hasSearchField: Bool { searchKey != nil || searchBinding != nil }

    func filter(_ rows: [Row], _ text: String) -> [Row] {
        guard let key = searchKey else { return rows }
        let terms = AIListFilter.terms(text)
        guard !terms.isEmpty else { return rows }
        return rows.filter { r in let t = key(r); return terms.allSatisfy { t.localizedCaseInsensitiveContains($0) } }
    }

    /// 稳定排序：置顶的在前，再按 less（可反向），相等的保持原来的先后
    func order(_ rows: [Row], less: ((Row, Row) -> Bool)?, ascending: Bool) -> [Row] {
        if less == nil && pinKey == nil { return rows }
        return rows.enumerated().sorted { a, b in
            if let pin = pinKey {
                let pa = pin(a.element), pb = pin(b.element)
                if pa != pb { return pa }
            }
            if let less {
                if less(a.element, b.element) { return ascending }
                if less(b.element, a.element) { return !ascending }
            }
            return a.offset < b.offset
        }.map(\.element)
    }
}

/// AITable 和 AIRows 都有的修饰符。都返回列表本身，所以要写在 .frame 等系统修饰符之前。
protocol AIListView: View {
    associatedtype Row: Identifiable
    var cfg: AIListConfig<Row> { get set }
}

extension AIListView {
    private func with(_ change: (inout AIListConfig<Row>) -> Void) -> Self { var v = self; change(&v.cfg); return v }

    /// 顶上出搜索框，按 key 返回的文字筛（空格隔开的几个词都要有）
    func search(prompt: String = aiListText("搜索"), _ key: @escaping (Row) -> String) -> Self {
        with { $0.searchKey = key; $0.searchPrompt = prompt }
    }
    /// 搜索词由 App 自己拿着（要去服务器搜，或别处也要用这个词）。key 不给 = 列表不筛，App 自己筛好再传 rows
    func search(text: Binding<String>, prompt: String = aiListText("搜索"), _ key: ((Row) -> String)? = nil) -> Self {
        with { $0.searchBinding = text; $0.searchKey = key; $0.searchPrompt = prompt }
    }
    /// 输入字母跳到以它开头的那一行；不设就用 search 的文字
    func typeSelect(_ key: @escaping (Row) -> String) -> Self { with { $0.typeSelectKey = key } }
    /// 右键菜单。rows 是右键点中的那几行（点在选中的行上 = 全部选中的；点空白处 = 空数组）
    func rowMenu<M: View>(@ViewBuilder _ menu: @escaping ([Row]) -> M) -> Self {
        with { $0.menu = { AnyView(menu($0)) } }
    }
    /// 双击和回车
    func onOpen(_ action: @escaping ([Row]) -> Void) -> Self { with { $0.open = action } }
    /// Delete 键（⌘⌫ 和菜单「编辑 → 删除」也走这里）。要确认的自己弹确认框
    func onDelete(_ action: @escaping ([Row]) -> Void) -> Self { with { $0.delete = action } }
    /// 空格键（预览）
    func onSpace(_ action: @escaping ([Row]) -> Void) -> Self { with { $0.space = action } }
    /// 空列表的提示
    func empty(_ title: String, systemImage: String = "tray", hint: String? = nil) -> Self {
        with { $0.emptyTitle = title; $0.emptyIcon = systemImage; $0.emptyHint = hint }
    }
    func loading(_ on: Bool) -> Self { with { $0.loading = on } }
    /// 出错：message 不是 nil 就显示出错和「重试」
    func failed(_ message: String?, retry: (() -> Void)? = nil) -> Self { with { $0.error = message; $0.retry = retry } }
    /// 滚到底加载更多
    func loadMore(hasMore: Bool, loading: Bool = false, _ action: @escaping () -> Void) -> Self {
        with { $0.hasMore = hasMore; $0.loadingMore = loading; $0.loadMore = action }
    }
    /// 分页时顶栏写的项数：rows 只是已加载的那几页，这里给全部的数（shown = 搜到的，total = 一共）
    func counts(shown: Int, total: Int) -> Self { with { $0.counts = (shown, total) } }
    /// 分组可能上百个时用（AIRows）：组标题画成普通行。系统的 Section 每多一组就把前面的组全数一遍，
    /// 几千组会卡好几秒；代价是标题不再吸在顶上
    func manySections() -> Self { with { $0.manySections = true } }
    /// 滚动到指定行：把 id 写进这个绑定，滚完自动清空
    func scroll(to target: Binding<Row.ID?>) -> Self { with { $0.scrollTarget = target } }
    /// 一出现就把键盘焦点放到列表上
    func focusOnAppear(_ on: Bool = true) -> Self { with { $0.focusOnAppear = on } }
    /// 斑马纹，默认开
    func zebra(_ on: Bool) -> Self { with { $0.zebra = on } }
    /// 顶上那一条（搜索框、数量、「⋯」），默认有；弹窗里很小的列表可以关
    func bar(_ on: Bool) -> Self { with { $0.showsBar = on } }
    /// 顶上那一条右侧放自己的按钮
    func barAccessory<A: View>(@ViewBuilder _ content: () -> A) -> Self {
        let a = AnyView(content()); return with { $0.accessory = a }
    }
    /// 默认排序：AITable 填列 id，AIRows 填排序选项 id。用户改过后记住他的
    func sorted(by id: String, ascending: Bool = true) -> Self { with { $0.defaultSort = (id, ascending) } }
    /// 这些行永远排在前面（比如文件夹）
    func pinnedFirst(_ key: @escaping (Row) -> Bool) -> Self { with { $0.pinKey = key } }
    /// AIRows 的排序选项，出现在「⋯」菜单里
    func sortChoices(_ choices: [AIListSortChoice<Row>]) -> Self { with { $0.sortChoices = choices } }
    /// 手工排序：拖动换位，右键多出「排到最前 / 上移 / 下移 / 排到最后」，键盘 ⌥↑ ⌥↓、⌥⌘↑ ⌥⌘↓。
    /// movable：这一行能不能动（正在做的不能，它的位置也不会被别的行占掉）；
    /// group：只能在同一组里换位，不给就按列表的分组，返回 nil 的行不参与；
    /// action：用户挪了哪几行（按显示顺序）、往哪挪。App 用 AIListOrder.moved 算出新顺序，改掉并存盘。
    /// 搜索或按别的排序时列表自动停用并提示。
    func onReorder(group: ((Row) -> String?)? = nil, movable: @escaping (Row) -> Bool = { _ in true },
                   _ action: @escaping ([Row], AIListMove<Row.ID>) -> Void) -> Self {
        with { $0.reorder = AIListReorderConfig(group: group, movable: movable, action: action) }
    }
}

// MARK: - 共用的小部件

/// 存在 UserDefaults 里的排序："列id|asc"
private struct AIListSortState {
    var id: String
    var ascending: Bool
    init?(raw: String, fallback: (id: String, ascending: Bool)?) {
        let p = raw.split(separator: "|").map(String.init)
        if p.count == 2 { id = p[0]; ascending = p[1] == "asc" }
        else if let f = fallback { id = f.id; ascending = f.ascending }
        else { return nil }
    }
    static func raw(_ id: String, _ ascending: Bool) -> String { id + "|" + (ascending ? "asc" : "desc") }
}

/// 顶上那一条：搜索框、加载中、自定义按钮、数量、「⋯」选项
private struct AIListBar<Row: Identifiable, Options: View>: View {
    let cfg: AIListConfig<Row>
    @Binding var search: String
    let shown: Int
    let total: Int
    let selected: Int
    /// 接了手工排序、但现在不能调（搜索中、按别的排序）的原因
    var reorderBlocked: String?
    /// 现在按某一列排着：给了就在「⋯」里出「恢复手工顺序」
    var clearSort: (() -> Void)?
    @ViewBuilder let options: () -> Options
    @AppStorage(AIListDensity.key) private var density = AIListDensity.standard.rawValue

    var body: some View {
        HStack(spacing: 8) {
            if cfg.hasSearchField {
                AISearchField(text: $search, prompt: cfg.searchPrompt).frame(maxWidth: AIListMetrics.searchWidth)
            }
            if cfg.loading && total > 0 { ProgressView().controlSize(.small) }
            if cfg.reorder != nil, let why = reorderBlocked {
                Label(why, systemImage: "arrow.up.arrow.down").font(AIListMetrics.captionFont).foregroundStyle(.secondary).lineLimit(1)
                    .help("这个列表可以手工调顺序：拖动，或 ⌥↑ ⌥↓ 上下移、⌥⌘↑ ⌥⌘↓ 到最前最后。搜索或按别的排序时看到的不是真正的顺序，所以先停用")
            }
            Spacer(minLength: 8)
            if let a = cfg.accessory { a }
            Text(countText).font(AIListMetrics.captionFont).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Menu {
                options()
                if cfg.reorder != nil {
                    Section("调顺序") {
                        Button("拖动，或 ⌥↑ ⌥↓；⌥⌘↑ ⌥⌘↓ 到最前、最后") {}.disabled(true)
                        if let clearSort { Button("恢复手工顺序", action: clearSort) }
                    }
                }
                Picker("行距", selection: $density) {
                    ForEach(AIListDensity.allCases) { Text($0.title).tag($0.rawValue) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("列表选项：显示哪些列、排序、行距")
        }
        .padding(.horizontal, AIListMetrics.barPaddingH).padding(.vertical, AIListMetrics.barPaddingV)
    }

    private var countText: String {
        if selected > 1 { return String(format: aiListText("已选 %1$lld / %2$lld 项"), Int64(selected), Int64(shown)) }
        return shown == total ? String(format: aiListText("%lld 项"), Int64(total))
            : String(format: aiListText("%1$lld / %2$lld 项"), Int64(shown), Int64(total))
    }
}

/// 列表是空的时候盖在上面的提示：加载中、出错重试、筛选无结果、空
private struct AIListStateView<Row: Identifiable>: View {
    let cfg: AIListConfig<Row>
    let isEmpty: Bool
    let filterText: String
    let clear: (() -> Void)?

    var body: some View {
        if isEmpty {
            if cfg.loading {
                ProgressView("正在加载…").controlSize(.small)
            } else if let e = cfg.error {
                ContentUnavailableView {
                    Label("加载失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(e).textSelection(.enabled)
                } actions: {
                    if let retry = cfg.retry { Button("重试", action: retry) }
                }
            } else if !filterText.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView {
                    Label("没有符合「\(filterText)」的内容", systemImage: "magnifyingglass")
                } description: {
                    Text("换个词试试。")
                } actions: {
                    if let clear { Button("清除搜索", action: clear) }
                }
            } else {
                ContentUnavailableView {
                    Label(cfg.emptyTitle, systemImage: cfg.emptyIcon)
                } description: {
                    if let h = cfg.emptyHint { Text(h) }
                }
            }
        }
    }
}

/// 列表不空但出了错、或正在加载更多时，底下的一条
private struct AIListFooter<Row: Identifiable>: View {
    let cfg: AIListConfig<Row>
    let isEmpty: Bool
    var body: some View {
        if !isEmpty, let e = cfg.error, !cfg.loading {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(e).font(AIListMetrics.captionFont).lineLimit(2).textSelection(.enabled)
                Spacer()
                if let retry = cfg.retry { Button("重试", action: retry).controlSize(.small) }
            }
            .padding(.horizontal, AIListMetrics.barPaddingH).padding(.vertical, 5)
            .background(.bar)
        } else if cfg.loadingMore {
            HStack(spacing: 6) {
                Spacer(); ProgressView().controlSize(.small)
                Text("正在加载更多…").font(AIListMetrics.captionFont).foregroundStyle(.secondary); Spacer()
            }
            .padding(.vertical, 5)
        }
    }
}

/// 排序状态里表示「手工顺序」（不按任何一列排）的写法
private let aiListManualSort = "manual|asc"

/// 两种形态各自保存的临时状态
private struct AIListLocal {
    var search = ""
    var typed = ""
    var typedAt = Date.distantPast
}

private enum AIListKeys {
    /// 正在行内的输入框里打字（或选着一段文字）：按键留给输入框，不当成列表的快捷键（⌥ 方向键、字母跳转、空格）
    @MainActor static var editingText: Bool { NSApp.keyWindow?.firstResponder is NSTextView }

    /// 键盘：空格预览、Esc 清搜索、输入字母跳转。上下、⇧ 连选、⌘A、回车由系统处理。
    static func handle<Row: Identifiable>(_ press: KeyPress, cfg: AIListConfig<Row>, rows: [Row], selected: [Row],
                                          local: inout AIListLocal, search: Binding<String>,
                                          select: (Row.ID) -> Void) -> KeyPress.Result {
        if !press.modifiers.isDisjoint(with: [.command, .control, .option]) { return .ignored }
        switch press.key {
        case .space:
            guard let space = cfg.space, !selected.isEmpty, local.typed.isEmpty || Date().timeIntervalSince(local.typedAt) > 1 else { break }
            space(selected); return .handled
        case .escape:
            if cfg.hasSearchField, !search.wrappedValue.isEmpty { search.wrappedValue = ""; return .handled }
            return .ignored
        case .return, .delete, .deleteForward, .tab, .upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, .pageUp, .pageDown:
            return .ignored
        default: break
        }
        guard let key = cfg.typeSelectKey ?? cfg.searchKey else { return .ignored }
        let ch = press.characters
        guard ch.count == 1, let u = ch.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(u) || " .-_".unicodeScalars.contains(u) else { return .ignored }
        let now = Date()
        if now.timeIntervalSince(local.typedAt) > 1 { local.typed = "" }
        if local.typed.isEmpty && ch == " " { return .ignored }
        local.typed += ch
        local.typedAt = now
        let typed = local.typed
        if let hit = rows.first(where: { key($0).range(of: typed, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil }) {
            select(hit.id)
        }
        return .handled
    }
}

private extension AIListSelection {
    /// 统一成「一组 id」的绑定；单选时只留最新点的那一个
    func binding(own: Binding<Set<ID>>) -> Binding<Set<ID>> {
        switch self {
        case .own: return own
        case .multi(let b): return b
        case .single(let b):
            return Binding(
                get: { b.wrappedValue.map { [$0] } ?? [] },
                set: { new in
                    let old = b.wrappedValue
                    b.wrappedValue = new.first(where: { $0 != old }) ?? new.first
                })
        }
    }
}

// MARK: - 多列表格

struct AITable<Row: Identifiable>: AIListView {
    let id: String
    let rows: [Row]
    let selection: AIListSelection<Row.ID>
    let columns: [AIListColumn<Row>]
    var cfg = AIListConfig<Row>()

    @State private var own = Set<Row.ID>()
    @State private var local = AIListLocal()
    @State private var jump: Row.ID?
    @FocusState private var focused: Bool
    @AppStorage private var sortRaw: String
    @AppStorage private var customization: TableColumnCustomization<Row>
    @AppStorage(AIListDensity.key) private var densityRaw = AIListDensity.standard.rawValue

    init(id: String, rows: [Row], selection: AIListSelection<Row.ID> = .own, columns: [AIListColumn<Row>]) {
        self.id = id; self.rows = rows; self.selection = selection; self.columns = columns
        _sortRaw = AppStorage(wrappedValue: "", "AIList.\(id).sort")
        _customization = AppStorage(wrappedValue: TableColumnCustomization<Row>(), "AIList.\(id).columns")
    }

    private var density: AIListDensity { AIListDensity(rawValue: densityRaw) ?? .standard }
    private var searchText: Binding<String> { cfg.searchBinding ?? $local.search }
    private var sel: Binding<Set<Row.ID>> { selection.binding(own: $own) }
    private var sortState: AIListSortState? { AIListSortState(raw: sortRaw, fallback: cfg.defaultSort) }

    private var shown: [Row] {
        let f = cfg.filter(rows, searchText.wrappedValue)
        let s = sortState
        return cfg.order(f, less: s.flatMap { st in columns.first { $0.id == st.id }?.less }, ascending: s?.ascending ?? true)
    }
    private func picked(_ ids: Set<Row.ID>, in list: [Row]) -> [Row] { list.filter { ids.contains($0.id) } }

    /// 手工排序现在能不能用：搜索中、按某一列排着都不行
    private var sortedColumn: AIListColumn<Row>? {
        guard let s = sortState, let c = columns.first(where: { $0.id == s.id }), c.less != nil else { return nil }
        return c
    }
    private func reorderState(_ list: [Row]) -> AIListReorderState<Row>? {
        guard let r = cfg.reorder else { return nil }
        let blocked = !searchText.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty ? "搜索时不能调顺序"
            : sortedColumn.map { "按「\($0.title)」排序时不能调顺序" }
        return AIListReorderState(listID: id, cfg: r, rows: list, sectionOf: [:], blocked: blocked)
    }

    private var sortOrder: Binding<[AIListSort<Row>]> {
        Binding(
            get: {
                guard let s = sortState, let c = columns.first(where: { $0.id == s.id }), c.less != nil else { return [] }
                return [AIListSort(column: c.id, order: s.ascending ? .forward : .reverse, less: c.less)]
            },
            set: { new in
                // 点了不能排序的列：不理它，表头也不出箭头
                if let f = new.first, columns.first(where: { $0.id == f.column })?.less != nil {
                    sortRaw = AIListSortState.raw(f.column, f.order == .forward)
                }
            })
    }

    var body: some View {
        let list = shown
        let reorder = reorderState(list)
        VStack(spacing: 0) {
            if cfg.showsBar {
                AIListBar(cfg: cfg, search: searchText, shown: list.count, total: rows.count, selected: sel.wrappedValue.count,
                          reorderBlocked: reorder?.blocked,
                          clearSort: cfg.reorder != nil && sortedColumn != nil ? { sortRaw = aiListManualSort } : nil) {
                    Section("显示的列") {
                        ForEach(columns.filter(\.hideable)) { c in
                            Toggle(c.title, isOn: Binding(
                                get: { customization[visibility: c.id] != .hidden },
                                set: { customization[visibility: c.id] = $0 ? .visible : .hidden }))
                        }
                    }
                }
                Divider()
            }
            ScrollViewReader { proxy in
                table(list)
                    .id(columnsKey)
                    .contextMenu(forSelectionType: Row.ID.self) { ids in
                        if let menu = cfg.menu { menu(picked(ids, in: list)) }
                        if let reorder { reorder.menu(picked(ids, in: list)) }
                    } primaryAction: { ids in
                        cfg.open?(picked(ids, in: list))
                    }
                    .onDeleteCommand(perform: cfg.delete.map { del in
                        { let s = picked(sel.wrappedValue, in: list); if !s.isEmpty { del(s) } }
                    })
                    .focused($focused)
                    .onKeyPress(phases: .down) { press in
                        if AIListKeys.editingText { return .ignored }
                    if let r = reorder?.key(press, selected: picked(sel.wrappedValue, in: list)) { return r }
                        return AIListKeys.handle(press, cfg: cfg, rows: list, selected: picked(sel.wrappedValue, in: list),
                                          local: &local, search: searchText) { hit in
                            sel.wrappedValue = [hit]; jump = hit
                        }
                    }
                    .onChange(of: jump) { _, t in
                        if let t { proxy.scrollTo(t); jump = nil }
                    }
                    .onChange(of: cfg.scrollTarget?.wrappedValue) { _, t in
                        if let t { proxy.scrollTo(t); cfg.scrollTarget?.wrappedValue = nil }
                    }
                    .onAppear { if cfg.focusOnAppear { DispatchQueue.main.async { focused = true } } }
            }
            .overlay {
                AIListStateView(cfg: cfg, isEmpty: list.isEmpty, filterText: searchText.wrappedValue,
                                clear: cfg.hasSearchField ? { searchText.wrappedValue = "" } : nil)
            }
            AIListFooter(cfg: cfg, isEmpty: list.isEmpty)
        }
    }

    @ViewBuilder private func table(_ list: [Row]) -> some View {
        let lastID = list.last?.id
        let firstCol = columns.first?.id
        let pad = density.tablePadding
        let cell: (AIListColumn<Row>, Row) -> AnyView = { col, row in
            let v = col.cell(row).font(AIListMetrics.font)
                .frame(maxWidth: .infinity, alignment: col.align.frame).padding(.vertical, pad)
            if cfg.hasMore, col.id == firstCol, row.id == lastID, let more = cfg.loadMore {
                return AnyView(v.onAppear { if !cfg.loadingMore { more() } })
            }
            return AnyView(v)
        }
        if #available(macOS 15.0, *) {
            Table(list, selection: sel, sortOrder: sortOrder, columnCustomization: $customization) {
                TableColumnForEach(columns) { col in
                    let w = col.width.values
                    TableColumn(col.title, sortUsing: AIListSort<Row>(column: col.id, less: col.less)) { row in cell(col, row) }
                        .width(min: w.0, ideal: w.1, max: w.2)
                        .alignment(col.align == .trailing ? .trailing : col.align == .center ? .center : .leading)
                        .customizationID(col.id)
                        .disabledCustomizationBehavior(col.hideable ? [] : .visibility)
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: cfg.zebra && !list.isEmpty))
        } else {
            Table(list, selection: sel, sortOrder: sortOrder, columnCustomization: $customization) {
                TableColumnForEach(columns) { col in
                    let w = col.width.values
                    TableColumn(col.title, sortUsing: AIListSort<Row>(column: col.id, less: col.less)) { row in cell(col, row) }
                        .width(min: w.0, ideal: w.1, max: w.2)
                        .customizationID(col.id)
                        .disabledCustomizationBehavior(col.hideable ? [] : .visibility)
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: cfg.zebra && !list.isEmpty))
        }
    }

    /// 列的组成变了（比如某一列只在一种情况下才有）就要重建表格：系统的 Table 建好以后不会增减列（实测）
    private var columnsKey: String { columns.map(\.id).joined(separator: "|") }
}

// MARK: - 单列行

/// `.manySections()` 用：组标题和行排成一列
private struct AIListFlatItem<Row: Identifiable>: Identifiable {
    enum Key: Hashable { case header(String), row(Row.ID) }
    let id: Key
    let section: AIListSection<Row>
    let row: Row?
}

struct AIRows<Row: Identifiable, Content: View>: AIListView {
    let id: String
    let sections: [AIListSection<Row>]
    let grouped: Bool
    let selection: AIListSelection<Row.ID>
    let content: (Row) -> Content
    var cfg = AIListConfig<Row>()

    @State private var own = Set<Row.ID>()
    @State private var local = AIListLocal()
    @State private var jump: Row.ID?
    @FocusState private var focused: Bool
    @AppStorage private var sortRaw: String
    @AppStorage(AIListDensity.key) private var densityRaw = AIListDensity.standard.rawValue

    init(id: String, rows: [Row], selection: AIListSelection<Row.ID> = .own, @ViewBuilder content: @escaping (Row) -> Content) {
        self.id = id; self.sections = [AIListSection("", id: "all", rows: rows)]; self.grouped = false
        self.selection = selection; self.content = content
        _sortRaw = AppStorage(wrappedValue: "", "AIList.\(id).sort")
    }
    /// 分组的列表：空的组不显示，搜索时每组各自筛
    init(id: String, sections: [AIListSection<Row>], selection: AIListSelection<Row.ID> = .own,
         @ViewBuilder content: @escaping (Row) -> Content) {
        self.id = id; self.sections = sections; self.grouped = true
        self.selection = selection; self.content = content
        _sortRaw = AppStorage(wrappedValue: "", "AIList.\(id).sort")
    }

    private var density: AIListDensity { AIListDensity(rawValue: densityRaw) ?? .standard }
    private var searchText: Binding<String> { cfg.searchBinding ?? $local.search }
    private var sel: Binding<Set<Row.ID>> { selection.binding(own: $own) }
    private var sortState: AIListSortState? { AIListSortState(raw: sortRaw, fallback: cfg.defaultSort) }
    private func picked(_ ids: Set<Row.ID>, in list: [Row]) -> [Row] { list.filter { ids.contains($0.id) } }

    private var shownSections: [AIListSection<Row>] {
        let s = sortState
        let less = s.flatMap { st in cfg.sortChoices.first { $0.id == st.id }?.less }
        let searching = cfg.searchKey != nil && !AIListFilter.terms(searchText.wrappedValue).isEmpty
        return sections.map { sec in
            var x = sec
            x.rows = cfg.order(cfg.filter(sec.rows, searchText.wrappedValue), less: less, ascending: s?.ascending ?? true)
            return x
        }.filter { !$0.rows.isEmpty || (!searching && ($0.accessory != nil || $0.note != nil)) }
    }

    /// 现在按哪个排序选项排着（nil = 传进来的顺序，也就是手工顺序）
    private var sortedChoice: AIListSortChoice<Row>? {
        guard let s = sortState else { return nil }
        return cfg.sortChoices.first { $0.id == s.id }
    }
    private func reorderState(_ secs: [AIListSection<Row>], _ list: [Row]) -> AIListReorderState<Row>? {
        guard let r = cfg.reorder else { return nil }
        let blocked = !searchText.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty ? "搜索时不能调顺序"
            : sortedChoice.map { "按「\($0.title)」排序时不能调顺序" }
        var sectionOf: [Row.ID: String] = [:]
        if r.group == nil { for s in secs { for row in s.rows { sectionOf[row.id] = s.id } } }
        return AIListReorderState(listID: id, cfg: r, rows: list, sectionOf: sectionOf, blocked: blocked)
    }

    var body: some View {
        let secs = shownSections
        let list = secs.flatMap(\.rows)
        let total = sections.reduce(0) { $0 + $1.rows.count }
        let reorder = reorderState(secs, list)
        VStack(spacing: 0) {
            if cfg.showsBar {
                AIListBar(cfg: cfg, search: searchText, shown: cfg.counts?.shown ?? list.count, total: cfg.counts?.total ?? total, selected: sel.wrappedValue.count,
                          reorderBlocked: reorder?.blocked,
                          clearSort: cfg.reorder != nil && sortedChoice != nil ? { sortRaw = aiListManualSort } : nil) {
                    if !cfg.sortChoices.isEmpty {
                        Picker("排序", selection: Binding(get: { sortState?.id ?? "" },
                                                        set: { sortRaw = AIListSortState.raw($0, sortState?.ascending ?? true) })) {
                            ForEach(cfg.sortChoices, id: \.id) { Text($0.title).tag($0.id) }
                        }
                        Picker("顺序", selection: Binding(get: { sortState?.ascending ?? true },
                                                        set: { sortRaw = AIListSortState.raw(sortState?.id ?? cfg.sortChoices[0].id, $0) })) {
                            Text("升序").tag(true); Text("降序").tag(false)
                        }
                    }
                }
                Divider()
            }
            ScrollViewReader { proxy in
                Group {
                    if grouped, cfg.manySections {
                        let lastID = list.last?.id
                        List(flat(secs), selection: flatSelection) { item in
                            VStack(spacing: 0) {
                                if let row = item.row { rowView(row, lastID: lastID, reorder: reorder) } else { flatHeader(item.section) }
                            }
                            .selectionDisabled(item.row == nil)
                        }
                        .contextMenu(forSelectionType: AIListFlatItem<Row>.Key.self) { keys in
                            menuItems(picked(rowIDs(keys), in: list), reorder: reorder)
                        } primaryAction: { keys in
                            cfg.open?(picked(rowIDs(keys), in: list))
                        }
                    } else {
                        List(selection: sel) {
                            if grouped {
                                ForEach(secs) { s in
                                    Section {
                                        if let note = s.note { note.selectionDisabled() }
                                        rowViews(s.rows, lastID: list.last?.id, reorder: reorder)
                                    } header: {
                                        sectionHeader(s)
                                    }
                                }
                            } else {
                                rowViews(list, lastID: list.last?.id, reorder: reorder)
                            }
                        }
                        .contextMenu(forSelectionType: Row.ID.self) { ids in
                            menuItems(picked(ids, in: list), reorder: reorder)
                        } primaryAction: { ids in
                            cfg.open?(picked(ids, in: list))
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: cfg.zebra && !list.isEmpty))
                .onDeleteCommand(perform: cfg.delete.map { del in
                    { let s = picked(sel.wrappedValue, in: list); if !s.isEmpty { del(s) } }
                })
                .focused($focused)
                .onKeyPress(phases: .down) { press in
                    if AIListKeys.editingText { return .ignored }
                    if let r = reorder?.key(press, selected: picked(sel.wrappedValue, in: list)) { return r }
                    return AIListKeys.handle(press, cfg: cfg, rows: list, selected: picked(sel.wrappedValue, in: list),
                                      local: &local, search: searchText) { hit in
                        sel.wrappedValue = [hit]; jump = hit
                    }
                }
                .onChange(of: jump) { _, t in
                    if let t { scroll(proxy, t); jump = nil }
                }
                .onChange(of: cfg.scrollTarget?.wrappedValue) { _, t in
                    if let t { scroll(proxy, t); cfg.scrollTarget?.wrappedValue = nil }
                }
                .onAppear { if cfg.focusOnAppear { DispatchQueue.main.async { focused = true } } }
            }
            .overlay {
                AIListStateView(cfg: cfg, isEmpty: secs.isEmpty, filterText: searchText.wrappedValue,
                                clear: cfg.hasSearchField ? { searchText.wrappedValue = "" } : nil)
            }
            AIListFooter(cfg: cfg, isEmpty: secs.isEmpty)
        }
    }

    @ViewBuilder private func rowViews(_ rows: [Row], lastID: Row.ID?, reorder: AIListReorderState<Row>?) -> some View {
        // 每行必须包成一个固定的整体：行里有条件分支（拖动那层就有）时，系统定位每一行都要从头数，几千行会卡好几秒
        ForEach(rows) { r in VStack(spacing: 0) { rowView(r, lastID: lastID, reorder: reorder) } }
    }

    @ViewBuilder private func menuItems(_ rows: [Row], reorder: AIListReorderState<Row>?) -> some View {
        if let menu = cfg.menu { menu(rows) }
        if let reorder { reorder.menu(rows) }
    }

    private func rowIDs(_ keys: Set<AIListFlatItem<Row>.Key>) -> Set<Row.ID> {
        Set(keys.compactMap { if case .row(let id) = $0 { id } else { nil } })
    }
    private var flatSelection: Binding<Set<AIListFlatItem<Row>.Key>> {
        let sel = sel
        return Binding(get: { Set(sel.wrappedValue.map { .row($0) }) }, set: { sel.wrappedValue = rowIDs($0) })
    }

    private func rowView(_ r: Row, lastID: Row.ID?, reorder: AIListReorderState<Row>?) -> some View {
        content(r).font(AIListMetrics.font)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, density.rowPadding)
            .contentShape(Rectangle())
            .aiReorderDrag(reorder, r, selection: sel.wrappedValue)
            .onAppear {
                if cfg.hasMore, !cfg.loadingMore, r.id == lastID { cfg.loadMore?() }
            }
    }

    private func sectionHeader(_ s: AIListSection<Row>) -> some View {
        HStack(spacing: 12) {
            if let icon = s.systemImage { Label(s.header, systemImage: icon) } else { Text(s.header) }
            if let a = s.accessory {
                Spacer(minLength: 8)
                a.buttonStyle(.link).font(AIListMetrics.captionFont)
            }
        }
    }

    private func flatHeader(_ s: AIListSection<Row>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(s).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if let note = s.note { note }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
    }

    private func flat(_ secs: [AIListSection<Row>]) -> [AIListFlatItem<Row>] {
        secs.flatMap { s in
            [AIListFlatItem(id: .header(s.id), section: s, row: nil)]
                + s.rows.map { AIListFlatItem(id: .row($0.id), section: s, row: $0) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, _ id: Row.ID) {
        if grouped, cfg.manySections { proxy.scrollTo(AIListFlatItem<Row>.Key.row(id)) } else { proxy.scrollTo(id) }
    }
}
