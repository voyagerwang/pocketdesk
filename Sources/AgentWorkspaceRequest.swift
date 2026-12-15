/**
 * [INPUT]: WorkBuddy/ZCode 专属动作 JSON 与当前项目菜单候选。
 * [OUTPUT]: 固定本地工作空间 list/new/open/send 协议与归一化准确名称匹配；区分明确交给 WorkBuddy 的普通任务与工作空间操作，选中证据兼容控件名称/值。
 * [POS]: 原生项目适配的纯策略，不读桌面或执行输入。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation

struct AgentWorkspaceRequest: Codable {
    enum Action: String, Codable, CaseIterable {
        case listProjects = "list_projects", newTask = "new_task", openProject = "open_project", sendTask = "send_task"
    }
    let app: String
    let action: Action
    var project: String?
    var text: String?
    var appKey: String { Self.appKey(app)! }
    static func appKey(_ value: String) -> String? {
        let key = value.lowercased().filter { !$0.isWhitespace && $0 != "-" }
        if key == "workbuddy" || key == "workbody" { return "workbuddy" }
        return key == "zcode" ? key : nil
    }
    static func isUnscopedWorkBuddyDelegation(_ input: String) -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.range(of: #"^(?:请你?|帮我|你)?\s*(?:让|叫|交给)\s*work\s*(?:buddy|body)(?![a-z])\s*\S"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
            && text.range(of: #"项目|工作空间|工作区|分组|\bproject\b|\bworkspace\b"#,
                          options: [.regularExpression, .caseInsensitive]) == nil
    }
    static func parse(_ text: String) -> Self? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["app", "action", "project", "text"]),
              let request = try? JSONDecoder().decode(Self.self, from: data), appKey(request.app) != nil,
              request.project == nil || (!request.project!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && request.project!.count <= 500),
              request.action == .openProject ? request.project != nil : true,
              request.action != .listProjects || request.project == nil,
              request.action == .sendTask
                ? (request.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && (request.text?.utf16.count ?? 0) <= 8000)
                : request.text == nil else { return nil }
        return request
    }
    static let tool: [String: Any] = ["type": "function", "function": [
        "name": "agent_workspace",
        "description": "WorkBuddy（Workbody）和 ZCode 的本地工作空间/新任务动作。仅用户要查工作空间或明确要求在某个工作空间执行而名称待核实时用 list_projects。普通任务直接用 dispatch_to_app，默认新建，无需先查询项目。new_task 只打开空白新任务页；open_project 选中已有本地工作空间并聚焦；send_task 在指定工作空间新建并发送正文。项目按原生菜单准确名称选择，多候选等用户选。不会创建目录、改模型、权限或分支，也不会覆盖旧草稿。",
        "parameters": ["type": "object", "properties": [
            "app": ["type": "string", "enum": ["WorkBuddy", "Workbody", "ZCode", "Z code"]],
            "action": ["type": "string", "enum": Action.allCases.map(\.rawValue)],
            "project": ["type": "string", "description": "原生选择器中的已有项目/工作空间准确名称"],
            "text": ["type": "string", "description": "仅 send_task 使用，保留用户正文和约束"]
        ], "required": ["app", "action"], "additionalProperties": false]
    ]]
}

enum AgentWorkspacePolicy {
    static let excluded: Set<String> = ["打开文件夹", "打开本地文件夹", "新建工作空间", "远程连接", "不在项目中工作", "不使用工作空间", "Open folder", "Open local folder", "New workspace", "Remote connection", "No project"]
    static func key(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    static func isProject(_ label: String) -> Bool {
        !key(label).isEmpty && !excluded.contains { key($0) == key(label) }
    }
    static func matches(_ query: String, labels: [String]) -> [Int] {
        let query = key(query)
        return labels.indices.filter { isProject(labels[$0]) && key(labels[$0]) == query }
    }
    static func selectedProject(_ project: String, names: [String], value: String?) -> Bool {
        isProject(project) && (names + [value].compactMap { $0 }).contains { key($0) == key(project) }
    }
    static func uniqueSelected(_ project: String, labels: [String], values: [String?]) -> Bool {
        let indices = matches(project, labels: labels)
        return indices.count == 1 && values.indices.contains(indices[0]) && ["1", "true"].contains(values[indices[0]] ?? "")
    }
}
