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
        aiService: any AIServiceProtocol = MockAIService(),
        memoryService: MockMemoryService = MockMemoryService()
    ) -> TaskExecutionCoordinator {
        TaskExecutionCoordinator(
            taskQueue: PerServerTaskQueue(),
            stateStore: TaskStreamingStateStore(),
            lifecycleManager: TaskLifecycleManager(),
            messageRepository: ChatMessageRepository(store: store),
            contextFactory: TaskExecutionContextFactory(
                sshManager: sshManager,
                toolRegistry: MockToolRegistry(),
                memoryContextProvider: memoryService,
                memoryService: nil,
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
        speechCoordinator: SpeechInputCoordinator? = nil
    ) -> ChatViewModel {
        let sshManager = SSHSessionManager()
        sshManager.store = store

        let aiService = MockAIService()
        let toolRegistry = MockToolRegistry()
        let keychainService = MockKeychainService()
        let memoryService = MockMemoryService()

        let coordinator = makeCoordinator(
            store: store,
            sshManager: sshManager,
            aiService: aiService,
            memoryService: memoryService
        )
        let entryStore = MockMemoryEntryStore()
        let retainService = RetainService(
            aiService: aiService,
            memoryWriter: memoryService,
            entryStore: entryStore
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
            memoryReader: memoryService,
            retainService: retainService,
            speechCoordinator: resolvedSpeechCoordinator,
            approvalPolicyStore: ApprovalPolicyStore(store: store)
        )
    }
}
