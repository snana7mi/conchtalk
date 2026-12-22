/// 文件说明：ProviderProfiles，不同服务商对历史消息的特殊要求。
import Foundation

nonisolated extension MessageBuilderOptions {
    /// 按端点和模型名推断。推断错了也没关系，被拒绝时 `AIRequest` 会换一种写法。
    init(config: AIRequestConfig) {
        self.init()
        // DeepSeek 开启思考时，历史里每条带工具调用的消息都要有 reasoning_content，空的也行；其他服务商有的会因为它报错
        includeReasoningOnToolCallMessages = (config.endpoint + " " + config.modelName).lowercased().contains("deepseek")
        replaySource = config.replaySource
        keepsProviderCallIDs = config.format == .openAI
    }
}
