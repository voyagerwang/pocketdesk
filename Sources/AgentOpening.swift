/**
 * [INPUT]: AgentRunner 的应用解析和打开执行器、ChromeBookmarks 与 AppOperator 的名称匹配。
 * [OUTPUT]: 瓜子影视复用扩展屏全屏策略，区分普通打开、项目导航和带派单的复合请求，限定本机 Codex 不回退到网页。
 * [POS]: AgentRunner 的目标选择规则，与 AgentQuickOpen 共用身份判断，不管理任务权限。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation

extension AgentRunner {
    static func openResolved(_ app: (display: String, path: String), taskId: String?, completion: @escaping (String) -> Void) {
        if let taskId, Bundle(path: app.path)?.bundleIdentifier == GuaziMedia.bundleID {
            GuaziMedia.run(app.path, nil, { canControl(taskId) }) { message, ok in
                completion(ok ? AgentReplies.app("瓜子影视已全屏") : "未完成：" + message)
            }
            return
        }
        switch openApp(app.path) {
        case .success: completion(AgentReplies.app(app.display))
        case .failure(let error): completion("未打开：" + error.localizedDescription)
        }
    }
    static func openTarget(_ name: String, taskId: String? = nil, completion: @escaping (String) -> Void) {
        if let app = resolveApp(name) {
            openResolved(app, taskId: taskId, completion: completion)
            return
        }
        if isLocalCodexName(name) {
            completion("未打开：未找到唯一的本机 Codex/ChatGPT 应用。请核对应用配置；此名称不能改为浏览器书签或网页。"); return
        }
        do {
            let matches = ChromeBookmarks.matches(name, entries: try readBookmarks())
            if matches.count == 1 { openBookmark(matches[0].id, completion); return }
            if matches.isEmpty { completion("未打开：本机应用和 Chrome 书签没有匹配项。网页目标仍可打开，请继续用 search_web 查找目标官网，再用 open_page 打开；不要要求用户先收藏。"); return }
            let data = try JSONSerialization.data(withJSONObject: ["candidates": matches.prefix(30).map(\.json), "total": matches.count])
            completion("有多个书签候选，请用户选择后再打开：" + (String(data: data, encoding: .utf8) ?? "{}"))
        } catch { completion("未打开：无法读取 Chrome 书签：" + error.localizedDescription) }
    }

    static func isLocalCodexName(_ name: String) -> Bool {
        AppOperator.spokenNameCandidates(name).contains { ["codex", "chatgpt"].contains($0) }
    }

    static func isLocalCodexOpening(_ text: String) -> Bool {
        text.range(of: "(?:打开|启动)(?:一下)?\\s*(?:(?:我(?:的)?|本机(?:的)?|本地(?:的)?|电脑(?:上(?:的)?)?)\\s*)*(?:codex|chat\\s*gpt)\\s*(?:应用|软件|客户端)?\\s*[吧呀啊。.!！?？]*\\s*$",
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 只识别首个打开命令的工作空间约束；不从冒号、换行或后续问题正文提取项目。
    static func workspaceProjectOpeningApp(_ text: String) -> String? {
        let command = text.components(separatedBy: CharacterSet(charactersIn: "：:\n。！？!?，,；;")).first ?? text
        let app = "(work\\s*(?:buddy|body)|z\\s*code)"
        let project = "(?:项目|工作空间|工作区)"
        let patterns = [
            "(?:打开|进入|切换到)(?:一下)?\\s*" + app + "\\s*(?:的|里(?:面|边)?(?:的)?|中(?:的)?|内(?:的)?)?\\s*.{0,80}?" + project + "\\s*(?:里|中|下|内)?\\s*(?:吧|呀|啊|一下)?$",
            "(?:在|到)\\s*" + app + "\\s*(?:里(?:面|边)?|中|内)?\\s*(?:打开|进入|切换到)\\s*.{0,80}?" + project + "\\s*(?:吧|呀|啊|一下)?$",
            app + "\\s*(?:的|里(?:面|边)?的)\\s*.{0,80}?" + project + "\\s*(?:打开|切换到)\\s*(?:吧|呀|啊|一下)?$",
            "\\bopen\\s+(?:the\\s+)?(?:.{1,80}?\\s+)?(?:project|workspace)\\s+(?:in|of)\\s+" + app + "\\s*$",
            "\\bopen\\s+" + app + "(?:['’]s)?\\s+(?:.{1,80}?\\s+)?(?:project|workspace)\\s*$",
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
                  let range = Range(match.range(at: 1), in: command) else { continue }
            return AgentWorkspaceRequest.appKey(String(command[range]))
        }
        return nil
    }

    /// 仅保留明确打开工作空间后让该 Agent 办事的复合目标；不从模糊后续文字生成任务正文。
    static func workspaceOpeningNeedsDispatch(_ text: String) -> Bool {
        guard workspaceProjectOpeningApp(text) != nil else { return false }
        return openingHasDelegatedWork(text, app: "(?:work\\s*(?:buddy|body)|z\\s*code)")
    }

    /// Codex 项目打开与后续派单是同一个用户目标；准确打开回执不能代替任务发送。
    static func codexOpeningNeedsDispatch(_ text: String) -> Bool {
        let command = text.components(separatedBy: CharacterSet(charactersIn: "：:\n。！？!?，,；;")).first ?? text
        let app = "(?:codex|chat\\s*gpt)"
        let patterns = [
            "(?:打开|进入|切换到)(?:一下)?\\s*" + app + "\\s*(?:的)?\\s*.{1,80}?(?:项目|工作空间|工作区)\\s*(?:里|中|下|内)?\\s*(?:吧|呀|啊|一下)?$",
            "\\bopen\\s+(?:the\\s+)?(?:.{1,80}?\\s+)?(?:project|workspace)\\s+(?:in|of)\\s+" + app + "\\s*$",
            "\\bopen\\s+" + app + "(?:['’]s)?\\s+(?:.{1,80}?\\s+)?(?:project|workspace)\\s*$"
        ]
        guard patterns.contains(where: { command.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) else { return false }
        return openingHasDelegatedWork(text, app: app)
    }

    private static func openingHasDelegatedWork(_ text: String, app: String) -> Bool {
        let clauses = text.components(separatedBy: CharacterSet(charactersIn: "，,；;：:\n。"))
        let patterns = [
            "^\\s*(?:然后|接着|并且|并|再)?\\s*(?:让|叫|要求|请|告诉)\\s*(?:它|他|她|" + app + ")\\s*\\S+",
            "^\\s*(?:然后|接着|并且|并|再)?\\s*(?:给(?:它|他|她)?\\s*)?(?:派|发送|提交)(?:一个|一条|一下|新的)?\\s*任务",
            "^\\s*(?:and\\s+)?(?:ask|tell|have|let)\\s+(?:it|" + app + ")\\s+\\S+",
        ]
        return clauses.dropFirst().contains { clause in
            patterns.contains { clause.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
        }
    }

    /// 只阻止明确在项目中执行的调用；不从问题正文猜项目名称。
    static func hasProjectConstraint(_ text: String) -> Bool {
        let target = text.components(separatedBy: CharacterSet(charactersIn: "：:\n")).first ?? text
        return target.range(of: "(?:在|给|到|进入|打开)[^\\n：:。！？!?]{1,80}?项目\\s*(?:里|中|下|内|新建|创建|派|发|问|做|分析|$)", options: .regularExpression) != nil
            || target.range(of: "\\bin\\s+.{1,80}?\\bproject\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }
}
