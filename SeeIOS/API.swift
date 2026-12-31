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
}

struct WBPic: Identifiable, Hashable {
    var id: String { url }
    var url: String
    var liveVideo: String? = nil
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
        UserDefaults.standard.removeObject(forKey: "wb_uid")
        UserDefaults.standard.removeObject(forKey: "wb_name")
        UserDefaults.standard.removeObject(forKey: "wb_avatar")
        WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                 modifiedSince: .distantPast) {}
    }

    // MARK: - transport

    private func request(_ path: String, method: String = "GET",
                         form: [String: String]? = nil) async throws -> [String: Any] {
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
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if body.contains("passport") || body.contains("登录") { throw WBError.notLoggedIn }
            throw WBError.http(code, body)
        }
        if let ok = obj["ok"] as? Int, ok == 0 {
            let msg = (obj["msg"] as? String) ?? (obj["message"] as? String) ?? "接口返回失败"
            if msg.contains("登录") || msg.contains("login") { throw WBError.notLoggedIn }
            throw WBError.api(msg)
        }
        return obj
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
            self.loggedIn = login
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
                UserDefaults.standard.set(user.name, forKey: "wb_name")
                UserDefaults.standard.set(user.avatar, forKey: "wb_avatar")
            }
        }
    }

    // MARK: - timelines & lists

    func homeTimeline(maxID: String = "") async throws -> (statuses: [WBStatus], maxID: String) {
        var lastError: Error = WBError.api("时间线为空")
        let paths = [
            "/feed/friends?max_id=\(maxID)",
            "/api/container/getIndex?containerid=102803&since_id=\(maxID)",
        ]
        for p in paths {
            do {
                let obj = try await request(p)
                let list = Self.extractStatuses(obj)
                if !list.isEmpty {
                    let next = Self.findString(obj, keys: ["max_id", "since_id"]) ?? ""
                    return (list, next)
                }
            } catch { lastError = error }
        }
        throw lastError
    }

    func userStatuses(uid: String) async throws -> [WBStatus] {
        let obj = try await request("/api/container/getIndex?type=uid&value=\(uid)&containerid=107603\(uid)")
        return Self.extractStatuses(obj)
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

    static func parseUser(_ d: [String: Any]) -> WBUser {
        WBUser(id: "\(d["id"] ?? "")",
               name: d["screen_name"] as? String ?? "",
               avatar: (d["profile_image_url"] as? String) ?? (d["avatar_hd"] as? String) ?? "",
               description: d["description"] as? String ?? "",
               followers: "\(d["followers_count"] ?? "")",
               following: "\(d["follow_count"] ?? "")",
               statusesCount: "\(d["statuses_count"] ?? "")")
    }

    static func liveVideoURL(in dict: [String: Any]) -> String? {
        let keys = ["video", "videoSrc", "video_src", "livePhotoVideo", "live_photo_video",
                    "liveVideo", "live_video", "mov", "mp4"]
        for k in keys {
            if let v = dict[k] as? String, v.hasPrefix("http") { return v }
            if let sub = dict[k] as? [String: Any] {
                for kk in ["url", "src", "stream_url"] {
                    if let v = sub[kk] as? String, v.hasPrefix("http") { return v }
                }
            }
        }
        var found: String? = nil
        walk(dict) { d in
            if found == nil {
                for (k, v) in d {
                    if let s = v as? String, s.hasPrefix("http"),
                       (s.contains(".mov") || s.contains(".mp4")),
                       k.lowercased().contains("video") || k.lowercased().contains("live") {
                        found = s
                    }
                }
            }
        }
        return found
    }

    static func parseStatus(_ d: [String: Any]) -> WBStatus? {
        guard let userDict = d["user"] as? [String: Any],
              d["text"] != nil || d["raw_text"] != nil else { return nil }
        var pics: [WBPic] = []
        if let arr = d["pics"] as? [[String: Any]] {
            for p in arr {
                let u = ((p["large"] as? [String: Any])?["url"] as? String) ?? (p["url"] as? String)
                guard let url = u else { continue }
                pics.append(WBPic(url: url, liveVideo: liveVideoURL(in: p)))
            }
        }
        if pics.isEmpty, let infos = d["pic_infos"] as? [String: Any] {
            let order = (d["pic_ids"] as? [Any])?.map { "\($0)" } ?? Array(infos.keys)
            for pid in order {
                guard let info = infos[pid] as? [String: Any] else { continue }
                let u = ((info["large"] as? [String: Any])?["url"] as? String)
                    ?? ((info["original"] as? [String: Any])?["url"] as? String)
                    ?? (info["url"] as? String)
                guard let url = u else { continue }
                pics.append(WBPic(url: url, liveVideo: liveVideoURL(in: info)))
            }
        }
        if pics.isEmpty, let b = d["bmiddle_pic"] as? String { pics = [WBPic(url: b)] }
        var video: String? = nil
        if let page = d["page_info"] as? [String: Any],
           let media = page["media_info"] as? [String: Any] {
            video = (media["stream_url_hd"] as? String) ?? (media["stream_url"] as? String)
        }
        var s = WBStatus(id: "\(d["id"] ?? UUID().uuidString)",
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
        walk(obj) { dict in
            if let mblog = dict["mblog"] as? [String: Any], let s = parseStatus(mblog) {
                if !out.contains(where: { $0.id == s.id }) { out.append(s) }
            } else if dict["user"] is [String: Any], dict["mid"] != nil,
                      dict["reposts_count"] != nil, let s = parseStatus(dict) {
                if !out.contains(where: { $0.id == s.id }) { out.append(s) }
            }
        }
        return out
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
