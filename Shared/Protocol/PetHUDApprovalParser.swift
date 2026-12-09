import Foundation
import LurosCore
import LurosProtocol

/// Parses an `approvalRequested` event payload into a `PetHUDPendingApproval`
/// shared by both `lurosd-session` (`PetHUDStateTracker`) and foreground `Luros`
/// (`PetHUDRuntimeBridge`).
enum PetHUDApprovalParser {
    static func parse(from payload: JSONValue?) -> PetHUDPendingApproval {
        let id = payload?["approvalID"]?.stringValue ?? UUID().uuidString
        let rawTool = payload?["tool"]?.stringValue ?? ""
        let tool = AgentToolName.canonical(rawTool)?.rawValue ?? rawTool
        let allowsSessionScope = payload?["allowsSessionScope"]?.boolValue ?? false
        let requiresRoot = payload?["detail"]?[RunCodeApproval.rootCommandDetail] != nil

        if let detailVal = payload?["detail"]?[AgentQuestionRules.detailKey],
           let question = try? detailVal.decode(AgentQuestion.self),
           !question.options.isEmpty
        {
            return PetHUDPendingApproval(
                id: id,
                tool: tool,
                title: "Question",
                detail: question.question,
                allowsSessionScope: false,
                requiresRoot: false,
                questionText: question.question,
                questionOptions: question.options.map {
                    PetHUDQuestionOption(label: $0.label, detail: $0.detail)
                },
                questionMultiple: question.multiple
            )
        }

        let title = resolvedTitle(payload: payload, tool: tool, requiresRoot: requiresRoot)
        let detail = resolvedDetail(payload: payload, tool: tool)

        return PetHUDPendingApproval(
            id: id,
            tool: tool,
            title: title,
            detail: detail,
            allowsSessionScope: allowsSessionScope,
            requiresRoot: requiresRoot,
            questionText: nil,
            questionOptions: [],
            questionMultiple: false
        )
    }

    private static func resolvedTitle(payload: JSONValue?, tool: String, requiresRoot: Bool) -> String {
        if requiresRoot {
            return "Root Approval"
        }
        if payload?["detail"]?["forcePush"] != nil {
            return "Force-push to remote"
        }
        if let modeVal = payload?["detail"]?[AgentRunModeRules.detailKey],
           let req = try? modeVal.decode(AgentRunModeRequest.self)
        {
            return req.mode == .build ? "Switch to build mode" : "Switch to plan mode"
        }
        if let explicit = payload?["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty
        {
            return explicit
        }
        return tool.isEmpty ? "Approval Required" : tool
    }

    private static func resolvedDetail(payload: JSONValue?, tool: String) -> String {
        let rootCmd = extractCommand(from: payload?["detail"]?[RunCodeApproval.rootCommandDetail])
        let cmd = extractCommand(from: payload?["detail"]?["command"])
        let reason = payload?["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modeReason: String? = {
            guard let modeVal = payload?["detail"]?[AgentRunModeRules.detailKey],
                  let req = try? modeVal.decode(AgentRunModeRequest.self)
            else { return nil }
            let text = req.reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }()

        var argSummary = ""
        if let rawArgs = payload?["arguments"]?.stringValue,
           let data = rawArgs.data(using: .utf8),
           let parsed = try? JSONCoding.decode(JSONValue.self, from: data)
        {
            if let argCmd = extractCommand(from: parsed["command"] ?? parsed["argv"] ?? parsed["script"]),
               !argCmd.isEmpty
            {
                argSummary = argCmd
            } else if let path = parsed["path"]?.stringValue, !path.isEmpty {
                argSummary = (path as NSString).lastPathComponent
            } else if let r = parsed["reason"]?.stringValue, !r.isEmpty {
                argSummary = r
            }
        }

        let candidate = [rootCmd, cmd, modeReason, reason.isEmpty ? nil : reason, argSummary.isEmpty ? nil : argSummary]
            .compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let chosen = candidate ?? (tool.isEmpty ? "Waiting for approval" : tool)
        return compact(chosen, maxChars: 220)
    }

    private static func extractCommand(from value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let s = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        if case let .array(items) = value {
            let joined = items.compactMap(\.stringValue).joined(separator: " ")
            if !joined.isEmpty { return joined }
        }
        if case let .object(dict) = value {
            if let s = dict["command"]?.stringValue, !s.isEmpty { return s }
            if case let .array(argv)? = dict["argv"] {
                let joined = argv.compactMap(\.stringValue).joined(separator: " ")
                if !joined.isEmpty { return joined }
            }
        }
        return nil
    }

    private static func compact(_ raw: String, maxChars: Int) -> String {
        let squashed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard squashed.count > maxChars else { return squashed }
        return String(squashed.prefix(maxChars - 1)) + "…"
    }
}
