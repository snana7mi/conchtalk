/// 文件说明：ChatViewModelTestSupport，集中提供 ChatViewModel 测试所需的 in-memory store 与依赖构造。
import Testing
@testable import ConchTalk
import Foundation
import SwiftData

@MainActor
enum ChatViewModelTestSupport {
    static func makeInMemoryStore() throws -> SwiftDataStore {
        let schema = Schema([
            ServerModel.self,
            MessageModel.self,
            ServerGroupModel.self,
            SSHKeyModel.self,
            MemoryModel.self,
            MemoryEntryModel.self,
            SystemProfileModel.self,
        ])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return SwiftDataStore(modelContainer: container)
    }

    static func makeCoordinator(
        store: SwiftDataStore,
        sshManager: SSHSessionManager,
        toolRegistry: ToolRegistryProtocol = MockToolRegistry(),
        aiService: any AIServiceProtocol = MockAIService(),
        memoryService: MemoryService? = nil
    ) -> TaskExecutionCoordinator {
        TaskExecutionCoordinator(
            taskQueue: PerServerTaskQueue(),
            stateStore: TaskStreamingStateStore(),
            lifecycleManager: TaskLifecycleManager(),
            messageRepository: ChatMessageRepository(store: store),
            contextFactory: TaskExecutionContextFactory(
                sshManager: sshManager,
                toolRegistry: toolRegistry,
                memoryService: memoryService,
                store: store
            ),
            aiService: aiService,
            keepAlive: BackgroundKeepAlive(),
            notificationService: NotificationService(),
            subagentRegistry: SubagentRegistry(preloaded: [])
        )
    }

    static func makeViewModel(
        server: Server,
        store: SwiftDataStore,
        speechCoordinator: SpeechInputCoordinator? = nil,
        aiService: MockAIService = MockAIService()
    ) -> ChatViewModel {
        let sshManager = SSHSessionManager()
        sshManager.store = store

        let toolRegistry = MockToolRegistry()
        let keychainService = MockKeychainService()

        let coordinator = makeCoordinator(
            store: store,
            sshManager: sshManager,
            aiService: aiService
        )

        let resolvedSpeechCoordinator = speechCoordinator ?? SpeechInputCoordinator(speechRecognitionService: SpeechRecognitionService(permissionManager: AudioPermissionManager()))

        return ChatViewModel(
            server: server,
            store: store,
            sshManager: sshManager,
            aiService: aiService,
            toolRegistry: toolRegistry,
            keychainService: keychainService,
            taskCoordinator: coordinator,
            memoryService: MemoryService(store: store, aiService: aiService),
            speechCoordinator: resolvedSpeechCoordinator,
            approvalPolicyStore: ApprovalPolicyStore(store: store)
        )
    }
}
