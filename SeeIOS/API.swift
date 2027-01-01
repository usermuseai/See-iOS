import Foundation
import WebKit

struct WBUser: Identifiable, Hashable {
    var id: String
    var name: String
    var avatar: String
    var description: String = ""
    var followers: String = ""
    var following: String = ""
    var statusesCount: String = ""
    var isFollowing: Bool = false
    var followsMe: Bool = false
}

struct WBPic: Identifiable, Hashable {
    var id: String { url }
    var url: String
    // All Live Photo video candidates, best first (signed-wrapper MOV,
    // then other MOVs, then MP4 previews). Playback/saving try each in
    // turn instead of failing on the first dead link.
    var liveVideos: [String] = []
    var liveVideo: String? { liveVideos.first }
}

struct WBStatus: Identifiable, Hashable {
    var id: String
    var mid: String
    var text: String
    var createdAt: String
    var source: String
    var user: WBUser
    var pics: [WBPic] = []
    var videoURL: String? = nil
    var reposts: Int = 0
    var comments: Int = 0
    var attitudes: Int = 0
    var liked: Bool = false
    var retweeted: Box? = nil
    final class Box: Hashable {
        let value: WBStatus
        init(_ v: WBStatus) { value = v }
        static func == (a: Box, b: Box) -> Bool { a.value.id == b.value.id }
        func hash(into h: inout Hasher) { h.combine(value.id) }
    }
}

struct WBComment: Identifiable, Hashable {
    var id: String
    var text: String
    var createdAt: String
    var user: WBUser
    var likes: Int = 0
}

struct HotItem: Identifiable, Hashable {
    var id: String { title }
    var title: String
    var desc: String = ""
}

enum WBError: LocalizedError {
    case notLoggedIn
    case http(Int, String)
    case api(String)
    var errorDescription: String? {
        switch self {
        case .notLoggedIn: return "未登录或登录已失效，请重新登录微博"
        case .http(let c, let b): return "请求失败(\(c)) \(b.prefix(120))"
        case .api(let m): return m
        }
    }
}

/// Uses the user's own Weibo web session (cookies obtained by logging in
/// on Weibo's official login page inside the app). No credentials or keys
/// from any other app are embedded.
final class WeiboAPI: ObservableObject {
    static let shared = WeiboAPI()
    @Published var loggedIn = false
    @Published var uid: String = ""
    @Published var myName: String = ""
    @Published var myAvatar: String = ""
    @Published var myFollowing: String = ""
    @Published var myFollowers: String = ""
    @Published var myStatusesCount: String = ""

    private var st: String = ""
    private let base = "https://m.weibo.cn"
    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    var cookieHeader: String {
        get { UserDefaults.standard.string(forKey: "wb_cookies") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "wb_cookies") }
    }

    init() {
        loggedIn = !cookieHeader.isEmpty
        uid = UserDefaults.standard.string(forKey: "wb_uid") ?? ""
        myName = UserDefaults.standard.string(forKey: "wb_name") ?? ""
        myAvatar = UserDefaults.standard.string(forKey: "wb_avatar") ?? ""
    }

    func saveCookies(from store: WKHTTPCookieStore, completion: @escaping () -> Void) {
        store.getAllCookies { cookies in
            let wb = cookies.filter { $0.domain.contains("weibo") || $0.domain.contains("sina") }
            self.cookieHeader = wb.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            completion()
        }
    }

    func logout() {
        cookieHeader = ""
        loggedIn = false
        uid = ""; myName = ""; myAvatar = ""
        myFollowing = ""; myFollowers = ""; myStatusesCount = ""
        UserDefaults.standard.removeObject(forKey: "wb_uid")
        UserDefaults.standard.removeObject(forKey: "wb_name")
        UserDefaults.standard.removeObject(forKey: "wb_avatar")
        WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                 modifiedSince: .distantPast) {}
    }

    // MARK: - transport

    private func requestAny(_ path: String, method: String = "GET",
                            form: [String: String]? = nil) async throws -> Any {
        guard let url = URL(string: path.hasPrefix("http") ? path : base + path) else {
            throw WBError.api("地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue(base + "/", forHTTPHeaderField: "Referer")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        if !cookieHeader.isEmpty { req.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        if let form = form {
            var f = form
            if !st.isEmpty { f["st"] = st }
            req.httpBody = f.map { "\($0.key)=\(Self.enc($0.value))" }.joined(separator: "&").data(using: .utf8)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let obj = try? JSONSerialization.jsonObject(with: data) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if body.contains("passport") || body.contains("登录") { throw WBError.notLoggedIn }
            throw WBError.http(code, body)
        }
        if let dict = obj as? [String: Any],
           let ok = dict["ok"] as? Int, ok <= 0 {
            if ok == -100 { throw WBError.notLoggedIn }
            let msg = (dict["msg"] as? String) ?? (dict["message"] as? String) ?? "接口返回失败"
            if msg.contains("登录") || msg.contains("login") { throw WBError.notLoggedIn }
            throw WBError.api(msg)
        }
        return obj
    }

    private func request(_ path: String, method: String = "GET",
                         form: [String: String]? = nil) async throws -> [String: Any] {
        let obj = try await requestAny(path, method: method, form: form)
        guard let dict = obj as? [String: Any] else {
            throw WBError.api("接口返回格式异常")
        }
        return dict
    }

    static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s
    }

    // MARK: - session

    @discardableResult
    func refreshConfig() async throws -> Bool {
        let obj = try await request("/api/config")
        let data = obj["data"] as? [String: Any] ?? [:]
        st = data["st"] as? String ?? st
        let login = (data["login"] as? Bool) ?? ((data["login"] as? Int) == 1)
        if let u = data["uid"] { uid = "\(u)" }
        await MainActor.run {
            // /api/config sometimes reports login=false for a session that
            // still loads the timeline; never kick the user back to the
            // login page while saved cookies exist. Only manual logout
            // clears the session.
            if login || self.cookieHeader.isEmpty {
                self.loggedIn = login
            }
            UserDefaults.standard.set(self.uid, forKey: "wb_uid")
        }
        if login && myName.isEmpty { try? await fetchMyProfile() }
        return login
    }

    func fetchMyProfile() async throws {
        guard !uid.isEmpty else { return }
        let obj = try await request("/api/container/getIndex?type=uid&value=\(uid)")
        if let info = (obj["data"] as? [String: Any])?["userInfo"] as? [String: Any] {
            let user = Self.parseUser(info)
            await MainActor.run {
                self.myName = user.name
                self.myAvatar = user.avatar
                self.myFollowing = user.following
                self.myFollowers = user.followers
                self.myStatusesCount = user.statusesCount
                UserDefaults.standard.set(user.name, forKey: "wb_name")
                UserDefaults.standard.set(user.avatar, forKey: "wb_avatar")
            }
        }
    }

    // MARK: - timelines & lists

    func homeTimeline(maxID: String = "", knownIDs: Set<String> = []) async throws -> (statuses: [WBStatus], maxID: String) {
        let cursor = maxID.trimmingCharacters(in: .whitespacesAndNewlines)
        var paths: [String]
        if cursor.isEmpty {
            // The first page must not send an empty max_id: Weibo can answer
            // that with a tiny/degenerate page and an unusable cursor.
            paths = ["/feed/friends"]
        } else {
            // Depending on the account/session, the returned cursor has to be
            // sent back as max_id or as next_cursor. Try both, and if the
            // first spelling merely repeats the page we already have, fall
            // through to the second spelling instead of looking "stuck".
            let encoded = Self.enc(cursor)
            paths = [
                "/feed/friends?max_id=\(encoded)",
                "/feed/friends?next_cursor=\(encoded)",
            ]
        }

        var lastError: Error = WBError.api("时间线为空")
        var duplicatePage: (statuses: [WBStatus], maxID: String)? = nil
        var emptyPage: (statuses: [WBStatus], maxID: String)? = nil

        for path in paths {
            do {
                let obj = try await requestAny(path)
                let list = Self.extractStatuses(obj)
                let next = Self.timelineCursor(obj) ?? ""
                if list.isEmpty {
                    if emptyPage == nil { emptyPage = (list, next) }
                    continue
                }
                if knownIDs.isEmpty || list.contains(where: { !knownIDs.contains($0.id) }) {
                    return (list, next)
                }
                duplicatePage = (list, next)
            } catch {
                lastError = error
            }
        }

        if cursor.isEmpty {
            // Older mobile-web card feed, only as a first-page fallback. The
            // 102803 container is the hot/recommended feed, not the user's
            // following timeline, so it must not be used for pagination.
            do {
                let obj = try await requestAny("/index/friends?format=cards")
                let list = Self.extractStatuses(obj)
                if !list.isEmpty {
                    // This fallback's cursor belongs to /index/friends;
                    // feeding it to /feed/friends pagination repeats or
                    // corrupts the timeline. Return no cursor so the
                    // home view does not auto-paginate from it.
                    return (list, "")
                }
                if emptyPage == nil { emptyPage = (list, "") }
            } catch {
                lastError = error
            }
        }

        if let duplicatePage = duplicatePage { return duplicatePage }
        if let emptyPage = emptyPage { return emptyPage }
        throw lastError
    }

    func userInfo(uid: String) async throws -> WBUser? {
        guard !uid.isEmpty else { return nil }
        let obj = try await request("/api/container/getIndex?type=uid&value=\(Self.enc(uid))")
        guard let info = (obj["data"] as? [String: Any])?["userInfo"] as? [String: Any] else {
            return nil
        }
        return Self.parseUser(info)
    }

    func userProfile(uid: String, page: Int = 1, sinceID: String = "") async throws
        -> (user: WBUser?, statuses: [WBStatus], nextPage: Int, sinceID: String, hasMore: Bool) {
        guard !uid.isEmpty else { throw WBError.api("无法识别博主 UID") }

        var fallbackUser: WBUser? = nil
        if page == 1 && sinceID.isEmpty {
            // The dedicated profile endpoint is the one that reliably carries
            // following/follow_me and the full counts.
            fallbackUser = try? await userInfo(uid: uid)
        }

        let containers = sinceID.isEmpty
            ? ["107603\(uid)", "230413\(uid)_-_WEIBO_SECOND_PROFILE_WEIBO"]
            : ["107603\(uid)"]
        var lastError: Error = WBError.api("博主主页加载失败")
        var emptyResult: (user: WBUser?, statuses: [WBStatus], nextPage: Int, sinceID: String, hasMore: Bool)? = nil

        for container in containers {
            var path = "/api/container/getIndex?type=uid&value=\(Self.enc(uid))"
                + "&containerid=\(Self.enc(container))&luicode=10000011&lfid=100505\(Self.enc(uid))"
            if sinceID.isEmpty {
                path += "&page=\(max(page, 1))"
            } else {
                path += "&since_id=\(Self.enc(sinceID))"
            }

            do {
                let obj = try await request(path)
                let data = obj["data"] as? [String: Any] ?? [:]
                let list = Self.extractStatuses(obj)
                var user = (data["userInfo"] as? [String: Any]).map(Self.parseUser) ?? fallbackUser
                if var merged = user, let fallback = fallbackUser, merged.id == fallback.id {
                    if merged.name.isEmpty { merged.name = fallback.name }
                    if merged.avatar.isEmpty { merged.avatar = fallback.avatar }
                    if merged.description.isEmpty { merged.description = fallback.description }
                    if merged.followers.isEmpty { merged.followers = fallback.followers }
                    if merged.following.isEmpty { merged.following = fallback.following }
                    if merged.statusesCount.isEmpty { merged.statusesCount = fallback.statusesCount }
                    merged.isFollowing = fallback.isFollowing
                    merged.followsMe = fallback.followsMe
                    user = merged
                }

                let cardlist = data["cardlistInfo"] as? [String: Any]
                let rawSince = cardlist?["since_id"] ?? data["since_id"]
                let nextSince = rawSince.map { "\($0)" } ?? ""
                let validSince = (!nextSince.isEmpty && nextSince != "0" && nextSince != "-1")
                    ? nextSince : ""
                let result = (user: user, statuses: list, nextPage: page + 1,
                              sinceID: validSince, hasMore: !list.isEmpty)
                if !list.isEmpty { return result }
                if emptyResult == nil { emptyResult = result }
            } catch {
                lastError = error
            }
        }

        if let emptyResult = emptyResult { return emptyResult }
        if let fallbackUser = fallbackUser {
            return (fallbackUser, [], page + 1, "", false)
        }
        throw lastError
    }

    func userStatuses(uid: String) async throws -> [WBStatus] {
        try await userProfile(uid: uid).statuses
    }

    func relationUsers(uid: String, kind: String, page: Int = 1, sinceID: String = "") async throws
        -> (users: [WBUser], nextPage: Int, sinceID: String, hasMore: Bool) {
        guard !uid.isEmpty else { throw WBError.api("无法识别用户 UID") }
        let isFollowing = kind == "following"
        var containers = [isFollowing ? "231051_-_followers_-\(uid)" : "231051_-_fans_-\(uid)"]
        if isFollowing && uid == self.uid {
            containers.append("231093_-_selffollowed")
        }

        var lastError: Error = WBError.api(isFollowing ? "关注列表加载失败" : "粉丝列表加载失败")
        var emptyResult: (users: [WBUser], nextPage: Int, sinceID: String, hasMore: Bool)? = nil

        for container in containers {
            var path = "/api/container/getIndex?containerid=\(Self.enc(container))"
                + "&luicode=10000011&lfid=100505\(Self.enc(uid))"
                + "&type=uid&value=\(Self.enc(uid))"
            if sinceID.isEmpty {
                path += "&page=\(max(page, 1))"
            } else {
                path += "&since_id=\(Self.enc(sinceID))"
            }

            do {
                let obj = try await request(path)
                var users = Self.extractRelationUsers(obj)
                if isFollowing && uid == self.uid {
                    users = users.map { user in
                        var copy = user
                        copy.isFollowing = true
                        return copy
                    }
                }
                let data = obj["data"] as? [String: Any] ?? [:]
                let cardlist = data["cardlistInfo"] as? [String: Any]
                let rawSince = cardlist?["since_id"] ?? data["since_id"]
                let nextSince = rawSince.map { "\($0)" } ?? ""
                let validSince = (!nextSince.isEmpty && nextSince != "0" && nextSince != "-1")
                    ? nextSince : ""
                let result = (users: users, nextPage: page + 1,
                              sinceID: validSince, hasMore: !users.isEmpty)
                if !users.isEmpty { return result }
                if emptyResult == nil { emptyResult = result }
            } catch {
                lastError = error
            }
        }

        if let emptyResult = emptyResult { return emptyResult }
        throw lastError
    }

    static func extractRelationUsers(_ obj: Any) -> [WBUser] {
        var out: [WBUser] = []
        var seen = Set<String>()

        func add(_ dict: [String: Any]) {
            let user = parseUser(dict)
            guard !user.id.isEmpty, !user.name.isEmpty,
                  seen.insert(user.id).inserted else { return }
            out.append(user)
        }

        func collect(_ value: Any?) {
            if let array = value as? [Any] {
                for item in array { collect(item) }
                return
            }
            guard let dict = value as? [String: Any] else { return }

            if let users = dict["users"] as? [Any] {
                for item in users {
                    guard let itemDict = item as? [String: Any] else { continue }
                    if let nested = itemDict["user"] as? [String: Any] {
                        add(nested)
                    } else {
                        add(itemDict)
                    }
                }
            }
            if dict["mblog"] == nil,
               let user = dict["user"] as? [String: Any] {
                add(user)
            }
            collect(dict["card_group"])
            collect(dict["cards"])
        }

        if let root = obj as? [String: Any] {
            let data = root["data"] as? [String: Any]
            collect(data?["cards"])
            if out.isEmpty { collect(data?["users"]) }
            if out.isEmpty { collect(root["cards"]) }
            if out.isEmpty { collect(root["users"]) }
        } else {
            collect(obj)
        }
        return out
    }

    func hotSearch() async throws -> [HotItem] {
        let cid = Self.enc("106003type=25&t=3&disable_hot=1&filter_type=realtimehot")
        let obj = try await request("/api/container/getIndex?containerid=\(cid)")
        var items: [HotItem] = []
        Self.walk(obj) { dict in
            if let desc = dict["desc"] as? String, !desc.isEmpty,
               dict["scheme"] != nil || dict["desc_extr"] != nil {
                let extra = dict["desc_extr"] as? String ?? ""
                if !items.contains(where: { $0.title == desc }) {
                    items.append(HotItem(title: desc, desc: extra))
                }
            }
        }
        return items
    }

    func search(keyword: String) async throws -> [WBStatus] {
        let cid = Self.enc("100103type=1&q=\(keyword)")
        let obj = try await request("/api/container/getIndex?containerid=\(cid)")
        return Self.extractStatuses(obj)
    }

    // Timeline payloads often only carry a signed MP4 preview (videoSrc)
    // for a Live Photo. The status-detail payloads carry pic_infos /
    // live_photo with the original paired MOV, so refetch on demand.
    func liveCandidates(statusID: String, picIndex: Int) async -> [String] {
        guard !statusID.isEmpty else { return [] }
        let paths = [
            "/statuses/show?id=\(Self.enc(statusID))",
            "https://weibo.com/ajax/statuses/show?id=\(Self.enc(statusID))&isGetLongText=true",
        ]
        for path in paths {
            guard let obj = try? await request(path) else { continue }
            var dicts: [[String: Any]] = [obj]
            if let data = obj["data"] as? [String: Any] {
                dicts.append(data)
                if let status = data["status"] as? [String: Any] { dicts.append(status) }
            }
            if let status = obj["status"] as? [String: Any] { dicts.append(status) }
            for dict in dicts {
                if let parsed = Self.parseStatus(dict),
                   parsed.pics.indices.contains(picIndex),
                   !parsed.pics[picIndex].liveVideos.isEmpty {
                    return parsed.pics[picIndex].liveVideos
                }
            }
        }
        return []
    }

    func comments(status: WBStatus) async throws -> [WBComment] {
        let obj = try await request("/comments/hotflow?id=\(status.mid)&mid=\(status.mid)&max_id_type=0")
        var out: [WBComment] = []
        Self.walk(obj) { dict in
            if let text = dict["text"] as? String,
               let userDict = dict["user"] as? [String: Any],
               dict["id"] != nil, dict["created_at"] != nil, dict["like_counts"] != nil || dict["like_count"] != nil {
                let c = WBComment(id: "\(dict["id"] ?? UUID().uuidString)",
                                  text: Self.stripHTML(text),
                                  createdAt: dict["created_at"] as? String ?? "",
                                  user: Self.parseUser(userDict),
                                  likes: Self.int(dict["like_counts"] ?? dict["like_count"]))
                if !out.contains(where: { $0.id == c.id }) { out.append(c) }
            }
        }
        return out
    }

    // MARK: - actions

    func like(_ s: WBStatus) async throws {
        _ = try await request("/api/attitudes/create", method: "POST", form: ["id": s.mid])
    }
    func unlike(_ s: WBStatus) async throws {
        _ = try await request("/api/attitudes/destroy", method: "POST", form: ["id": s.mid])
    }
    func comment(_ s: WBStatus, text: String) async throws {
        _ = try await request("/api/comments/create", method: "POST", form: ["id": s.mid, "content": text])
    }
    func repost(_ s: WBStatus, text: String) async throws {
        _ = try await request("/api/statuses/repost", method: "POST", form: ["id": s.mid, "content": text])
    }
    func post(text: String) async throws {
        _ = try await request("/api/statuses/update", method: "POST", form: ["content": text])
    }
    func follow(uid: String) async throws {
        _ = try? await refreshConfig()
        _ = try await request("/api/friendships/create", method: "POST", form: ["uid": uid])
    }
    func unfollow(uid: String) async throws {
        _ = try? await refreshConfig()
        do {
            // Weibo's historical endpoint spelling is "destory".
            _ = try await request("/api/friendships/destory", method: "POST", form: ["uid": uid])
        } catch {
            _ = try await request("/api/friendships/destroy", method: "POST", form: ["uid": uid])
        }
    }

    // MARK: - parsing helpers

    static func int(_ v: Any?) -> Int {
        if let i = v as? Int { return i }
        if let s = v as? String { return Int(s) ?? 0 }
        if let d = v as? Double { return Int(d) }
        return 0
    }

    static func stripHTML(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"]
        for (k, v) in entities { t = t.replacingOccurrences(of: k, with: v) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func bool(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let i = v as? Int { return i != 0 }
        if let s = v as? String { return s == "1" || s.lowercased() == "true" }
        return false
    }

    static func parseUser(_ d: [String: Any]) -> WBUser {
        WBUser(id: "\(d["id"] ?? "")",
               name: d["screen_name"] as? String ?? "",
               avatar: (d["avatar_hd"] as? String) ?? (d["profile_image_url"] as? String) ?? "",
               description: d["description"] as? String ?? "",
               followers: "\(d["followers_count"] ?? d["followers_count_str"] ?? "")",
               following: "\(d["follow_count"] ?? d["following_count"] ?? d["friends_count"] ?? "")",
               statusesCount: "\(d["statuses_count"] ?? d["statuses_count_str"] ?? "")",
               isFollowing: bool(d["following"]),
               followsMe: bool(d["follow_me"] ?? d["followMe"]))
    }

    static func normalizedLiveVideoURL(_ raw: String) -> String {
        var value = raw.replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("//") { value = "https:" + value }
        if value.hasPrefix("http://") {
            value = "https://" + String(value.dropFirst("http://".count))
        }

        // IMPORTANT: do not unwrap video.weibo.com/media/play?livephoto=...
        // The bare livephoto.us.sinaimg.cn MOV returns 403; the wrapper
        // redirects to a signed MOV URL (Expires/ssig/KID) that plays and
        // downloads. Keep an existing wrapper exactly as the API gave it.
        if let components = URLComponents(string: value),
           components.host?.contains("video.weibo.com") == true,
           components.queryItems?.contains(where: { $0.name == "livephoto" }) == true {
            return value
        }

        // A bare unsigned Live Photo MOV must go through the wrapper so
        // Weibo can sign it. Already-signed URLs are left alone.
        if let components = URLComponents(string: value),
           components.host?.contains("livephoto") == true,
           components.path.lowercased().hasSuffix(".mov") {
            let queryNames = Set((components.queryItems ?? []).map { $0.name.lowercased() })
            if !queryNames.contains("expires") && !queryNames.contains("ssig") {
                var allowed = CharacterSet.alphanumerics
                allowed.insert(charactersIn: "-._~")
                let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "https://video.weibo.com/media/play?livephoto=\(encoded)"
            }
        }
        return value
    }

    static func liveVideoURLs(in dict: [String: Any]) -> [String] {
        var candidates: [(score: Int, order: Int, url: String)] = []
        var order = 0

        func add(_ raw: String, key: String) {
            guard raw.hasPrefix("http") || raw.hasPrefix("//") else { return }
            let url = normalizedLiveVideoURL(raw)
            let lowerURL = url.lowercased()
            let lowerKey = key.lowercased()
            guard lowerURL.contains(".mov") || lowerURL.contains(".mp4") ||
                  lowerURL.contains("livephoto") else { return }

            var score = 0
            if lowerURL.contains("livephoto.us.sinaimg.cn") { score += 120 }
            if lowerURL.contains(".mov") { score += 90 }
            if lowerURL.contains("livephoto") { score += 45 }
            if lowerKey == "video" || lowerKey.contains("live") { score += 55 }
            if lowerKey.contains("videosrc") || lowerKey.contains("video_src") { score += 10 }
            if lowerURL.contains(".mp4") { score += 5 }
            candidates.append((score, order, url))
            order += 1
        }

        let keys = ["video", "live_photo", "livePhoto", "livePhotoVideo", "live_photo_video",
                    "liveVideo", "live_video", "mov", "videoSrc", "video_src", "mp4"]
        for key in keys {
            if let value = dict[key] as? String {
                add(value, key: key)
            }
            if let sub = dict[key] as? [String: Any] {
                for subKey in ["url", "src", "stream_url"] {
                    if let value = sub[subKey] as? String {
                        add(value, key: key)
                    }
                }
            }
        }

        walk(dict) { nested in
            for (key, value) in nested {
                guard let string = value as? String else { continue }
                let lowerKey = key.lowercased()
                if lowerKey.contains("video") || lowerKey.contains("live") {
                    add(string, key: key)
                }
            }
        }

        var seen = Set<String>()
        return candidates.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.order < $1.order
        }.map { $0.url }.filter { seen.insert($0).inserted }
    }

    static func liveVideoURL(in dict: [String: Any]) -> String? {
        liveVideoURLs(in: dict).first
    }

    static func statusLivePhotoURLs(_ dict: [String: Any], picCount: Int) -> [Int: String] {
        var liveURLs: [String] = []
        if let array = dict["live_photo"] as? [Any] {
            for item in array {
                if let string = item as? String, string.hasPrefix("http") {
                    liveURLs.append(normalizedLiveVideoURL(string))
                } else if let nested = item as? [String: Any],
                          let url = liveVideoURL(in: nested) {
                    liveURLs.append(url)
                }
            }
        } else if let string = dict["live_photo"] as? String, string.hasPrefix("http") {
            liveURLs.append(normalizedLiveVideoURL(string))
        }

        var result: [Int: String] = [:]
        if let picVideo = dict["pic_video"] as? String {
            // Format: "0:<live-photo-id>,2:<live-photo-id>".
            for pair in picVideo.split(separator: ",") {
                let parts = pair.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2, let index = Int(parts[0]) else { continue }
                let mediaID = parts[1].trimmingCharacters(in: .whitespaces)
                if let matched = liveURLs.first(where: { $0.contains(mediaID) }) {
                    result[index] = matched
                } else if !mediaID.isEmpty {
                    result[index] = normalizedLiveVideoURL(
                        "https://livephoto.us.sinaimg.cn/\(mediaID).mov")
                }
            }
        }

        if result.isEmpty, !liveURLs.isEmpty {
            if liveURLs.count == picCount {
                for (index, url) in liveURLs.enumerated() {
                    result[index] = url
                }
            } else if picCount == 1 {
                result[0] = liveURLs[0]
            }
        }
        return result
    }

    static func parseStatus(_ d: [String: Any]) -> WBStatus? {
        guard let userDict = d["user"] as? [String: Any],
              d["text"] != nil || d["raw_text"] != nil || d["pics"] != nil ||
              d["pic_infos"] != nil || d["page_info"] != nil ||
              d["retweeted_status"] != nil else { return nil }
        var arrayPics: [WBPic] = []
        if let arr = d["pics"] as? [[String: Any]] {
            for p in arr {
                let u = ((p["largest"] as? [String: Any])?["url"] as? String)
                    ?? ((p["original"] as? [String: Any])?["url"] as? String)
                    ?? ((p["large"] as? [String: Any])?["url"] as? String)
                    ?? (p["url"] as? String)
                guard let url = u else { continue }
                arrayPics.append(WBPic(url: url, liveVideos: liveVideoURLs(in: p)))
            }
        }

        var infoPics: [WBPic] = []
        if let infos = d["pic_infos"] as? [String: Any] {
            let order = (d["pic_ids"] as? [Any])?.map { "\($0)" } ?? Array(infos.keys)
            for pid in order {
                guard let info = infos[pid] as? [String: Any] else { continue }
                let u = ((info["largest"] as? [String: Any])?["url"] as? String)
                    ?? ((info["original"] as? [String: Any])?["url"] as? String)
                    ?? ((info["large"] as? [String: Any])?["url"] as? String)
                    ?? (info["url"] as? String)
                guard let url = u else { continue }
                infoPics.append(WBPic(url: url, liveVideos: liveVideoURLs(in: info)))
            }
        }

        // pic_infos is where a Live Photo's original paired MOV (with
        // audio) lives; pics[] may only carry a silent MP4 preview.
        var pics = infoPics.count >= arrayPics.count && !infoPics.isEmpty ? infoPics : arrayPics
        // Merge candidates from both representations; pic_infos MOVs stay
        // ahead of pics[] previews, and every candidate remains available
        // as a fallback if the first link is dead.
        for index in pics.indices {
            var merged: [String] = []
            var seen = Set<String>()
            let sources = [index < infoPics.count ? infoPics[index].liveVideos : [],
                           index < arrayPics.count ? arrayPics[index].liveVideos : []]
            for source in sources {
                for candidate in source where seen.insert(candidate).inserted {
                    merged.append(candidate)
                }
            }
            pics[index].liveVideos = merged
        }
        for (index, liveURL) in statusLivePhotoURLs(d, picCount: pics.count)
        where pics.indices.contains(index) {
            pics[index].liveVideos.removeAll { $0 == liveURL }
            pics[index].liveVideos.insert(liveURL, at: 0)
        }
        // Derived candidate: a Live Photo's paired MOV lives at
        // livephoto.us.sinaimg.cn/<pid>.mov (through the signing wrapper),
        // where pid is the still image's file name. Timeline payloads
        // sometimes give only a preview link that returns a non-video
        // body, so always add the derived original as a candidate.
        for i in pics.indices where !pics[i].liveVideos.isEmpty {
            let fileName = URL(string: pics[i].url)?.lastPathComponent ?? ""
            let pid = (fileName as NSString).deletingPathExtension
            if pid.count >= 10 {
                let derived = normalizedLiveVideoURL(
                    "https://livephoto.us.sinaimg.cn/\(pid).mov")
                if !pics[i].liveVideos.contains(derived) {
                    pics[i].liveVideos.insert(derived, at: 0)
                }
            }
        }
        if pics.isEmpty, let b = d["bmiddle_pic"] as? String { pics = [WBPic(url: b)] }
        var video: String? = nil
        if let page = d["page_info"] as? [String: Any],
           let media = page["media_info"] as? [String: Any] {
            video = (media["stream_url_hd"] as? String) ?? (media["stream_url"] as? String)
        }
        var s = WBStatus(id: "\(d["id"] ?? d["mid"] ?? UUID().uuidString)",
                         mid: "\(d["mid"] ?? d["id"] ?? "")",
                         text: stripHTML((d["text"] as? String) ?? (d["raw_text"] as? String) ?? ""),
                         createdAt: d["created_at"] as? String ?? "",
                         source: stripHTML(d["source"] as? String ?? ""),
                         user: parseUser(userDict),
                         pics: pics, videoURL: video,
                         reposts: int(d["reposts_count"]),
                         comments: int(d["comments_count"]),
                         attitudes: int(d["attitudes_count"]),
                         liked: (d["attitudes_status"] as? Int) == 1)
        if let rt = d["retweeted_status"] as? [String: Any], let parsed = parseStatus(rt) {
            s.retweeted = WBStatus.Box(parsed)
        }
        return s
    }

    static func extractStatuses(_ obj: Any) -> [WBStatus] {
        var out: [WBStatus] = []
        var seen = Set<String>()

        func add(_ status: WBStatus?) {
            guard let status = status, seen.insert(status.id).inserted else { return }
            out.append(status)
        }

        func collectCards(_ value: Any?) {
            if let array = value as? [Any] {
                for item in array { collectCards(item) }
                return
            }
            guard let dict = value as? [String: Any] else { return }
            if let mblog = dict["mblog"] as? [String: Any] {
                add(parseStatus(mblog))
            } else if dict["user"] is [String: Any],
                      dict["mid"] != nil || dict["id"] != nil,
                      dict["reposts_count"] != nil || dict["comments_count"] != nil {
                add(parseStatus(dict))
            }
            // Card feeds nest the actual posts under card_group/cards. Keep
            // the server order instead of walking a Swift dictionary, whose
            // iteration order is not the JSON order.
            collectCards(dict["card_group"])
            collectCards(dict["cards"])
        }

        if let root = obj as? [String: Any] {
            let data = root["data"] as? [String: Any]
            for array in [data?["statuses"] as? [Any], root["statuses"] as? [Any]] {
                guard let array = array else { continue }
                for item in array {
                    guard let dict = item as? [String: Any] else { continue }
                    add(parseStatus((dict["mblog"] as? [String: Any]) ?? dict))
                }
            }
            if out.isEmpty {
                collectCards(data?["cards"])
                collectCards(root["cards"])
                collectCards(data?["card_group"])
                collectCards(root["card_group"])
            }
        }

        if out.isEmpty {
            // Legacy card feeds can return a top-level array whose first
            // element is the envelope containing card_group/cards.
            collectCards(obj)
        }

        if out.isEmpty {
            // Last-resort recursive scan for unfamiliar envelopes. Do not
            // descend into retweeted_status: the original post is already
            // rendered inside its repost and must not become a separate row.
            func visit(_ value: Any) {
                if let dict = value as? [String: Any] {
                    if let mblog = dict["mblog"] as? [String: Any] {
                        add(parseStatus(mblog))
                    } else if dict["user"] is [String: Any], dict["mid"] != nil,
                              dict["reposts_count"] != nil {
                        add(parseStatus(dict))
                    }
                    for (key, child) in dict where key != "retweeted_status" {
                        visit(child)
                    }
                } else if let array = value as? [Any] {
                    for child in array { visit(child) }
                }
            }
            visit(obj)
        }
        return out
    }

    static func timelineCursor(_ obj: Any) -> String? {
        let root = (obj as? [String: Any])
            ?? ((obj as? [Any])?.first as? [String: Any])
            ?? [:]
        let data = root["data"] as? [String: Any]
        let candidates: [[String: Any]?] = [
            data,
            root,
            data?["cardlistInfo"] as? [String: Any],
            root["cardlistInfo"] as? [String: Any],
        ]
        // Only read the cursor from the envelope. Searching every nested
        // dictionary can pick up an unrelated max_id from a status, comment
        // or media object and pagination then repeats the same page.
        for candidate in candidates {
            guard let candidate = candidate else { continue }
            for key in ["next_cursor", "since_id", "max_id", "nextCursor"] {
                guard let raw = candidate[key] else { continue }
                let value = "\(raw)".trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && value != "0" && value != "-1" &&
                   value != "null" && value != "<null>" {
                    return value
                }
            }
        }
        return nil
    }

    static func walk(_ obj: Any, _ visit: ([String: Any]) -> Void) {
        if let d = obj as? [String: Any] {
            visit(d)
            for v in d.values { walk(v, visit) }
        } else if let a = obj as? [Any] {
            for v in a { walk(v, visit) }
        }
    }

    static func findString(_ obj: Any, keys: [String]) -> String? {
        var found: String? = nil
        walk(obj) { d in
            if found == nil {
                for k in keys where d[k] != nil {
                    let v = "\(d[k]!)"
                    if v != "0" && !v.isEmpty { found = v }
                }
            }
        }
        return found
    }
}
