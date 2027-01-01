import SwiftUI
import AVFoundation
import AVKit
import Photos
import WebKit
import ImageIO
import CoreMedia

// MARK: - shared state

final class AppSettings: ObservableObject {
    @Published var accentHex: String {
        didSet { UserDefaults.standard.set(accentHex, forKey: "accent") }
    }
    @Published var shieldWords: [String] {
        didSet { UserDefaults.standard.set(shieldWords, forKey: "shield") }
    }
    @Published var drafts: [String] {
        didSet { UserDefaults.standard.set(drafts, forKey: "drafts") }
    }
    @Published var favorites: [String] {
        didSet { UserDefaults.standard.set(favorites, forKey: "favs") }
    }
    init() {
        accentHex = UserDefaults.standard.string(forKey: "accent") ?? "E6162D"
        shieldWords = UserDefaults.standard.stringArray(forKey: "shield") ?? []
        drafts = UserDefaults.standard.stringArray(forKey: "drafts") ?? []
        favorites = UserDefaults.standard.stringArray(forKey: "favs") ?? []
    }
    var accent: Color { Color(hex: accentHex) }
    func filtered(_ list: [WBStatus]) -> [WBStatus] {
        guard !shieldWords.isEmpty else { return list }
        return list.filter { s in !shieldWords.contains { !$0.isEmpty && (s.text.contains($0) || s.user.name.contains($0)) } }
    }
}

extension Color {
    init(hex: String) {
        var v: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&v)
        self.init(red: Double((v >> 16) & 0xff) / 255,
                  green: Double((v >> 8) & 0xff) / 255,
                  blue: Double(v & 0xff) / 255)
    }
}

func toast(_ msg: String) {
    // Callers run on arbitrary executors (download/save tasks); the toast
    // observer mutates @State, so always deliver on the main queue.
    DispatchQueue.main.async {
        NotificationCenter.default.post(name: .init("toast"), object: msg)
    }
}

// MARK: - root

struct RootView: View {
    @EnvironmentObject var api: WeiboAPI
    @EnvironmentObject var settings: AppSettings
    @State private var toastMsg: String? = nil

    var body: some View {
        Group {
            if api.loggedIn {
                TabView {
                    HomeView().tabItem { Label("首页", systemImage: "house") }
                    DiscoverView().tabItem { Label("发现", systemImage: "magnifyingglass") }
                    WebPageView(url: "https://m.weibo.cn/message", title: "消息")
                        .tabItem { Label("消息", systemImage: "envelope") }
                    ProfileView().tabItem { Label("我的", systemImage: "person") }
                }
                .accentColor(settings.accent)
            } else {
                LoginView()
            }
        }
        .overlay(alignment: .bottom) {
            if let m = toastMsg {
                Text(m).font(.footnote).padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.75)).foregroundColor(.white)
                    .cornerRadius(16).padding(.bottom, 70)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("toast"))) { n in
            toastMsg = n.object as? String
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { toastMsg = nil }
        }
        .task {
            if api.loggedIn {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                _ = try? await api.refreshConfig()
            }
        }
    }
}

// MARK: - login (official Weibo page)

struct LoginView: View {
    @EnvironmentObject var api: WeiboAPI
    @State private var checking = false
    @State private var message = "在微博官方登录页登录，登录成功后点下方「完成登录」"
    @State private var entry = 0
    @State private var reloadTick = 0

    private let entries = [
        "https://passport.weibo.com/sso/signin?entry=wapsso&source=wapssowb&url=https%3A%2F%2Fm.weibo.cn%2F",
        "https://m.weibo.cn/",
        "https://passport.weibo.cn/signin/login?entry=mweibo&res=wel&wm=3349&r=https%3A%2F%2Fm.weibo.cn%2F",
        "https://weibo.com/login.php",
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("See").font(.title.bold())
                Spacer()
                Text("微博第三方客户端").font(.footnote).foregroundColor(.secondary)
            }.padding()
            Text(message).font(.footnote).foregroundColor(.secondary)
                .padding(.horizontal).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                ForEach(0..<entries.count, id: \.self) { i in
                    Button("入口\(i + 1)") { entry = i; reloadTick += 1 }
                        .buttonStyle(.bordered)
                        .tint(entry == i ? .red : .gray)
                }
                Button("刷新") { reloadTick += 1 }.buttonStyle(.bordered)
            }.padding(.vertical, 8)
            WebView(url: URL(string: entries[entry])!, reloadTick: reloadTick) { info in
                message = info
            } onWeiboHome: {
                finishLogin(auto: true)
            }
            Button(checking ? "验证中…" : "完成登录") { finishLogin(auto: false) }
                .buttonStyle(.borderedProminent).padding()
                .disabled(checking)
        }
    }

    func finishLogin(auto: Bool) {
        if checking { return }
        checking = true
        api.saveCookies(from: WKWebsiteDataStore.default().httpCookieStore) {
            Task {
                do {
                    if try await api.refreshConfig() {
                        toast("登录成功")
                    } else if !auto {
                        message = "还没检测到登录状态：请先在上方页面完成登录（含验证码/验证），看到微博首页后再点"
                    }
                } catch {
                    if !auto { message = "验证失败：\(error.localizedDescription)" }
                }
                checking = false
            }
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    var reloadTick: Int = 0
    var onInfo: ((String) -> Void)? = nil
    var onWeiboHome: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let w = WKWebView(frame: .zero, configuration: config)
        w.navigationDelegate = context.coordinator
        w.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        w.allowsBackForwardNavigationGestures = true
        context.coordinator.lastURL = url
        context.coordinator.lastTick = reloadTick
        w.load(URLRequest(url: url))
        return w
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastURL != url || context.coordinator.lastTick != reloadTick {
            context.coordinator.lastURL = url
            context.coordinator.lastTick = reloadTick
            uiView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: WebView
        var lastURL: URL? = nil
        var lastTick: Int = 0
        init(_ parent: WebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.onInfo?("加载中：\(webView.url?.absoluteString ?? "")")
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let u = webView.url?.absoluteString ?? ""
            parent.onInfo?("当前页面：\(u)")
            if u.contains("m.weibo.cn") && !u.contains("passport") && !u.contains("visitor") {
                parent.onWeiboHome?()
            }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.onInfo?("加载失败：\(error.localizedDescription)（\(webView.url?.absoluteString ?? "")）")
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.onInfo?("加载失败：\(error.localizedDescription)（\(webView.url?.absoluteString ?? "")）")
        }
    }
}

struct WebPageView: View {
    let url: String
    let title: String
    var body: some View {
        NavigationView {
            WebView(url: URL(string: url)!)
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        }.navigationViewStyle(.stack)
    }
}

// MARK: - home timeline

struct HomeView: View {
    @EnvironmentObject var api: WeiboAPI
    @EnvironmentObject var settings: AppSettings
    @State private var statuses: [WBStatus] = []
    @State private var maxID = ""
    @State private var error: String? = nil
    @State private var loading = false
    @State private var composing = false
    @State private var lastAutoCursor = ""
    @State private var pendingReset = false
    @State private var pendingAutoLoad = false

    var body: some View {
        NavigationView {
            Group {
                if let e = error, statuses.isEmpty {
                    VStack(spacing: 12) {
                        Text(e).multilineTextAlignment(.center).padding()
                        Button("重新加载") { Task { await load(reset: true) } }
                        Button("重新登录") { api.logout() }
                    }
                } else if statuses.isEmpty && loading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("首页加载中…").foregroundColor(.secondary)
                    }
                } else if statuses.isEmpty {
                    VStack(spacing: 12) {
                        Text("暂无微博，接口未返回内容").foregroundColor(.secondary)
                        Button("重新加载") { Task { await load(reset: true) } }
                    }
                    .refreshable { await load(reset: true) }
                } else {
                    let visible = settings.filtered(statuses)
                    List {
                        ForEach(Array(visible.enumerated()), id: \.element.id) { index, s in
                            StatusRow(status: s)
                            .onAppear {
                                if index >= visible.count - 3 {
                                    autoLoadMore()
                                }
                            }
                        }
                        if !statuses.isEmpty {
                            VStack(spacing: 6) {
                                Button(loading ? "加载中…" : "加载更多") {
                                    Task { await load(reset: false) }
                                }
                                .disabled(loading)
                                Text("已加载 \(statuses.count) 条")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { await load(reset: true) }
                }
            }
            .navigationTitle("See")
            .toolbar {
                Button { composing = true } label: { Image(systemName: "square.and.pencil") }
            }
            .sheet(isPresented: $composing) { ComposeView() }
            .task { if statuses.isEmpty { await load(reset: true) } }
        }.navigationViewStyle(.stack)
    }

    @MainActor
    func autoLoadMore() {
        guard !maxID.isEmpty else { return }
        if loading {
            // Do not lose the trigger: load() re-checks this flag (and
            // whether more posts are still needed) when it finishes.
            pendingAutoLoad = true
            return
        }
        guard lastAutoCursor != maxID else { return }
        lastAutoCursor = maxID
        Task { await load(reset: false) }
    }

    @MainActor
    func load(reset: Bool) async {
        guard !loading else {
            // Pull-to-refresh (or an auto-load trigger) during a load is
            // queued, not dropped.
            if reset { pendingReset = true } else { pendingAutoLoad = true }
            return
        }
        loading = true
        if reset { lastAutoCursor = "" }

        // Weibo often returns only about ten posts per page, and some pages
        // contain mostly duplicates/ads. Keep paging until this action has
        // actually added a useful number of new posts, instead of making
        // one tap look like it did nothing.
        let targetNew = 10
        let maxPages = reset ? 2 : 3
        var cursor = reset ? "" : maxID
        var collected = reset ? [] : statuses
        var added = 0
        var pages = 0
        var lastCursor = cursor
        var failed = false

        do {
            while pages < maxPages {
                let result = try await api.homeTimeline(
                    maxID: cursor,
                    knownIDs: Set(collected.map { $0.id })
                )
                pages += 1
                let known = Set(collected.map { $0.id })
                let fresh = result.statuses.filter { !known.contains($0.id) }
                collected += fresh
                added += fresh.count
                statuses = collected
                lastCursor = result.maxID
                // Publish the cursor after every page, so a later page
                // failing (or a new trigger) never reuses a stale cursor.
                maxID = result.maxID

                if added >= targetNew { break }
                if result.maxID.isEmpty || result.maxID == cursor { break }
                cursor = result.maxID
            }
            maxID = lastCursor
            error = nil
            if !reset {
                toast(added > 0 ? "已加载 \(added) 条，共 \(statuses.count) 条"
                                : "没有加载到新微博，接口返回的是重复内容")
            }
        } catch {
            failed = true
            self.error = error.localizedDescription
            if pages > 0 {
                // Partial success: keep the posts and the last good
                // cursor instead of rewinding to the pre-load state.
                statuses = collected
                maxID = lastCursor
            }
            if !statuses.isEmpty {
                toast("加载失败：\(error.localizedDescription)")
            }
        }
        loading = false

        if pendingReset {
            pendingReset = false
            pendingAutoLoad = false
            await load(reset: true)
            return
        }
        // Re-check after finishing: an onAppear trigger that arrived
        // during this load, or a first page that is still short, should
        // continue paging instead of waiting for another scroll.
        let needsMore = pendingAutoLoad || (reset && statuses.count < targetNew)
        pendingAutoLoad = false
        if needsMore && !failed && !maxID.isEmpty && lastAutoCursor != maxID {
            lastAutoCursor = maxID
            await load(reset: false)
        }
    }
}

// MARK: - status row / detail

struct StatusRow: View {
    let status: WBStatus
    var isDetail: Bool = false
    var linkAuthor: Bool = true
    // Multiple NavigationLinks inside one List row are unreliable in
    // SwiftUI: after returning from the first destination, later rows
    // stop responding. Drive navigation from state + hidden links.
    @State private var showAuthor = false
    @State private var showDetail = false
    @State private var showRTAuthor = false
    @State private var showRTDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            authorHeader
            statusText
            if let rt = status.retweeted {
                retweetedView(rt.value)
            }
            PicGrid(pics: status.pics, statusID: status.mid.isEmpty ? status.id : status.mid)
            countsView
        }
        .padding(.vertical, 4)
        .background(
            Group {
                NavigationLink(destination: UserProfileView(user: status.user),
                               isActive: $showAuthor) { EmptyView() }
                NavigationLink(destination: DetailView(status: status),
                               isActive: $showDetail) { EmptyView() }
                if let rt = status.retweeted {
                    NavigationLink(destination: UserProfileView(user: rt.value.user),
                                   isActive: $showRTAuthor) { EmptyView() }
                    NavigationLink(destination: DetailView(status: rt.value),
                                   isActive: $showRTDetail) { EmptyView() }
                }
            }
            .hidden()
        )
    }

    @ViewBuilder
    private var authorHeader: some View {
        if linkAuthor && !status.user.id.isEmpty {
            Button { showAuthor = true } label: {
                authorHeaderContent
            }
            .buttonStyle(.plain)
        } else {
            authorHeaderContent
        }
    }

    private var authorHeaderContent: some View {
        HStack(spacing: 10) {
            AsyncImage(url: URL(string: status.user.avatar)) { img in
                img.resizable().scaledToFill()
            } placeholder: { Color.gray.opacity(0.3) }
            .frame(width: 40, height: 40).clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(status.user.name)
                    .font(.subheadline.bold())
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text("\(status.createdAt) \(status.source)")
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var statusText: some View {
        if !status.text.isEmpty {
            if isDetail {
                statusTextContent
            } else {
                Button { showDetail = true } label: {
                    statusTextContent
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var statusTextContent: some View {
        Text(status.text).font(.body)
            .foregroundColor(.primary)
            .lineLimit(isDetail ? nil : 12)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    private func retweetedView(_ rt: WBStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !rt.user.id.isEmpty {
                Button { showRTAuthor = true } label: {
                    Text("@\(rt.user.name)")
                        .font(.subheadline.bold())
                        .foregroundColor(.primary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            } else {
                Text("@\(rt.user.name)")
                    .font(.subheadline.bold())
                    .lineLimit(1)
            }
            Button { showRTDetail = true } label: {
                Text(rt.text.isEmpty ? "查看原文" : rt.text)
                    .font(.subheadline).foregroundColor(.secondary)
                    .lineLimit(isDetail ? nil : 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            PicGrid(pics: rt.pics, statusID: rt.mid.isEmpty ? rt.id : rt.mid)
        }
        .padding(8).background(Color.secondary.opacity(0.08)).cornerRadius(8)
    }

    @ViewBuilder
    private var countsView: some View {
        if isDetail {
            countsContent
        } else {
            Button { showDetail = true } label: {
                countsContent
            }
            .buttonStyle(.plain)
        }
    }

    private var countsContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if status.videoURL != nil {
                Label("视频", systemImage: "play.rectangle.fill")
                    .font(.footnote).foregroundColor(.secondary)
            }
            HStack(spacing: 28) {
                Label("\(status.reposts)", systemImage: "arrow.2.squarepath")
                Label("\(status.comments)", systemImage: "bubble.right")
                Label("\(status.attitudes)", systemImage: status.liked ? "heart.fill" : "heart")
                    .foregroundColor(status.liked ? .red : .secondary)
            }
            .font(.footnote).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct UserProfileView: View {
    @EnvironmentObject var api: WeiboAPI
    @EnvironmentObject var settings: AppSettings
    let initialUser: WBUser
    @State private var user: WBUser
    @State private var statuses: [WBStatus] = []
    @State private var page = 1
    @State private var sinceID = ""
    @State private var hasMore = true
    @State private var loading = false
    @State private var followingBusy = false
    @State private var error: String? = nil
    @State private var lastAutoKey = ""

    init(user: WBUser) {
        initialUser = user
        _user = State(initialValue: user)
    }

    private var loadedPicItems: [PicSaveItem] {
        var seen = Set<String>()
        var items: [PicSaveItem] = []
        for status in statuses {
            let owners: [(pics: [WBPic], statusID: String)] = [
                (status.pics, status.mid.isEmpty ? status.id : status.mid),
                (status.retweeted?.value.pics ?? [],
                 status.retweeted.map { $0.value.mid.isEmpty ? $0.value.id : $0.value.mid } ?? ""),
            ]
            for owner in owners {
                for (index, pic) in owner.pics.enumerated()
                where seen.insert(pic.url).inserted {
                    items.append(PicSaveItem(pic: pic, statusID: owner.statusID,
                                             picIndex: index))
                }
            }
        }
        return items
    }

    private var loadedPics: [WBPic] { loadedPicItems.map { $0.pic } }

    var body: some View {
        let visible = settings.filtered(statuses)
        return List {
            profileHeader
            if let error = error, statuses.isEmpty {
                VStack(spacing: 10) {
                    Text(error).foregroundColor(.red).multilineTextAlignment(.center)
                    Button("重新加载") { Task { await load(reset: true) } }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            Section("全部微博") {
                if statuses.isEmpty && !loading && error == nil {
                    Text("暂无微博或接口未返回，下拉刷新")
                        .foregroundColor(.secondary).font(.footnote)
                }
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, s in
                    StatusRow(status: s, linkAuthor: false)
                        .onAppear {
                            if index >= visible.count - 3 {
                                autoLoadMore()
                            }
                        }
                }
                if !statuses.isEmpty {
                    VStack(spacing: 6) {
                        Button(loading ? "加载中…" : (hasMore ? "加载更多" : "没有更多了")) {
                            Task { await load(reset: false) }
                        }
                        .disabled(loading || !hasMore)
                        Text("已加载 \(statuses.count) 条")
                            .font(.caption).foregroundColor(.secondary)
                        if let error = error {
                            Text(error).font(.caption).foregroundColor(.red)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(user.name.isEmpty ? "博主主页" : user.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(reset: true) }
        .task { if statuses.isEmpty { await load(reset: true) } }
    }

    private var profileHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                AsyncImage(url: URL(string: user.avatar)) { img in
                    img.resizable().scaledToFill()
                } placeholder: { Color.gray.opacity(0.3) }
                .frame(width: 64, height: 64).clipShape(Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(user.name.isEmpty ? "博主" : user.name)
                        .font(.title3.bold()).lineLimit(1)
                    Text("UID \(user.id)")
                        .font(.caption).foregroundColor(.secondary)
                    if !user.description.isEmpty {
                        Text(user.description)
                            .font(.subheadline).foregroundColor(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer()
            }
            HStack(spacing: 28) {
                NavigationLink(destination: RelationListView(
                    uid: user.id, kind: "following", title: "\(user.name)关注的博主")) {
                    countView(value: user.following, title: "关注")
                }
                .buttonStyle(.plain)
                NavigationLink(destination: RelationListView(
                    uid: user.id, kind: "fans", title: "\(user.name)的粉丝")) {
                    countView(value: user.followers, title: "粉丝")
                }
                .buttonStyle(.plain)
                countView(value: user.statusesCount, title: "微博")
                Spacer()
                if !user.id.isEmpty && user.id != api.uid {
                    Button(followingTitle) { Task { await toggleFollow() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(followingBusy)
                }
            }
            if !loadedPics.isEmpty {
                Button {
                    saveImages(items: loadedPicItems)
                } label: {
                    Label("下载已加载动态的全部图片（\(loadedPics.count)张）",
                          systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 8)
    }

    private func countView(value: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value.isEmpty ? "-" : value)
                .font(.headline).foregroundColor(.primary)
            Text(title).font(.caption).foregroundColor(.secondary)
        }
        .contentShape(Rectangle())
    }

    private var followingTitle: String {
        if followingBusy { return "处理中…" }
        if user.isFollowing { return user.followsMe ? "互相关注" : "已关注" }
        return user.followsMe ? "回关" : "关注"
    }

    func toggleFollow() async {
        guard !followingBusy, !user.id.isEmpty else { return }
        followingBusy = true
        defer { followingBusy = false }
        do {
            if user.isFollowing {
                try await api.unfollow(uid: user.id)
                user.isFollowing = false
                toast("已取消关注")
            } else {
                try await api.follow(uid: user.id)
                user.isFollowing = true
                toast("已关注")
            }
        } catch {
            toast("操作失败：\(error.localizedDescription)")
        }
    }

    func autoLoadMore() {
        let key = "\(page)-\(sinceID)-\(statuses.count)"
        guard !loading, hasMore, lastAutoKey != key else { return }
        lastAutoKey = key
        Task { await load(reset: false) }
    }

    func load(reset: Bool) async {
        guard !loading else { return }
        guard !user.id.isEmpty else {
            error = "无法识别博主 UID"
            return
        }
        if reset {
            page = 1
            sinceID = ""
            hasMore = true
            lastAutoKey = ""
        }
        guard hasMore else { return }

        loading = true
        defer { loading = false }
        let targetNew = reset ? 20 : 10
        let maxPages = reset ? 4 : 3
        var collected = reset ? [] : statuses
        var added = 0
        var pages = 0
        var currentPage = page
        var currentSince = sinceID
        var nextPage = page
        var nextSince = sinceID
        var more = hasMore

        do {
            while pages < maxPages {
                let result = try await api.userProfile(
                    uid: user.id,
                    page: currentPage,
                    sinceID: currentSince
                )
                pages += 1
                if let fetchedUser = result.user {
                    user = fetchedUser
                }
                let known = Set(collected.map { $0.id })
                let fresh = result.statuses.filter { !known.contains($0.id) }
                collected += fresh
                added += fresh.count
                statuses = collected
                nextPage = result.nextPage
                nextSince = result.sinceID
                more = result.hasMore && !result.statuses.isEmpty

                if added >= targetNew || !more { break }
                if !result.sinceID.isEmpty && result.sinceID != currentSince {
                    currentSince = result.sinceID
                } else {
                    currentSince = ""
                    currentPage = result.nextPage
                }
            }
            page = nextPage
            sinceID = nextSince
            hasMore = more
            error = nil
            if !reset {
                toast(added > 0 ? "已加载 \(added) 条，共 \(statuses.count) 条"
                                : "没有加载到新微博")
            }
        } catch {
            self.error = error.localizedDescription
            if !statuses.isEmpty {
                toast("加载失败：\(error.localizedDescription)")
            }
        }
    }
}

struct PicGrid: View {
    let pics: [WBPic]
    var statusID: String = ""
    @State private var selected: Int? = nil
    var body: some View {
        Group {
            if pics.count == 1 {
                // Cap single-image height in the timeline; an unconstrained
                // portrait image can make one post fill several screens.
                picCell(pics[0], index: 0, height: 300)
            } else if !pics.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 4) {
                    ForEach(Array(pics.prefix(9).enumerated()), id: \.offset) { i, pic in
                        picCell(pic, index: i, height: 100)
                    }
                }
            }
        }
        .sheet(item: Binding(get: { selected.map { SheetID(id: "\($0)") } },
                             set: { selected = $0.flatMap { Int($0.id) } })) { item in
            ImageViewer(pics: pics, start: Int(item.id) ?? 0, statusID: statusID)
        }
    }

    @ViewBuilder
    func picCell(_ pic: WBPic, index: Int, height: CGFloat?) -> some View {
        ZStack(alignment: .topLeading) {
            AsyncImage(url: URL(string: pic.url)) { img in
                img.resizable().scaledToFill()
            } placeholder: { Color.gray.opacity(0.2) }
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .clipped().cornerRadius(6)
            if pic.liveVideo != nil {
                Text("LIVE").font(.caption2.bold()).foregroundColor(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.black.opacity(0.55)).cornerRadius(8)
                    .padding(6)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { selected = index }
        .contextMenu {
            Button("保存图片") { saveImage(pic.url) }
            if pic.liveVideo != nil {
                Button("保存 Live 图") { saveLivePhoto(pic, statusID: statusID, picIndex: index) }
            }
            if pics.count > 1 {
                Button("保存本条全部图片（\(pics.count)张）") { saveImages(pics, statusID: statusID) }
            }
        }
    }
}

struct ImageViewer: View {
    let pics: [WBPic]
    var statusID: String = ""
    @State var index: Int
    @Environment(\.dismiss) var dismiss
    init(pics: [WBPic], start: Int, statusID: String = "") {
        self.pics = pics
        self.statusID = statusID
        _index = State(initialValue: start)
    }
    var body: some View {
        NavigationView {
            TabView(selection: $index) {
                ForEach(Array(pics.enumerated()), id: \.offset) { i, pic in
                    Group {
                        if !pic.liveVideos.isEmpty {
                            LivePhotoView(videoURLs: pic.liveVideos.compactMap { URL(string: $0) },
                                          imageURL: pic.url, isActive: index == i,
                                          statusID: statusID, picIndex: i)
                        } else {
                            AsyncImage(url: URL(string: pic.url)) { img in
                                img.resizable().scaledToFit()
                            } placeholder: { ProgressView() }
                        }
                    }
                    .tag(i)
                }
            }
            .tabViewStyle(.page)
            .background(Color.black)
            .navigationTitle("\(index + 1)/\(pics.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Menu {
                        Button("保存图片") { saveImage(pics[index].url) }
                        if pics[index].liveVideo != nil {
                            Button("保存 Live 图") { saveLivePhoto(pics[index], statusID: statusID, picIndex: index) }
                            Button("保存 Live 视频") { saveVideo(pics[index].liveVideo!) }
                        }
                        if pics.count > 1 {
                            Button("保存本条全部图片（\(pics.count)张）") { saveImages(pics, statusID: statusID) }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                }
            }
        }.navigationViewStyle(.stack)
    }
}

struct LivePhotoView: View {
    let videoURLs: [URL]
    let imageURL: String
    let isActive: Bool
    var statusID: String = ""
    var picIndex: Int = 0
    @EnvironmentObject var api: WeiboAPI
    @State private var player: AVPlayer? = nil
    @State private var playing = false
    @State private var hasStarted = false
    @State private var finished = false
    @State private var loading = false
    @State private var loadFailed = false
    @State private var lastHTTPStatus = 0
    @State private var triedCount = 0

    var body: some View {
        ZStack {
            AsyncImage(url: URL(string: imageURL)) { img in
                img.resizable().scaledToFit()
            } placeholder: { ProgressView() }
            if let player = player {
                VideoPlayer(player: player)
            }
            VStack {
                HStack {
                    Text("LIVE").font(.caption.bold()).foregroundColor(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.black.opacity(0.55)).cornerRadius(10)
                    Spacer()
                }
                Spacer()
                if loading {
                    ProgressView().tint(.white).padding(.bottom, 8)
                }
                Text(hintText)
                    .font(.footnote).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.black.opacity(0.5)).cornerRadius(12)
                    .padding(.bottom, 24)
            }.padding()
        }
        .contentShape(Rectangle())
        .onTapGesture { togglePlayback() }
        .onAppear {
            if isActive { startAutoplay() }
        }
        .onChange(of: isActive) { active in
            if active {
                startAutoplay()
            } else {
                stopAndReset()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { note in
            guard let item = note.object as? AVPlayerItem,
                  item === player?.currentItem else { return }
            playing = false
            finished = true
            player?.seek(to: .zero)
        }
        .onDisappear {
            player?.pause()
            playing = false
        }
    }

    private var hintText: String {
        if loadFailed { return "Live 失败 已试\(triedCount)条 HTTP\(lastHTTPStatus) \(lastLiveDiag)" }
        if loading { return "Live 图加载中…" }
        if playing { return "点按暂停" }
        if finished { return "点按重播" }
        if hasStarted { return "点按继续播放" }
        return "Live 图自动播放中…"
    }

    private func activateAudioSession() {
        // Without .playback, the iPhone silent switch mutes Live Photo
        // audio even though the paired MOV has an audio track.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func play(_ player: AVPlayer, restart: Bool) {
        activateAudioSession()
        player.isMuted = false
        player.volume = 1
        if restart { player.seek(to: .zero) }
        player.play()
        playing = true
        hasStarted = true
        finished = false
    }

    private func startAutoplay() {
        guard isActive, !playing, !finished, !hasStarted, !loading else { return }
        if let player = player {
            play(player, restart: true)
            return
        }
        loading = true
        loadFailed = false
        Task {
            // Download first (through Weibo's signing wrapper) and play the
            // local file. Streaming the bare MOV URL returns 403 and shows
            // AVPlayer's crossed-out play icon on a black screen.
            var file: URL? = nil
            var status = 0
            var tried = 0
            for candidate in videoURLs {
                tried += 1
                let result = await cachedLiveVideoFile(for: candidate.absoluteString)
                status = result.status
                if let downloaded = result.file, await playableVideoFile(downloaded) {
                    file = downloaded
                    break
                } else if let downloaded = result.file {
                    try? FileManager.default.removeItem(at: downloaded)
                }
            }
            if file == nil {
                // Timeline links may all be dead previews; refetch the
                // status detail for the original paired MOV and try those.
                let fresh = await api.liveCandidates(statusID: statusID, picIndex: picIndex)
                for candidate in fresh where !videoURLs.contains(where: { $0.absoluteString == candidate }) {
                    tried += 1
                    let result = await cachedLiveVideoFile(for: candidate)
                    status = result.status
                    if let downloaded = result.file, await playableVideoFile(downloaded) {
                        file = downloaded
                        break
                    } else if let downloaded = result.file {
                        try? FileManager.default.removeItem(at: downloaded)
                    }
                }
            }
            let finalStatus = status
            let finalTried = tried
            await MainActor.run {
                loading = false
                lastHTTPStatus = finalStatus
                triedCount = finalTried
                guard let file = file else {
                    loadFailed = true
                    return
                }
                let item = AVPlayerItem(url: file)
                let newPlayer = AVPlayer(playerItem: item)
                newPlayer.actionAtItemEnd = .pause
                player = newPlayer
                if isActive {
                    play(newPlayer, restart: true)
                }
            }
        }
    }

    private func togglePlayback() {
        if loadFailed {
            hasStarted = false
            finished = false
            startAutoplay()
        } else if loading {
            return
        } else if playing {
            player?.pause()
            playing = false
        } else if finished, let player = player {
            play(player, restart: true)
        } else if let player = player, hasStarted {
            play(player, restart: false)
        } else {
            startAutoplay()
        }
    }

    private func stopAndReset() {
        player?.pause()
        player?.seek(to: .zero)
        playing = false
        hasStarted = false
        finished = false
    }
}


func playableVideoFile(_ file: URL) async -> Bool {
    let asset = AVURLAsset(url: file)
    do {
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.load(.tracks)
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size])
            as? NSNumber)?.intValue ?? 0
        lastLiveDiag = "\(file.lastPathComponent) \(size)B playable=\(playable) dur=\(String(format: "%.2f", duration.seconds)) tracks=\(tracks.count)"
        // isPlayable can be false for valid Live Photo MOVs; a real
        // duration with tracks is enough to hand it to AVPlayer.
        return duration.seconds > 0.1 && !tracks.isEmpty
    } catch {
        lastLiveDiag = "\(file.lastPathComponent) assetError=\(error.localizedDescription)"
        return false
    }
}

func cachedLiveVideoFile(for urlString: String) async -> (file: URL?, status: Int) {
    let decoded = urlString.removingPercentEncoding ?? urlString
    var rawName = URL(string: decoded)?.lastPathComponent ?? ""
    // Wrapper URLs (.../media/play?livephoto=.../<pid>.mov) decode to a
    // last path component of literally "play" with no extension, and
    // AVURLAsset refuses to open an extensionless file ("无法打开").
    // Recover the real .mov/.mp4 name from inside the decoded string.
    if !rawName.lowercased().hasSuffix(".mov"),
       !rawName.lowercased().hasSuffix(".mp4") {
        if let range = decoded.range(of: ".mov", options: .caseInsensitive) {
            let before = decoded[..<range.lowerBound]
            if let slash = before.lastIndex(of: "/") {
                rawName = String(before[before.index(after: slash)...]) + ".mov"
            }
        } else if let range = decoded.range(of: ".mp4", options: .caseInsensitive) {
            let before = decoded[..<range.lowerBound]
            if let slash = before.lastIndex(of: "/") {
                rawName = String(before[before.index(after: slash)...]) + ".mp4"
            }
        }
    }
    if !rawName.lowercased().hasSuffix(".mov"),
       !rawName.lowercased().hasSuffix(".mp4") {
        rawName = UUID().uuidString + ".mov"
    }
    let safeName = rawName
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory
    let dir = caches.appendingPathComponent("SeeLive4", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dest = dir.appendingPathComponent(safeName)
    if let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? NSNumber,
       size.intValue > 10_000 {
        return (dest, 200)
    }
    let ext = safeName.lowercased().hasSuffix(".mp4") ? "mp4" : "mov"
    let result = await downloadToTempDetailed(urlString, ext: ext)
    guard let downloaded = result.file else {
        return (nil, result.status)
    }
    try? FileManager.default.removeItem(at: dest)
    do {
        try FileManager.default.moveItem(at: downloaded, to: dest)
        return (dest, result.status)
    } catch {
        return (downloaded, result.status)
    }
}

func requestAddOnly(_ done: @escaping (Bool) -> Void) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
        DispatchQueue.main.async { done(st == .authorized || st == .limited) }
    }
}

func mediaRequest(_ url: URL, profile: Int) -> URLRequest {
    var req = URLRequest(url: url)
    req.timeoutInterval = 30
    switch profile {
    case 1:
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("https://m.weibo.cn/", forHTTPHeaderField: "Referer")
    case 2:
        req.setValue("curl/8.0", forHTTPHeaderField: "User-Agent")
    default:
        break // URLSession default (non-browser) identity
    }
    return req
}

func saveImage(_ urlString: String) {
    guard let url = URL(string: urlString) else { return }
    toast("保存中…")
    Task {
        var image: UIImage? = nil
        var status = 0
        for profile in [0, 2, 1] {
            if let (data, response) = try? await URLSession.shared.data(
                for: mediaRequest(url, profile: profile)) {
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(status), data.count > 1_000,
                   let img = UIImage(data: data) {
                    image = img
                    break
                }
            }
        }
        guard let img = image else {
            await MainActor.run { toast("图片下载失败（HTTP \(status)）") }
            return
        }
        requestAddOnly { ok in
            guard ok else { toast("没有相册添加权限，去设置里打开"); return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            } completionHandler: { done, error in
                DispatchQueue.main.async {
                    toast(done ? "已保存到相册" : "保存失败\(photoErrorSuffix(error))")
                }
            }
        }
    }
}

var lastLiveDiag = ""

func downloadOnce(_ url: URL, ext: String, profile: Int) async -> (file: URL?, status: Int) {
    do {
        let (tmp, response) = try await URLSession.shared.download(
            for: mediaRequest(url, profile: profile))
        // Validate before treating the body as media: Weibo's CDN returns a
        // small 403 HTML page for unsigned Live Photo MOVs, and saving that
        // as .mov is what made paired Live Photo saving fall back to a
        // still image.
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let contentType = ((response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        guard (200...299).contains(status),
              !contentType.contains("text/html") else {
            return (nil, status)
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size])
            as? NSNumber)?.intValue ?? 0
        let minimum = (ext == "mov" || ext == "mp4") ? 10_000 : 1_000
        guard size > minimum else { return (nil, status) }
        if ext == "mov" || ext == "mp4" {
            // Real MOV/MP4 files carry an ftyp box at offset 4. Anything
            // else (HTML error page, image) downloads fine but AVPlayer
            // shows the crossed-out play icon.
            let head = (try? FileHandle(forReadingFrom: tmp).read(upToCount: 12)) ?? nil
            let isVideo = head.map {
                $0.count >= 8 && String(bytes: $0[4..<8], encoding: .ascii) == "ftyp"
            } ?? false
            guard isVideo else {
                let hex = head.map { $0.map { String(format: "%02x", $0) }.joined() } ?? ""
                lastLiveDiag = "\(url.host ?? "?") \(contentType) \(size)B head=\(hex)"
                return (nil, status)
            }
        }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "." + ext)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return (dest, status)
    } catch {
        return (nil, 0)
    }
}

func downloadToTempDetailed(_ urlString: String, ext: String) async -> (file: URL?, status: Int) {
    guard let url = URL(string: urlString) else { return (nil, 0) }
    // Weibo CDNs gate on User-Agent x Referer combinations, and the
    // combination that works differs by host. Try each identity in turn.
    var lastStatus = 0
    for profile in [0, 2, 1] {
        let result = await downloadOnce(url, ext: ext, profile: profile)
        if result.file != nil { return result }
        if result.status != 0 { lastStatus = result.status }
    }
    return (nil, lastStatus)
}

func downloadToTemp(_ urlString: String, ext: String, done: @escaping (URL?) -> Void) {
    Task {
        let result = await downloadToTempDetailed(urlString, ext: ext)
        done(result.file)
    }
}

func saveVideo(_ urlString: String) {
    toast("保存中…")
    let ext = urlString.lowercased().contains(".mov") ? "mov" : "mp4"
    downloadToTemp(urlString, ext: ext) { file in
        guard let file = file else {
            DispatchQueue.main.async { toast("视频下载失败") }
            return
        }
        requestAddOnly { ok in
            guard ok else { toast("没有相册添加权限，去设置里打开"); return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
            } completionHandler: { done, error in
                DispatchQueue.main.async {
                    toast(done ? "已保存视频到相册" : "保存失败\(photoErrorSuffix(error))")
                }
            }
        }
    }
}


// Photos only registers a paired Live Photo when the still image's Apple
// MakerNote content identifier (key 17) matches the MOV's
// com.apple.quicktime.content.identifier. Weibo's still usually lacks it,
// so pairing was rejected and image+video landed separately. Read the
// MOV's identifier and rewrite the still with the same one.
func liveContentIdentifier(of videoFile: URL) async -> String? {
    let asset = AVURLAsset(url: videoFile)
    var items: [AVMetadataItem] = []
    if let metadata = try? await asset.load(.metadata) { items += metadata }
    for format in await asset.availableMetadataFormats {
        if let metadata = try? await asset.loadMetadata(for: format) {
            items += metadata
        }
    }
    for item in items {
        let id = item.identifier?.rawValue ?? ""
        if id.contains("content.identifier"), let value = item.stringValue,
           !value.isEmpty {
            return value
        }
    }
    return nil
}

func imageFileWithLiveIdentifier(_ imageFile: URL, identifier: String) -> URL? {
    guard let source = CGImageSourceCreateWithURL(imageFile as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        return nil
    }
    var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
        as? [CFString: Any]) ?? [:]
    var makerApple = (properties[kCGImagePropertyMakerAppleDictionary]
        as? [String: Any]) ?? [:]
    makerApple["17"] = identifier
    properties[kCGImagePropertyMakerAppleDictionary] = makerApple

    let dest = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString + ".jpg")
    guard let destination = CGImageDestinationCreateWithURL(
        dest as CFURL, "public.jpeg" as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return dest
}

func pairedLiveImageFile(imageFile: URL, videoFile: URL) async -> URL {
    guard let identifier = await liveContentIdentifier(of: videoFile),
          let rewritten = imageFileWithLiveIdentifier(imageFile,
                                                      identifier: identifier)
    else { return imageFile }
    return rewritten
}

func photoErrorSuffix(_ error: Error?) -> String {
    guard let error = error else { return "" }
    let nsError = error as NSError
    return "（\(nsError.domain) \(nsError.code)）"
}

// A downloaded still is only accepted once it actually decodes; a CDN
// error page saved as .jpg must fall through to the next UA profile.
func isDecodableImageFile(_ file: URL) -> Bool {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          CGImageSourceGetCount(source) > 0,
          CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
        return false
    }
    return true
}

func downloadValidatedImageFile(_ urlString: String, ext: String) async -> URL? {
    guard let url = URL(string: urlString) else { return nil }
    for profile in [0, 2, 1] {
        let result = await downloadOnce(url, ext: ext, profile: profile)
        guard let file = result.file else { continue }
        if isDecodableImageFile(file) { return file }
        try? FileManager.default.removeItem(at: file)
    }
    return nil
}

// MOV (or the livephoto signing wrapper, which serves a MOV) candidates
// first; MP4 previews last. MP4s are never used for pairing, only as a
// separate-save fallback.
func orderedLiveCandidates(_ candidates: [String]) -> [String] {
    var seen = Set<String>()
    let unique = candidates.filter { seen.insert($0).inserted }
    let movLike = unique.filter {
        let lower = $0.lowercased()
        return lower.contains(".mov") || lower.contains("livephoto")
    }
    let rest = unique.filter { !movLike.contains($0) }
    return movLike + rest
}

// 回源详情: timeline candidates merged with the status-detail candidates
// (original paired MOV), detail candidates first, deduped. Same source
// playback uses; saving previously never refetched.
func mergedLiveCandidates(pic: WBPic, statusID: String,
                          picIndex: Int) async -> [String] {
    guard !pic.liveVideos.isEmpty else { return [] }
    var merged = pic.liveVideos
    if !statusID.isEmpty {
        let fresh = await WeiboAPI.shared.liveCandidates(statusID: statusID,
                                                         picIndex: picIndex)
        if !fresh.isEmpty { merged = fresh + pic.liveVideos }
    }
    return orderedLiveCandidates(merged)
}

func videoIsQuickTime(_ file: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: file),
          let head = try? handle.read(upToCount: 12), head.count >= 12 else {
        return false
    }
    // ftyp major brand at bytes 8..<12; Live Photo MOVs use "qt  ".
    return String(bytes: head[8..<12], encoding: .ascii) == "qt  "
}

func videoHasAudioTrack(_ file: URL) async -> Bool {
    let asset = AVURLAsset(url: file)
    guard let tracks = try? await asset.load(.tracks) else { return false }
    return tracks.contains { $0.mediaType == .audio }
}

// When the MOV has no content.identifier, mint one and write it into
// both halves: still MakerNote "17" (imageFileWithLiveIdentifier) and
// the MOV metadata via a passthrough export. Passthrough may not keep
// custom QuickTime keys on every iOS version, so a failed export falls
// back to the original file and the caller moves on to the next
// candidate instead of trusting this one.
func videoFileWithLiveIdentifier(_ videoFile: URL,
                                 identifier: String) async -> URL? {
    func exportOnce(includeStillImageTime: Bool) async -> URL? {
        let asset = AVURLAsset(url: videoFile)
        guard let session = AVAssetExportSession(
            asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return nil
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mov")
        session.outputURL = dest
        session.outputFileType = .mov
        var metadata = (try? await asset.load(.metadata)) ?? []
        metadata.removeAll {
            ($0.identifier?.rawValue ?? "").contains("content.identifier") ||
            ($0.identifier?.rawValue ?? "").contains("still-image-time")
        }
        let identifierItem = AVMutableMetadataItem()
        identifierItem.identifier = AVMetadataIdentifier(
            rawValue: "com.apple.quicktime.content.identifier")
        identifierItem.value = identifier as NSString
        identifierItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        metadata.append(identifierItem)
        if includeStillImageTime {
            // Still-image-time is normally a timed metadata sample;
            // AVFoundation only offers global metadata here, so this is
            // best-effort and retried without it if the export fails.
            let stillTimeItem = AVMutableMetadataItem()
            stillTimeItem.identifier = AVMetadataIdentifier(
                rawValue: "com.apple.quicktime.still-image-time")
            stillTimeItem.value = NSNumber(value: Int8(0))
            stillTimeItem.dataType = kCMMetadataBaseDataType_SInt8 as String
            metadata.append(stillTimeItem)
        }
        session.metadata = metadata
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        let size = ((try? FileManager.default.attributesOfItem(
            atPath: dest.path)[.size]) as? NSNumber)?.intValue ?? 0
        guard session.status == .completed, size > 10_000 else {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        return dest
    }
    if let exported = await exportOnce(includeStillImageTime: true) {
        return exported
    }
    return await exportOnce(includeStillImageTime: false)
}

func preparePairedFiles(imageFile: URL, videoFile: URL,
                        identifier: String?) async -> (image: URL, video: URL) {
    if let identifier = identifier, !identifier.isEmpty {
        let image = imageFileWithLiveIdentifier(imageFile,
                                                identifier: identifier) ?? imageFile
        return (image, videoFile)
    }
    let minted = UUID().uuidString
    let image = imageFileWithLiveIdentifier(imageFile,
                                            identifier: minted) ?? imageFile
    if let exported = await videoFileWithLiveIdentifier(videoFile,
                                                        identifier: minted) {
        return (image, exported)
    }
    return (image, videoFile)
}

struct PairedSaveAttempt {
    var paired = false
    var fallbackVideo: URL? = nil
    var lastError: Error? = nil
    var tried = 0
}

// Candidate selection is by pairing success, not download success:
// every candidate is downloaded and tried until Photos accepts the
// pair. The best downloaded video (MOV with audio preferred) is kept
// for the separate-save fallback.
func attemptPairedSave(imageFile: URL,
                       candidates: [String]) async -> PairedSaveAttempt {
    var attempt = PairedSaveAttempt()
    var fallbackHasAudio = false
    for candidate in candidates {
        attempt.tried += 1
        let ext = mediaFileExtension(for: candidate, defaultExt: "mov")
        guard let videoFile = await downloadToTempAsync(candidate, ext: ext) else {
            continue
        }
        let quickTime = videoIsQuickTime(videoFile)
        let hasAudio = await videoHasAudioTrack(videoFile)
        let keepAsFallback = attempt.fallbackVideo == nil ||
            (hasAudio && !fallbackHasAudio)
        if keepAsFallback {
            attempt.fallbackVideo = videoFile
            fallbackHasAudio = hasAudio
        }
        // MP4 previews cannot pair; keep them only as fallback.
        guard ext == "mov" || quickTime else { continue }
        let identifier = await liveContentIdentifier(of: videoFile)
        let prepared = await preparePairedFiles(imageFile: imageFile,
                                                videoFile: videoFile,
                                                identifier: identifier)
        let result = await performPhotoChangesAsync {
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .photo, fileURL: prepared.image, options: nil)
            req.addResource(with: .pairedVideo, fileURL: prepared.video, options: nil)
        }
        if result.success {
            attempt.paired = true
            return attempt
        }
        attempt.lastError = result.error
    }
    return attempt
}

struct PicSaveItem {
    var pic: WBPic
    var statusID: String = ""
    var picIndex: Int = 0
}

enum SavePicOutcome {
    case live
    case separate
    case imageOnly
    case failed
}

func saveLivePhoto(_ pic: WBPic, statusID: String = "", picIndex: Int = 0) {
    guard !pic.liveVideos.isEmpty else { saveImage(pic.url); return }
    toast("保存 Live 图中…")
    Task {
        guard await requestAddOnlyAsync() else {
            toast("没有相册添加权限，去设置里打开")
            return
        }
        let imageExt = mediaFileExtension(for: pic.url, defaultExt: "jpg")
        guard let imageFile = await downloadValidatedImageFile(pic.url,
                                                               ext: imageExt) else {
            toast("Live 图图片下载失败")
            return
        }
        let candidates = await mergedLiveCandidates(pic: pic,
                                                    statusID: statusID,
                                                    picIndex: picIndex)
        let attempt = await attemptPairedSave(imageFile: imageFile,
                                              candidates: candidates)
        if attempt.paired {
            toast("已保存 Live 图到相册")
            return
        }
        // Pairing rejected for every candidate: keep both originals and
        // say so (with the Photos error), instead of silently saving a
        // still. No downloadable video at all degrades to image-only.
        let imageSaved = await performPhotoChangesAsync {
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .photo, fileURL: imageFile, options: nil)
        }
        var videoSaved = false
        if let fallback = attempt.fallbackVideo {
            videoSaved = await performPhotoChangesAsync {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fallback)
            }.success
        }
        if imageSaved.success && videoSaved {
            toast("配对失败\(photoErrorSuffix(attempt.lastError))，已分别保存图片和视频")
        } else if imageSaved.success && attempt.fallbackVideo == nil {
            toast("Live 图视频下载失败（已试 \(attempt.tried) 条链接），已保存图片")
        } else if imageSaved.success {
            toast("配对失败\(photoErrorSuffix(attempt.lastError))，已保存图片，视频保存失败")
        } else {
            toast("Live 图保存失败\(photoErrorSuffix(imageSaved.error ?? attempt.lastError))")
        }
    }
}

func saveImages(_ pics: [WBPic], statusID: String = "") {
    let items = pics.enumerated().map {
        PicSaveItem(pic: $0.element, statusID: statusID, picIndex: $0.offset)
    }
    saveImages(items: items)
}

func saveImages(items: [PicSaveItem]) {
    Task { await saveImagesAsync(items) }
}

func saveImagesAsync(_ items: [PicSaveItem]) async {
    var seen = Set<String>()
    let unique = items.filter { seen.insert($0.pic.url).inserted }
    guard !unique.isEmpty else {
        toast("没有可保存的图片")
        return
    }
    guard await requestAddOnlyAsync() else {
        toast("没有相册添加权限，去设置里打开")
        return
    }

    toast("开始保存 \(unique.count) 张图片…")
    var live = 0
    var separate = 0
    var imageOnly = 0
    var failed = 0
    for (index, item) in unique.enumerated() {
        switch await savePicAsync(item) {
        case .live: live += 1
        case .separate: separate += 1
        case .imageOnly: imageOnly += 1
        case .failed: failed += 1
        }
        if (index + 1) % 10 == 0 && index + 1 < unique.count {
            toast("正在保存：已成功 \(live + separate + imageOnly)/\(unique.count) 张")
        }
    }
    // Report degraded results honestly instead of one success number.
    var message = "已保存 \(live + separate + imageOnly) 张"
    if live > 0 { message += "，其中 \(live) 张为 Live 图" }
    if separate > 0 { message += "，\(separate) 张分别保存图片和视频" }
    if imageOnly > 0 && (live > 0 || separate > 0) {
        message += "，\(imageOnly) 张仅图片"
    }
    if failed > 0 { message += "，失败 \(failed) 张" }
    toast(message)
}

func requestAddOnlyAsync() async -> Bool {
    await withCheckedContinuation { continuation in
        requestAddOnly { ok in
            continuation.resume(returning: ok)
        }
    }
}

func downloadToTempAsync(_ urlString: String, ext: String) async -> URL? {
    await withCheckedContinuation { continuation in
        downloadToTemp(urlString, ext: ext) { file in
            continuation.resume(returning: file)
        }
    }
}

func performPhotoChangesAsync(
    _ changes: @escaping () -> Void
) async -> (success: Bool, error: Error?) {
    await withCheckedContinuation { continuation in
        PHPhotoLibrary.shared().performChanges(changes) { done, error in
            continuation.resume(returning: (success: done, error: error))
        }
    }
}

func mediaFileExtension(for urlString: String, defaultExt: String) -> String {
    let ext = URL(string: urlString)?.pathExtension.lowercased() ?? ""
    let allowed = ["jpg", "jpeg", "png", "gif", "heic", "webp", "mov", "mp4"]
    return allowed.contains(ext) ? ext : defaultExt
}

func savePicAsync(_ item: PicSaveItem) async -> SavePicOutcome {
    let pic = item.pic
    let imageExt = mediaFileExtension(for: pic.url, defaultExt: "jpg")
    guard let imageFile = await downloadValidatedImageFile(pic.url,
                                                           ext: imageExt) else {
        return .failed
    }

    if !pic.liveVideos.isEmpty {
        let candidates = await mergedLiveCandidates(pic: pic,
                                                    statusID: item.statusID,
                                                    picIndex: item.picIndex)
        let attempt = await attemptPairedSave(imageFile: imageFile,
                                              candidates: candidates)
        if attempt.paired { return .live }
        let imageSaved = await performPhotoChangesAsync {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: imageFile, options: nil)
        }.success
        var videoSaved = false
        if let fallback = attempt.fallbackVideo {
            videoSaved = await performPhotoChangesAsync {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fallback)
            }.success
        }
        if imageSaved && videoSaved { return .separate }
        if imageSaved { return .imageOnly }
        return .failed
    }

    let saved = await performPhotoChangesAsync {
        let request = PHAssetCreationRequest.forAsset()
        request.addResource(with: .photo, fileURL: imageFile, options: nil)
    }.success
    return saved ? .imageOnly : .failed
}

struct DetailView: View {
    let status: WBStatus
    @EnvironmentObject var api: WeiboAPI
    @EnvironmentObject var settings: AppSettings
    @State private var comments: [WBComment] = []
    @State private var liked: Bool
    @State private var sheet: String? = nil

    init(status: WBStatus) {
        self.status = status
        _liked = State(initialValue: status.liked)
    }

    var body: some View {
        List {
            StatusRow(status: status, isDetail: true)
            if let v = status.videoURL, let url = URL(string: v) {
                VideoPlayer(player: AVPlayer(url: url)).frame(height: 220)
            }
            HStack(spacing: 20) {
                Button {
                    Task {
                        do {
                            if liked { try await api.unlike(status) } else { try await api.like(status) }
                            liked.toggle()
                        } catch { toast(error.localizedDescription) }
                    }
                } label: {
                    Label(liked ? "已赞" : "点赞", systemImage: liked ? "heart.fill" : "heart")
                        .foregroundColor(liked ? .red : .primary)
                }
                Button { sheet = "comment" } label: { Label("评论", systemImage: "bubble.right") }
                Button { sheet = "repost" } label: { Label("转发", systemImage: "arrow.2.squarepath") }
                Button {
                    if settings.favorites.contains(status.id) {
                        settings.favorites.removeAll { $0 == status.id }; toast("已取消本地收藏")
                    } else {
                        settings.favorites.append(status.id); toast("已收藏（本地）")
                    }
                } label: {
                    Label("收藏", systemImage: settings.favorites.contains(status.id) ? "star.fill" : "star")
                }
            }
            .buttonStyle(.borderless).font(.subheadline)
            Section("评论") {
                if comments.isEmpty {
                    Text("暂无评论或评论加载失败，下拉刷新").foregroundColor(.secondary).font(.footnote)
                }
                ForEach(comments) { c in
                    HStack(alignment: .top, spacing: 10) {
                        if !c.user.id.isEmpty {
                            NavigationLink(destination: UserProfileView(user: c.user)) {
                                AsyncImage(url: URL(string: c.user.avatar)) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: { Color.gray.opacity(0.3) }
                                .frame(width: 36, height: 36).clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            if !c.user.id.isEmpty {
                                NavigationLink(destination: UserProfileView(user: c.user)) {
                                    Text(c.user.name)
                                        .font(.subheadline.bold())
                                        .foregroundColor(.primary)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Text(c.user.name).font(.subheadline.bold())
                            }
                            Text(c.text).font(.body)
                            Text("\(c.createdAt) · 赞 \(c.likes)")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("微博详情").navigationBarTitleDisplayMode(.inline)
        .refreshable { await loadComments() }
        .task { await loadComments() }
        .sheet(item: Binding(get: { sheet.map { SheetID(id: $0) } },
                             set: { sheet = $0?.id })) { item in
            ActionTextView(title: item.id == "comment" ? "写评论" : "转发微博") { text in
                if item.id == "comment" { try await api.comment(status, text: text) }
                else { try await api.repost(status, text: text) }
                await loadComments()
            }
        }
    }

    func loadComments() async {
        comments = (try? await api.comments(status: status)) ?? []
    }
}

struct SheetID: Identifiable { let id: String }

struct ActionTextView: View {
    let title: String
    let action: (String) async throws -> Void
    @Environment(\.dismiss) var dismiss
    @State private var text = ""
    @State private var busy = false
    var body: some View {
        NavigationView {
            VStack {
                TextEditor(text: $text).frame(minHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                    .padding()
                Spacer()
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "发送中…" : "发送") {
                        busy = true
                        Task {
                            do { try await action(text); toast("已发送"); dismiss() }
                            catch { toast(error.localizedDescription); busy = false }
                        }
                    }.disabled(busy || text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }.navigationViewStyle(.stack)
    }
}

struct ComposeView: View {
    @EnvironmentObject var api: WeiboAPI
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) var dismiss
    @State private var text = ""
    @State private var busy = false
    var body: some View {
        NavigationView {
            VStack(alignment: .leading) {
                TextEditor(text: $text).frame(minHeight: 160)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                Text("\(text.count) 字").font(.caption).foregroundColor(.secondary)
                if !settings.drafts.isEmpty {
                    Text("草稿").font(.headline).padding(.top, 8)
                    ForEach(Array(settings.drafts.enumerated()), id: \.offset) { i, d in
                        HStack {
                            Text(d).lineLimit(1).font(.subheadline)
                            Spacer()
                            Button("载入") { text = d }
                            Button("删除") { settings.drafts.remove(at: i) }.foregroundColor(.red)
                        }
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("发微博").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("存草稿") {
                        if !text.isEmpty { settings.drafts.insert(text, at: 0) }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "发布中…" : "发布") {
                        busy = true
                        Task {
                            do { try await api.post(text: text); toast("已发布"); dismiss() }
                            catch { toast(error.localizedDescription); busy = false }
                        }
                    }.disabled(busy || text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }.navigationViewStyle(.stack)
    }
}

// MARK: - discover

struct DiscoverView: View {
    @EnvironmentObject var api: WeiboAPI
    @EnvironmentObject var settings: AppSettings
    @State private var hot: [HotItem] = []
    @State private var keyword = ""
    @State private var results: [WBStatus] = []
    @State private var error: String? = nil
    @State private var searching = false

    var body: some View {
        NavigationView {
            List {
                if let e = error {
                    Text(e).font(.footnote).foregroundColor(.red)
                }
                if !results.isEmpty {
                    Section("搜索结果") {
                        ForEach(settings.filtered(results)) { s in
                            StatusRow(status: s)
                        }
                    }
                }
                Section("热搜") {
                    if hot.isEmpty {
                        Text("热搜加载中或接口未返回，下拉刷新").foregroundColor(.secondary).font(.footnote)
                    }
                    ForEach(Array(hot.enumerated()), id: \.offset) { i, h in
                        Button {
                            keyword = h.title
                            Task { await search() }
                        } label: {
                            HStack {
                                Text("\(i + 1)").foregroundColor(i < 3 ? .red : .secondary)
                                    .frame(width: 28, alignment: .leading)
                                Text(h.title).foregroundColor(.primary)
                                Spacer()
                                Text(h.desc).font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("发现")
            .searchable(text: $keyword, prompt: "搜索微博")
            .onSubmit(of: .search) { Task { await search() } }
            .refreshable { await loadHot() }
            .task { if hot.isEmpty { await loadHot() } }
            .overlay { if searching { ProgressView() } }
        }.navigationViewStyle(.stack)
    }

    func loadHot() async {
        do { hot = try await api.hotSearch(); error = nil }
        catch { self.error = error.localizedDescription }
    }
    func search() async {
        guard !keyword.isEmpty else { return }
        searching = true
        do { results = try await api.search(keyword: keyword); error = nil }
        catch { self.error = error.localizedDescription }
        searching = false
    }
}

// MARK: - profile & settings

struct RelationListView: View {
    @EnvironmentObject var api: WeiboAPI
    let uid: String
    let kind: String
    let title: String
    @State private var users: [WBUser] = []
    @State private var page = 1
    @State private var sinceID = ""
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String? = nil
    @State private var searchText = ""
    @State private var lastAutoKey = ""

    var body: some View {
        let visible = searchText.isEmpty ? users : users.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.description.localizedCaseInsensitiveContains(searchText)
        }
        return List {
            if let error = error, users.isEmpty {
                VStack(spacing: 10) {
                    Text(error).foregroundColor(.red).multilineTextAlignment(.center)
                    Button("重新加载") { Task { await load(reset: true) } }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            if users.isEmpty && !loading && error == nil {
                Text(kind == "following" ? "暂无已关注博主，或接口未返回，下拉刷新" : "暂无粉丝，或接口未返回，下拉刷新")
                    .foregroundColor(.secondary).font(.footnote)
            }
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, user in
                NavigationLink(destination: UserProfileView(user: user)) {
                    HStack(spacing: 12) {
                        AsyncImage(url: URL(string: user.avatar)) { img in
                            img.resizable().scaledToFill()
                        } placeholder: { Color.gray.opacity(0.3) }
                        .frame(width: 48, height: 48).clipShape(Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text(user.name)
                                .font(.subheadline.bold())
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            if !user.description.isEmpty {
                                Text(user.description)
                                    .font(.caption).foregroundColor(.secondary)
                                    .lineLimit(2)
                            }
                            if !user.followers.isEmpty {
                                Text("粉丝 \(user.followers)")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        if user.followsMe {
                            Text("互相关注")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .onAppear {
                    if searchText.isEmpty && index >= visible.count - 3 {
                        autoLoadMore()
                    }
                }
            }
            if !users.isEmpty {
                VStack(spacing: 6) {
                    Button(loading ? "加载中…" : (hasMore ? "加载更多" : "没有更多了")) {
                        Task { await load(reset: false) }
                    }
                    .disabled(loading || !hasMore)
                    Text("已加载 \(users.count) 人")
                        .font(.caption).foregroundColor(.secondary)
                    if let error = error {
                        Text(error).font(.caption).foregroundColor(.red)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
        }
        .listStyle(.plain)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索已加载博主")
        .refreshable { await load(reset: true) }
        .task { if users.isEmpty { await load(reset: true) } }
    }

    func autoLoadMore() {
        let key = "\(page)-\(sinceID)-\(users.count)"
        guard !loading, hasMore, lastAutoKey != key else { return }
        lastAutoKey = key
        Task { await load(reset: false) }
    }

    func load(reset: Bool) async {
        guard !loading else { return }
        guard !uid.isEmpty else {
            error = "无法识别用户 UID，请下拉刷新我的主页后再试"
            return
        }
        if reset {
            page = 1
            sinceID = ""
            hasMore = true
            lastAutoKey = ""
        }
        guard hasMore else { return }

        loading = true
        defer { loading = false }
        let targetNew = reset ? 30 : 20
        let maxPages = reset ? 3 : 2
        var collected = reset ? [] : users
        var added = 0
        var pages = 0
        var currentPage = page
        var currentSince = sinceID
        var nextPage = page
        var nextSince = sinceID
        var more = hasMore

        do {
            while pages < maxPages {
                let result = try await api.relationUsers(
                    uid: uid,
                    kind: kind,
                    page: currentPage,
                    sinceID: currentSince
                )
                pages += 1
                let known = Set(collected.map { $0.id })
                let fresh = result.users.filter { !known.contains($0.id) }
                collected += fresh
                added += fresh.count
                users = collected
                nextPage = result.nextPage
                nextSince = result.sinceID
                more = result.hasMore && !result.users.isEmpty

                if added >= targetNew || !more { break }
                if !result.sinceID.isEmpty && result.sinceID != currentSince {
                    currentSince = result.sinceID
                } else {
                    currentSince = ""
                    currentPage = result.nextPage
                }
            }
            page = nextPage
            sinceID = nextSince
            hasMore = more
            error = nil
            if !reset {
                toast(added > 0 ? "已加载 \(added) 人，共 \(users.count) 人" : "没有加载到更多博主")
            }
        } catch {
            self.error = error.localizedDescription
            if !users.isEmpty {
                toast("加载失败：\(error.localizedDescription)")
            }
        }
    }
}

struct ProfileView: View {
    @EnvironmentObject var api: WeiboAPI
    @EnvironmentObject var settings: AppSettings
    @State private var myStatuses: [WBStatus] = []
    @State private var newShield = ""

    var body: some View {
        NavigationView {
            List {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        AsyncImage(url: URL(string: api.myAvatar)) { img in
                            img.resizable().scaledToFill()
                        } placeholder: { Color.gray.opacity(0.3) }
                        .frame(width: 56, height: 56).clipShape(Circle())
                        VStack(alignment: .leading) {
                            Text(api.myName.isEmpty ? "我的微博" : api.myName).font(.headline)
                            Text("UID \(api.uid)").font(.caption).foregroundColor(.secondary)
                        }
                    }
                    HStack(spacing: 28) {
                        NavigationLink(destination: RelationListView(
                            uid: api.uid, kind: "following", title: "我关注的博主")) {
                            profileCount(value: api.myFollowing, title: "关注")
                        }
                        .buttonStyle(.plain)
                        NavigationLink(destination: RelationListView(
                            uid: api.uid, kind: "fans", title: "我的粉丝")) {
                            profileCount(value: api.myFollowers, title: "粉丝")
                        }
                        .buttonStyle(.plain)
                        profileCount(value: api.myStatusesCount, title: "微博")
                    }
                }
                Section("关注与粉丝") {
                    NavigationLink(destination: RelationListView(
                        uid: api.uid, kind: "following", title: "我关注的博主")) {
                        Label("我关注的博主", systemImage: "person.2.fill")
                    }
                    NavigationLink(destination: RelationListView(
                        uid: api.uid, kind: "fans", title: "我的粉丝")) {
                        Label("我的粉丝", systemImage: "person.crop.circle.badge.checkmark")
                    }
                }
                Section("我的微博") {
                    if myStatuses.isEmpty {
                        Text("下拉刷新加载").foregroundColor(.secondary).font(.footnote)
                    }
                    ForEach(myStatuses) { s in
                        StatusRow(status: s, linkAuthor: false)
                    }
                }
                Section("主题色") {
                    HStack {
                        ForEach(["E6162D", "FF8200", "1D9BF0", "07C160", "7B61FF", "333333"], id: \.self) { hex in
                            Circle().fill(Color(hex: hex)).frame(width: 30, height: 30)
                                .overlay(Circle().stroke(Color.primary,
                                    lineWidth: settings.accentHex == hex ? 2 : 0))
                                .onTapGesture { settings.accentHex = hex }
                        }
                    }
                }
                Section("屏蔽词（本地过滤时间线）") {
                    ForEach(settings.shieldWords, id: \.self) { w in
                        HStack {
                            Text(w); Spacer()
                            Button("删除") { settings.shieldWords.removeAll { $0 == w } }
                                .foregroundColor(.red)
                        }
                    }
                    HStack {
                        TextField("添加屏蔽词", text: $newShield)
                        Button("添加") {
                            let w = newShield.trimmingCharacters(in: .whitespaces)
                            if !w.isEmpty { settings.shieldWords.append(w); newShield = "" }
                        }
                    }
                }
                Section {
                    Text("本地收藏 \(settings.favorites.count) 条 · 草稿 \(settings.drafts.count) 条")
                        .font(.footnote).foregroundColor(.secondary)
                    Button("退出登录", role: .destructive) { api.logout() }
                }
                Section("关于") {
                    Text("See iOS 版：按安卓 See 2.3.0.1 的功能重写。登录走微博官方网页，账号数据只存在本机。")
                        .font(.footnote).foregroundColor(.secondary)
                    Text("版本 1.0.11（12）")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("我的")
            .refreshable { await loadMine() }
            .task { if myStatuses.isEmpty { await loadMine() } }
        }.navigationViewStyle(.stack)
    }

    private func profileCount(value: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value.isEmpty ? "-" : value)
                .font(.headline).foregroundColor(.primary)
            Text(title).font(.caption).foregroundColor(.secondary)
        }
        .contentShape(Rectangle())
    }

    func loadMine() async {
        try? await api.refreshConfig()
        if !api.uid.isEmpty {
            try? await api.fetchMyProfile()
            myStatuses = (try? await api.userStatuses(uid: api.uid)) ?? []
        }
    }
}
