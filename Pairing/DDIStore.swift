import Foundation
import CryptoKit

/// DDI 下载与校验（1.1 spike，未真机验证）。
/// iOS 27 用 cryptex 变体；镜像运行时下载、不打包进 IPA/仓库，
/// 按 BuildManifest 里的 SHA-384 逐文件校验，对不上直接停并报原始错误。
/// 下载源是第三方仓库放的苹果镜像，哈希校验防篡改；tag 固定防上游变动。
enum DDIStore {
    /// TODO(spike): 核对与小谢 iOS 27.4 匹配的最新 tag 及 cryptex 路径，
    /// 升 tag 前先在 spike 里验过。路径不对时下载会 404 并原样报错。
    static let baseURL = URL(string:
        "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/ddi-27C47/PersonalizedImages/Xcode_iOS_DDI_Cryptex")!
    static let files = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]

    static var cacheDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask)[0]
            .appendingPathComponent("DDI", isDirectory: true)
    }

    /// 下载缺失文件并校验；返回可交给 jarvis_ensure_ddi 的目录。
    /// progress 回调只报文件名/大小，不报内容。
    static func ensureDownloaded(progress: @escaping (String) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: cacheDir,
                                                withIntermediateDirectories: true)
        for name in files {
            let dst = cacheDir.appendingPathComponent(name)
            let size = (try? FileManager.default.attributesOfItem(atPath: dst.path)[.size]
                        as? NSNumber)?.int64Value ?? 0
            if size > 0 {
                progress("\(name) 已缓存（\(size) 字节），跳过下载")
                continue
            }
            progress("下载 \(name)…")
            let (tmp, resp) = try await URLSession.shared.download(
                from: baseURL.appendingPathComponent(name))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else {
                try? FileManager.default.removeItem(at: tmp)
                throw NSError(domain: "DDIStore", code: 1, userInfo: [
                    NSLocalizedDescriptionKey:
                        "下载 \(name) 失败：HTTP \(code)（\(baseURL.appendingPathComponent(name).absoluteString)）"])
            }
            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.moveItem(at: tmp, to: dst)
            let got = (try? FileManager.default.attributesOfItem(atPath: dst.path)[.size]
                       as? NSNumber)?.int64Value ?? 0
            progress("\(name) 下载完（\(got) 字节）")
        }
        try verifyAgainstManifest(progress: progress)
        return cacheDir
    }

    /// 读 BuildManifest.plist，递归找每个文件对应的 SHA-384 摘要逐一比对。
    /// manifest 结构以实际下载文件为准：找不到某文件的摘要就抛错并带上
    /// manifest 顶层键名，spike 时照原始报错调整，不静默放行。
    static func verifyAgainstManifest(progress: (String) -> Void) throws {
        let manifestURL = cacheDir.appendingPathComponent("BuildManifest.plist")
        let data = try Data(contentsOf: manifestURL)
        guard let plist = try PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any] else {
            throw NSError(domain: "DDIStore", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "BuildManifest.plist 解析失败（顶层不是字典）"])
        }
        for name in files where name != "BuildManifest.plist" {
            guard let expected = findDigest(in: plist, forFile: name) else {
                throw NSError(domain: "DDIStore", code: 3, userInfo: [
                    NSLocalizedDescriptionKey:
                        "BuildManifest 里找不到 \(name) 的 SHA-384 摘要，顶层键：\(plist.keys.sorted().joined(separator: ","))"])
            }
            let actual = try sha384(cacheDir.appendingPathComponent(name))
            guard actual.lowercased() == expected.lowercased() else {
                throw NSError(domain: "DDIStore", code: 4, userInfo: [
                    NSLocalizedDescriptionKey:
                        "\(name) SHA-384 对不上：manifest=\(expected) 实际=\(actual)，已停，不安装"])
            }
            progress("\(name) SHA-384 校验通过")
        }
    }

    /// 在 plist 任意层级找「键名含文件名、值是 96 位 hex」或
    /// 「同一字典里有文件名引用 + Digest/SHA384 键」的摘要。
    private static func findDigest(in node: Any, forFile name: String) -> String? {
        func isDigest(_ s: String) -> Bool {
            s.count == 96 && s.allSatisfy { $0.isHexDigit }
        }
        if let dict = node as? [String: Any] {
            for (k, v) in dict {
                if k.contains(name), let s = v as? String, isDigest(s) { return s }
                if let s = v as? String, s.contains(name) {
                    for dk in ["Digest", "digest", "SHA384", "sha384", "Hash", "hash"] {
                        if let d = dict[dk] as? String, isDigest(d) { return d }
                        if let d = dict[dk] as? Data, d.count == 48 {
                            return d.map { String(format: "%02x", $0) }.joined()
                        }
                    }
                }
                if let found = findDigest(in: v, forFile: name) { return found }
            }
        } else if let arr = node as? [Any] {
            for v in arr {
                if let found = findDigest(in: v, forFile: name) { return found }
            }
        }
        return nil
    }

    /// 流式 SHA-384（Image.dmg 约 100MB，不整文件读进内存）。
    static func sha384(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA384()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
