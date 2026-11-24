import AppKit
import SwiftUI

/// One checkout listed by `git worktree list`: the main clone or a linked worktree.
struct WorktreeInfo: Identifiable {
    let path: String
    let branch: String?
    let isMain: Bool
    let prunable: Bool      // folder is gone; `git worktree prune` would drop it
    var size: Int64?
    var inUse = false
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

struct RepoWorktrees: Identifiable {
    let path: String
    var worktrees: [WorktreeInfo]
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var main: WorktreeInfo? { worktrees.first(where: \.isMain) }
    var linked: [WorktreeInfo] { worktrees.filter { !$0.isMain } }
    var linkedSize: Int64 { linked.compactMap(\.size).reduce(0, +) }
    var totalSize: Int64 { worktrees.compactMap(\.size).reduce(0, +) }
    var sizing: Bool { worktrees.contains { $0.size == nil && !$0.prunable } }
}

/// Every git repo under ~/Hacking plus ~/.dotfiles, with its worktrees and their sizes.
@MainActor
final class WorktreesModel: ObservableObject {
    @Published var repos: [RepoWorktrees] = []
    @Published var loading = false
    @Published var loaded = false

    var allWorktrees: [WorktreeInfo] { repos.flatMap(\.linked) }
    var topWorktrees: [WorktreeInfo] {
        Array(allWorktrees.filter { $0.size != nil }.sorted { $0.size! > $1.size! }.prefix(10))
    }
    var sizing: Bool { repos.contains(where: \.sizing) }

    func load() {
        guard !loading else { return }
        loading = true
        Task {
            async let found = Self.findRepos()
            async let act = Activity.load()
            let (paths, activity) = await (found, act)
            var repos: [RepoWorktrees] = []
            for path in paths {
                var wts = await Self.listWorktrees(path)
                for i in wts.indices { wts[i].inUse = Self.inUse(wts[i], all: wts, activity: activity) }
                repos.append(RepoWorktrees(path: path, worktrees: wts))
            }
            self.repos = repos.sorted { ($0.linked.count, $1.name) > ($1.linked.count, $0.name) }
            loaded = true
            await fillSizes()
            self.repos.sort { $0.totalSize > $1.totalSize }
            loading = false
        }
    }

    /// du runs a few at a time; ~100 worktrees with node_modules take a while.
    private func fillSizes() async {
        let jobs = repos.flatMap { r in r.worktrees.filter { !$0.prunable }.map { (r.path, $0) } }
        await withTaskGroup(of: (String, String, Int64?).self) { group in
            var next = 0
            func add() {
                guard next < jobs.count else { return }
                let (repo, wt) = jobs[next]; next += 1
                group.addTask { (repo, wt.path, await Self.size(of: wt)) }
            }
            for _ in 0..<4 { add() }
            for await (repo, path, size) in group {
                if let r = repos.firstIndex(where: { $0.path == repo }),
                   let w = repos[r].worktrees.firstIndex(where: { $0.path == path }) {
                    repos[r].worktrees[w].size = size ?? 0
                }
                add()
            }
        }
    }

    /// A main checkout often holds its worktrees (`.claude/worktrees`, `.worktrees`); leave those
    /// out so they aren't counted twice.
    nonisolated static func size(of wt: WorktreeInfo) async -> Int64? {
        let args = wt.isMain ? ["-sk", "-I", "worktrees", "-I", ".worktrees", wt.path] : ["-sk", wt.path]
        let r = await Shell.run("/usr/bin/du", args)
        guard let first = r.out.split(separator: "\t").first, let kb = Int64(first) else { return nil }
        return kb * 1024
    }

    /// In use when a process works in it. A main checkout only counts its own files, not
    /// processes inside its nested worktrees.
    nonisolated static func inUse(_ wt: WorktreeInfo, all: [WorktreeInfo], activity: Activity) -> Bool {
        let nested = all.filter { !$0.isMain && $0.path.hasPrefix(wt.path + "/") }.map(\.path)
        return activity.cwds.contains { cwd in
            (cwd == wt.path || cwd.hasPrefix(wt.path + "/"))
                && !nested.contains { cwd == $0 || cwd.hasPrefix($0 + "/") }
        }
    }

    nonisolated static func findRepos() async -> [String] {
        let root = ProjectScan.root
        let prune = ["node_modules", "Pods", "build", "vendor", ".claude", ".worktrees", "DerivedData"]
        var args = [root, "-maxdepth", "4", "("]
        for (i, name) in prune.enumerated() { args += (i == 0 ? [] : ["-o"]) + ["-name", name] }
        args += [")", "-prune", "-o", "-name", ".git", "-type", "d", "-print"]
        let out = await Shell.run("/usr/bin/find", args).out
        let repos = out.split(separator: "\n").map { String($0).replacingOccurrences(of: "/.git", with: "") }
        let dotfiles = Paths.dotfiles
        return (repos + (FileManager.default.fileExists(atPath: "\(dotfiles)/.git") ? [dotfiles] : [])).sorted()
    }

    nonisolated static func listWorktrees(_ repo: String) async -> [WorktreeInfo] {
        let out = await Shell.run("/usr/bin/git", ["-C", repo, "worktree", "list", "--porcelain"]).out
        var result: [WorktreeInfo] = []
        // Blocks separated by blank lines: "worktree <path>", "branch refs/heads/x", "prunable …".
        for block in out.components(separatedBy: "\n\n") {
            var path: String?, branch: String?, prunable = false, detached = false
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") { path = String(line.dropFirst(9)) }
                else if line.hasPrefix("branch ") { branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
                else if line.hasPrefix("prunable") { prunable = true }
                else if line == "detached" { detached = true }
            }
            guard let path else { continue }
            result.append(WorktreeInfo(path: path, branch: branch ?? (detached ? "detached" : nil),
                                       isMain: result.isEmpty, prunable: prunable))
        }
        return result
    }
}

// MARK: - View

struct WorktreesView: View {
    @EnvironmentObject var model: WorktreesModel
    @State private var expanded: Set<String> = []

    private var maxRepoSize: Int64 { model.repos.map(\.totalSize).max() ?? 1 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                summary
                topSection
                projectsSection
            }
            .padding(20)
        }
        .navigationTitle("Worktrees")
        .toolbar {
            ToolbarItem {
                if model.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Button { model.load() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                }
            }
        }
        .onAppear { if !model.loaded { model.load() } }
    }

    private var summary: some View {
        let wts = model.allWorktrees
        let size = wts.compactMap(\.size).reduce(0, +)
        let withWT = model.repos.filter { !$0.linked.isEmpty }.count
        return HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
            Text("\(wts.count) worktrees in \(withWT) of \(model.repos.count) projects")
            if size > 0 { Text("· \(formatBytes(size))\(model.sizing ? "+" : "")").monospacedDigit() }
            if model.sizing { ProgressView().controlSize(.mini); Text("measuring…").foregroundStyle(.secondary) }
        }
        .font(.callout)
        .opacity(model.loaded ? 1 : 0)
    }

    private var topSection: some View {
        DeviceSection(title: "Largest Worktrees", systemImage: "chart.bar",
                      total: model.topWorktrees.compactMap(\.size).reduce(0, +),
                      empty: model.topWorktrees.isEmpty, loading: !model.loaded) {
            EmptyView()
        } content: {
            ForEach(Array(model.topWorktrees.enumerated()), id: \.element.id) { i, wt in
                let repo = model.repos.first { r in r.worktrees.contains { $0.path == wt.path } }
                WorktreeRow(rank: i + 1, title: "\(repo?.name ?? "?") / \(wt.name)",
                            subtitle: [wt.branch, Paths.tilde((wt.path as NSString).deletingLastPathComponent)]
                                .compactMap { $0 }.joined(separator: " · "),
                            inUse: wt.inUse, size: wt.size, fraction: nil, path: wt.path)
            }
        }
    }

    private var projectsSection: some View {
        DeviceSection(title: "Projects", systemImage: "folder",
                      total: model.repos.map(\.totalSize).reduce(0, +),
                      empty: model.repos.isEmpty, loading: !model.loaded) {
            EmptyView()
        } content: {
            ForEach(model.repos) { r in
                let n = r.linked.count
                let inUse = r.linked.filter(\.inUse).count
                let prunable = r.linked.filter(\.prunable).count
                VStack(alignment: .leading, spacing: 2) {
                    WorktreeRow(
                        rank: nil, title: r.name,
                        subtitle: ([Paths.tilde(r.path),
                                    n == 0 ? "no worktrees" : "\(n) worktree\(n == 1 ? "" : "s") · \(formatBytes(r.linkedSize))",
                                    "main \(r.main?.size.map(formatBytes) ?? "…")",
                                    inUse > 0 ? "\(inUse) in use" : nil,
                                    prunable > 0 ? "\(prunable) missing (prunable)" : nil] as [String?])
                            .compactMap { $0 }.joined(separator: " · "),
                        inUse: false, size: r.sizing ? nil : r.totalSize,
                        fraction: Double(r.totalSize) / Double(max(maxRepoSize, 1)), path: r.path,
                        count: n, expanded: n > 0 ? expanded.contains(r.path) : nil
                    ) {
                        if expanded.contains(r.path) { expanded.remove(r.path) } else { expanded.insert(r.path) }
                    }
                    if expanded.contains(r.path) {
                        ForEach(r.linked.sorted { ($0.size ?? 0) > ($1.size ?? 0) }) { wt in
                            WorktreeRow(rank: nil, title: wt.name,
                                        subtitle: [wt.branch, wt.prunable ? "folder missing" : nil].compactMap { $0 }.joined(separator: " · "),
                                        inUse: wt.inUse, size: wt.prunable ? 0 : wt.size, fraction: nil, path: wt.path)
                                .padding(.leading, 28)
                        }
                    }
                }
            }
        }
    }
}

struct WorktreeRow: View {
    let rank: Int?
    let title: String
    let subtitle: String
    let inUse: Bool
    let size: Int64?
    let fraction: Double?
    let path: String
    var count: Int?
    var expanded: Bool?
    var toggle: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            if let expanded {
                Button { toggle?() } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
                }
                .buttonStyle(.borderless).frame(width: 16)
            } else if rank == nil, count != nil {
                Spacer().frame(width: 16)
            }
            if let rank {
                Text("\(rank)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 18, alignment: .trailing)
            }
            if let count {
                Text("\(count)").font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(count > 0 ? .primary : .tertiary).frame(width: 34, alignment: .trailing)
                    .help("\(count) worktrees")
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title)
                    if inUse {
                        Text("In use").font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.green.opacity(0.15), in: Capsule()).foregroundStyle(.green)
                    }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(subtitle)
            }
            Spacer()
            if let fraction {
                GeometryReader { g in
                    Capsule().fill(Color.primary.opacity(0.08))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.accentColor).frame(width: max(2, g.size.width * fraction))
                        }
                }
                .frame(width: 160, height: 6)
            }
            if hovering {
                Button { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Reveal in Finder")
            }
            Group {
                if let size { Text(formatBytes(size)).monospacedDigit() } else { ProgressView().controlSize(.mini) }
            }
            .frame(width: 80, alignment: .trailing)
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .background(hovering ? Color.primary.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .onHover { hovering = $0 }
    }
}
