/// 文件说明：PCCTranscriptMapperTests，验证 OpenAI 消息 → Transcript、工具 schema 转换与 PCC 错误映射。
import Testing
@testable import ConchTalk
import Foundation
import FoundationModels

@Suite("PCC mapping")
struct PCCTranscriptMapperTests {

    @Test("历史消息映射：用户、助手文本、工具调用与工具输出")
    func mapsHistory() throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let messages: [[String: Any]] = [
            ["role": "system", "content": "ignored here"],
            ["role": "user", "content": "check disk"],
            [
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [[
                    "id": "call_1",
                    "type": "function",
                    "function": ["name": "execute_ssh_command", "arguments": #"{"command":"df -h","explanation":"Check disk"}"#],
                ]],
            ],
            ["role": "tool", "tool_call_id": "call_1", "content": "/dev/sda1 50%"],
            ["role": "assistant", "content": "Disk is half full."],
        ]
        let entries = PCCTranscriptMapper.historyEntries(from: messages)
        #expect(entries.count == 4)

        guard case .prompt(let prompt) = entries[0], case .text(let promptText) = prompt.segments.first else {
            Issue.record("first entry should be a prompt"); return
        }
        #expect(promptText.content == "check disk")

        let calls = PCCTranscriptMapper.toolCalls(in: entries)
        #expect(calls.map(\.id) == ["call_1"])
        #expect(calls.first?.toolName == "execute_ssh_command")
        #expect(try calls.first?.arguments.value(String.self, forProperty: "command") == "df -h")

        guard case .toolOutput(let output) = entries[2] else { Issue.record("expected tool output"); return }
        #expect(output.id == "call_1")
        #expect(output.toolName == "execute_ssh_command")
        #expect(text(of: output.segments) == "/dev/sda1 50%")

        guard case .response(let response) = entries[3] else { Issue.record("expected response"); return }
        #expect(text(of: response.segments) == "Disk is half full.")
    }

    @available(iOS 27.0, macOS 27.0, *)
    private func text(of segments: [Transcript.Segment]) -> String {
        segments.map { if case .text(let text) = $0 { text.content } else { "?" } }.joined()
    }

    /// 工具参数交给模型时的样子。
    @available(iOS 27.0, macOS 27.0, *)
    private func declaredParameters(of tool: PCCToolProxy) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(tool.parameters)) as? [String: Any])
    }

    @Test("模型工具调用转换为应用 ToolCall，保留参数与说明，ID 改用各家都接受的写法")
    func convertsToolCalls() throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let arguments = try GeneratedContent(json: #"{"command":"uptime","explanation":"Check load"}"#)
        let original = Transcript.ToolCall(id: UUID().uuidString, toolName: "execute_ssh_command", arguments: arguments)
        let calls = PCCTranscriptMapper.toolCalls(from: [original, original], responseID: "r1")
        #expect(Set(calls.map(\.id)).count == 2)
        #expect(calls.allSatisfy { $0.id.wholeMatch(of: /[A-Za-z0-9]{9}/) != nil })
        let call = try #require(calls.first)
        #expect(call.explanation == "Check load")
        #expect(call.responseID == "r1")
        #expect(try call.decodedArguments()["command"] as? String == "uptime")
    }

    @Test("工具 JSON Schema 可转换为 GenerationSchema")
    func convertsSchemas() throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let definitions: [[String: Any]] = [[
            "type": "function",
            "function": [
                "name": "execute_ssh_command",
                "description": "Run a command",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": ["type": "string", "description": "Shell command"],
                        "timeout": ["type": "integer"],
                        "mode": ["type": "string", "enum": ["read", "write"]],
                        "paths": ["type": "array", "items": ["type": "string"]],
                        "nested": ["type": "object", "properties": ["flag": ["type": ["boolean", "null"]]]],
                    ],
                    "required": ["command"],
                ] as [String: Any],
            ] as [String: Any],
        ]]
        let proxies = PCCToolProxy.proxies(fromOpenAIDefinitions: definitions)
        #expect(proxies.map(\.name) == ["execute_ssh_command"])
        let schema = try declaredParameters(of: proxies[0])
        #expect(schema["required"] as? [String] == ["command"])
        let properties = try #require(schema["properties"] as? [String: [String: Any]])
        #expect(properties.keys.sorted() == ["command", "mode", "nested", "paths", "timeout"])
        #expect(properties.compactMapValues { $0["type"] as? String } == ["command": "string", "mode": "string", "paths": "array", "timeout": "integer"])
        #expect(properties["command"]?["description"] as? String == "Shell command")
        #expect(properties["mode"]?["enum"] as? [String] == ["read", "write"])
        #expect(PCCSchemaConverter.primaryType(of: ["type": ["null", "number"]]) == "number")
    }

    @Test("应用的每个工具都能声明给 PCC")
    @MainActor
    func declaresEveryTool() throws {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let memoryService = MemoryService(store: try ChatViewModelTestSupport.makeInMemoryStore(), aiService: MockAIService())
        let tools = ToolRegistryFactory.makeBaseTools(
            skillRegistry: SkillRegistry(preloaded: []),
            keychainService: MockKeychainService()
        ) + [MemoryWriteTool(serverID: UUID(), memoryService: memoryService)]
        let definitions: [[String: Any]] = tools.map { tool in
            let function: [String: Any] = ["name": tool.name, "description": tool.description, "parameters": tool.parametersSchema]
            return ["type": "function", "function": function]
        }
        let proxies = PCCToolProxy.proxies(fromOpenAIDefinitions: definitions)
        #expect(proxies.map(\.name) == tools.map(\.name))
        for (tool, proxy) in zip(tools, proxies) {
            let declared = try declaredParameters(of: proxy)
            #expect(parameterNames(in: declared) == parameterNames(in: tool.parametersSchema), "\(tool.name)")
        }
    }

    /// 参数名，必填的后面加 `*`。
    private func parameterNames(in schema: [String: Any]) -> [String] {
        let required = schema["required"] as? [String] ?? []
        return (schema["properties"] as? [String: Any] ?? [:]).keys.map { required.contains($0) ? "\($0)*" : $0 }.sorted()
    }

    @Test("上下文超限交给上层压缩后重试；PCC 自身的故障交给路由；其他错误原样交出")
    func reportsErrors() {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let overflow = LanguageModelError.contextSizeExceeded(.init(contextSize: 32_768, tokenCount: 40_000, debugDescription: "too long"))
        #expect((PCCAIService.reported(overflow) as? AIServiceError)?.isContextOverflow == true)
        let network = PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "net"))
        #expect((PCCAIService.reported(network) as? PCCServiceError)?.failure == .networkFailure)
        let refusal = LanguageModelError.refusal(.init(explanation: "no", debugDescription: "no"))
        #expect(PCCAIService.reported(refusal) is LanguageModelError)
        // 历史里有模型不支持的内容
        let unsupported = LanguageModelError.unsupportedTranscriptContent(.init(
            unsupportedContent: [.prompt(.init(segments: [.text(.init(content: "hi"))]))], debugDescription: "bad prompt"
        ))
        #expect(PCCAIService.reported(unsupported) is LanguageModelError)
        // 内容被拒绝，但没有公开的类型：提示词格式不对、疑似提示注入、工具、文档、输出结构
        for code in [4_060_000, 4_100_000, 6_010_000, 7_010_000, 11_010_000] {
            let rejected = untypedModelError(cause: "com.apple.GenerativeFunctionsFoundation.GenerativeError", code)
            #expect(!(PCCAIService.reported(rejected) is PCCServiceError), "\(code)")
        }
    }

    @Test("PCC 错误映射与推理级别映射")
    func mapsErrorsAndReasoning() {
        guard #available(iOS 27.0, macOS 27.0, *) else { return }
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        let quota = PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(resetDate: reset, debugDescription: "quota"))
        #expect(PCCAIService.failure(from: quota) == .quotaLimitReached(resetDate: reset))
        let network = PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "net"))
        #expect(PCCAIService.failure(from: network) == .networkFailure)
        #expect(PCCAIService.failure(from: AIServiceError.invalidResponse) == nil)
        #expect(PCCAIService.failure(for: .deviceNotEligible) == .deviceNotEligible)

        #expect(PCCAIService.reasoningLevel(for: .modelDefault) == nil)
        #expect(PCCAIService.reasoningLevel(for: .high) == .deep)
    }

    @Test("流式快照差分")
    func streamDiff() {
        #expect(PCCStreamDiff.delta(previous: "", current: "Hel") == "Hel")
        #expect(PCCStreamDiff.delta(previous: "Hel", current: "Hello") == "lo")
        #expect(PCCStreamDiff.delta(previous: "Hello", current: "Hello") == nil)
        #expect(PCCStreamDiff.delta(previous: "Hello", current: "Help") == nil)
        // 快照停在一个表情中间
        #expect(PCCStreamDiff.delta(previous: "\u{26A0}", current: "\u{26A0}\u{FE0F} rm") == "\u{FE0F} rm")
        #expect(PCCStreamDiff.delta(previous: "磁盘 \u{1F1EF}", current: "磁盘 \u{1F1EF}\u{1F1F5} 已满") == "\u{1F1F5} 已满")
    }
}
