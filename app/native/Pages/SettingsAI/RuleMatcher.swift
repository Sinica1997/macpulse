// 清理规则的匹配：用扫描数据估算每条规则命中的文件夹与大小（设置页的“命中预览”）。
// 语义与 macpulse.py 的 match_hints 一致：fnmatch 通配符、node_modules 的特殊处理、按顺序第一条命中的规则生效。
// 只依赖 Foundation，不涉及界面，可以单独做单元测试。

import Foundation

/// 路径模式（shell 通配符）。与 Python 的 `fnmatch.fnmatchcase` 一致：
/// `*` 匹配任意多个字符（包括 /），`?` 匹配一个字符，`[abc]`、`[a-z]`、`[!abc]` 匹配字符集合；
/// 区分大小写，按 Unicode 码位逐个比较（不做规范化，写法不同的同形字符视为不同）。
struct GlobPattern {
    enum Token: Equatable {
        case literal(Unicode.Scalar)
        case any
        case star
        case set(negated: Bool, ranges: [ClosedRange<UInt32>])

        func accepts(_ scalar: Unicode.Scalar) -> Bool {
            switch self {
            case .literal(let wanted): return wanted == scalar
            case .any: return true
            case .star: return false
            case .set(let negated, let ranges): return ranges.contains { $0.contains(scalar.value) } != negated
            }
        }
    }

    let tokens: [Token]
    /// 不含通配符时的字面内容：可以直接比较，也可以用来查表。
    let literal: [Unicode.Scalar]?

    /// 模式不可用时返回 nil：方括号里的范围颠倒（如 `[z-a]`）。Python 端遇到这样的模式会报错，
    /// 所以界面应当在保存前拦下。
    init?(_ pattern: String) {
        let source = Array(pattern.unicodeScalars)
        var tokens: [Token] = []
        var index = 0
        while index < source.count {
            let scalar = source[index]
            index += 1
            switch scalar {
            case "*":
                if tokens.last != .star { tokens.append(.star) }      // 连续的 * 等同于一个
            case "?":
                tokens.append(.any)
            case "[":
                // 找到配对的 ]：紧跟在 [ 或 [! 之后的 ] 算作集合里的普通字符
                var end = index
                if end < source.count, source[end] == "!" { end += 1 }
                if end < source.count, source[end] == "]" { end += 1 }
                while end < source.count, source[end] != "]" { end += 1 }
                if end >= source.count {
                    tokens.append(.literal("["))                       // 没有配对的 ]：按普通字符处理
                } else {
                    guard let set = GlobPattern.parseSet(Array(source[index..<end])) else { return nil }
                    tokens.append(set)
                    index = end + 1
                }
            default:
                tokens.append(.literal(scalar))
            }
        }
        self.tokens = tokens
        var plain: [Unicode.Scalar] = []
        for token in tokens {
            guard case .literal(let scalar) = token else { literal = nil; return }
            plain.append(scalar)
        }
        literal = plain
    }

    /// 方括号里的内容。写法照搬 Python：先由 fnmatch.translate 决定哪些连字符表示范围，
    /// 再按正则表达式字符集的规则读出成员。
    private static func parseSet(_ stuff: [Unicode.Scalar]) -> Token? {
        /// 集合里的一个字符；`range` 表示它是可以连接两端、构成范围的连字符。
        struct Item { let scalar: Unicode.Scalar; let range: Bool }
        let hyphen: Unicode.Scalar = "-"
        var items: [Item] = []
        let doubled = zip(stuff, stuff.dropFirst()).contains { $0 == hyphen && $1 == hyphen }
        if !doubled {
            items = stuff.map { Item(scalar: $0, range: $0 == hyphen) }
        } else {
            // 含有 “--” 时，translate 只把特定位置的连字符当作范围，其余按字面处理
            var start = 0
            var search = stuff.first == "!" ? 2 : 1
            var chunks: [ArraySlice<Unicode.Scalar>] = []
            while search < stuff.count, let found = stuff[search...].firstIndex(of: hyphen) {
                chunks.append(stuff[start..<found])
                start = found + 1
                search = found + 3
            }
            chunks.append(stuff[start...])
            for (number, chunk) in chunks.enumerated() {
                if number > 0 { items.append(Item(scalar: hyphen, range: true)) }
                items += chunk.map { Item(scalar: $0, range: false) }
            }
        }
        var position = 0
        let negated = stuff.first == "!"
        if negated { position = 1 }
        var ranges: [ClosedRange<UInt32>] = []
        while position < items.count {
            let low = items[position].scalar.value
            position += 1
            guard position < items.count, items[position].range else {
                ranges.append(low...low)
                continue
            }
            position += 1
            guard position < items.count else {
                // 连字符在末尾：它和前一个字符都是普通成员
                ranges.append(low...low)
                ranges.append(hyphen.value...hyphen.value)
                break
            }
            let high = items[position].scalar.value
            position += 1
            guard high >= low else { return nil }                      // 范围颠倒
            ranges.append(low...high)
        }
        return .set(negated: negated, ranges: ranges)
    }

    func matches(_ text: [Unicode.Scalar]) -> Bool {
        if let literal = literal { return literal == text }
        var p = 0, t = 0
        var star = -1, resume = 0
        while t < text.count {
            if p < tokens.count {
                if tokens[p] == .star {
                    star = p
                    resume = t
                    p += 1
                    continue
                }
                if tokens[p].accepts(text[t]) {
                    p += 1
                    t += 1
                    continue
                }
            }
            // 对不上：让最近的 * 多吞一个字符再试
            guard star >= 0 else { return false }
            p = star + 1
            resume += 1
            t = resume
        }
        while p < tokens.count, tokens[p] == .star { p += 1 }
        return p == tokens.count
    }

    func matches(_ text: String) -> Bool { matches(Array(text.unicodeScalars)) }
}

enum RuleMatcher {
    /// 规则里与匹配有关的部分。
    struct Rule {
        var path: String
        var enabled: Bool

        init(path: String, enabled: Bool = true) {
            self.path = path
            self.enabled = enabled
        }
    }

    struct Match: Equatable {
        let path: String
        let kb: Double
    }

    /// 一条规则的命中情况。
    struct Hit: Equatable {
        /// 命中的文件夹数（与“存储清理”里由这条规则列出的行数一致）。
        var count = 0
        /// 占用合计（KB）。命中的文件夹互相嵌套时只计最外层，避免重复。
        var kb = 0.0
        /// 最外层的命中项，从大到小。
        var top: [Match] = []
    }

    /// 显示门槛（MB，十进制）换算成 KB；写法与 Python 的 mb2kb 相同（向下取整）。
    static func minimumKB(megabytes: Double) -> Double {
        (megabytes * 1e6 / 1024).rounded(.towardZero)
    }

    /// 规则路径的规范写法：去掉首尾空白和末尾的 /（与保存时后端的处理一致）。空白路径返回空字符串。
    static func normalize(_ path: String) -> String {
        var scalars = Array(path.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars)
        guard !scalars.isEmpty else { return "" }
        while scalars.last == "/" { scalars.removeLast() }
        guard !scalars.isEmpty else { return "/" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    /// 查询某个用户的主目录（`~用户名/…` 的写法）。
    static func systemUserHome(_ name: String) -> String? {
        guard let entry = getpwnam(name), let directory = entry.pointee.pw_dir else { return nil }
        return String(cString: directory)
    }

    /// 展开开头的 `~`，与 Python 的 os.path.expanduser 一致：`~` 和 `~/…` 换成主目录，
    /// `~用户名/…` 换成该用户的主目录；用户不存在时原样返回。
    static func expandUser(_ path: String, home: String, userHome: (String) -> String? = RuleMatcher.systemUserHome) -> String {
        let scalars = Array(path.unicodeScalars)
        guard scalars.first == "~" else { return path }
        let slash = scalars.firstIndex(of: "/") ?? scalars.count
        func text(_ slice: ArraySlice<Unicode.Scalar>) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: slice)
            return String(view)
        }
        var base: String
        if slash == 1 {
            base = home
        } else if let found = userHome(text(scalars[1..<slash])) {
            base = found
        } else {
            return path
        }
        while base.hasSuffix("/") { base.removeLast() }
        let expanded = base + text(scalars[slash...])
        return expanded.isEmpty ? "/" : expanded
    }

    /// 与 macpulse.py 的 is_project_node_modules 一致：只算自己项目里最外层的 node_modules。
    /// 全局安装的命令行工具（…/lib/node_modules）、App 包内部、资源库和隐藏目录里的都不算。
    static func isProjectNodeModules(_ path: String) -> Bool {
        isProjectNodeModules(Array(path.unicodeScalars))
    }

    private static func isProjectNodeModules(_ path: [Unicode.Scalar]) -> Bool {
        guard path.starts(with: "/Users/".unicodeScalars) else { return false }
        // 上级目录（os.path.dirname）：最后一个 / 之前的部分
        guard let last = path.lastIndex(of: "/") else { return false }
        var parent = path[..<last]
        while parent.last == "/" { parent = parent.dropLast() }
        let segments = parent.split(separator: "/", omittingEmptySubsequences: false)
        let nodeModules = Array("node_modules".unicodeScalars), library = Array("Library".unicodeScalars)
        let lib = Array("lib".unicodeScalars), app = Array(".app".unicodeScalars)
        for segment in segments {
            if segment.elementsEqual(nodeModules) || segment.elementsEqual(library) { return false }
            if segment.first == "." || segment.suffix(app.count).elementsEqual(app) { return false }
        }
        if let name = segments.last, name.elementsEqual(lib) { return false }
        return true
    }

    /// 编译好的一条规则。
    private struct Compiled {
        let index: Int
        let pattern: GlobPattern
        /// 以 /node_modules 结尾的规则只认项目里最外层的那一个。
        let nodeModules: Bool
    }

    /// 每条规则在一次扫描里命中的文件夹。`nodes` 是扫描记录的全部路径（大小为 KB）；
    /// 只看不小于 `minimumKB` 的文件夹。按顺序第一条命中的规则生效；停用的、没有填路径的、
    /// 模式不可用的规则不参与匹配。返回值与 `rules` 一一对应。
    static func hits<Nodes: Sequence>(rules: [Rule], nodes: Nodes, home: String, minimumKB: Double,
                                      userHome: (String) -> String? = RuleMatcher.systemUserHome) -> [Hit]
    where Nodes.Element == (path: String, kb: Double, isFile: Bool) {
        // 字面路径直接查表；带通配符的按顺序逐条尝试
        var exact: [[Unicode.Scalar]: Compiled] = [:]
        var wildcards: [Compiled] = []
        let suffix = Array("/node_modules".unicodeScalars)
        for (index, rule) in rules.enumerated() where rule.enabled {
            let normalized = normalize(rule.path)
            guard !normalized.isEmpty else { continue }
            let expanded = expandUser(normalized, home: home, userHome: userHome)
            guard let pattern = GlobPattern(expanded) else { continue }
            let compiled = Compiled(index: index, pattern: pattern,
                                    nodeModules: Array(expanded.unicodeScalars.suffix(suffix.count)) == suffix)
            if let literal = pattern.literal {
                if exact[literal] == nil { exact[literal] = compiled }
            } else {
                wildcards.append(compiled)
            }
        }
        var matched: [[Match]] = Array(repeating: [], count: rules.count)
        if !exact.isEmpty || !wildcards.isEmpty {
            for node in nodes where !node.isFile && node.kb >= minimumKB {
                let scalars = Array(node.path.unicodeScalars)
                var winner = exact[scalars]
                for candidate in wildcards {
                    if let current = winner, current.index < candidate.index { break }
                    if candidate.pattern.matches(scalars) {
                        winner = candidate
                        break
                    }
                }
                guard let rule = winner else { continue }
                // 命中的是 node_modules 规则但位置不对：这一项不再交给后面的规则
                if rule.nodeModules && !isProjectNodeModules(scalars) { continue }
                matched[rule.index].append(Match(path: node.path, kb: node.kb))
            }
        }
        return matched.map { matches in
            guard !matches.isEmpty else { return Hit() }
            let outer = outermost(matches).sorted {
                $0.kb != $1.kb ? $0.kb > $1.kb : $0.path.unicodeScalars.lexicographicallyPrecedes($1.path.unicodeScalars)
            }
            return Hit(count: matches.count, kb: outer.reduce(0) { $0 + $1.kb }, top: outer)
        }
    }

    /// 去掉位于其他命中项内部的项目。
    static func outermost(_ matches: [Match]) -> [Match] {
        guard matches.count > 1 else { return matches }
        let paths = Set(matches.map { Array($0.path.unicodeScalars) })
        return matches.filter { match in
            var current = Array(match.path.unicodeScalars)[...]
            while let slash = current.lastIndex(of: "/") {
                current = current[..<slash]
                if current.isEmpty { break }
                if paths.contains(Array(current)) { return false }
            }
            return true
        }
    }
}
