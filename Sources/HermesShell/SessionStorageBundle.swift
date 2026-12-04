import Foundation

struct SessionStorageBundle {
    let draftStore: ChatDraftStore

    init(instanceID: String, accountScope: String, sessionID: String,
         legacyBaseURL: String? = nil, defaults: UserDefaults = .standard,
         rootDirectory: URL = LocalDataFileStore.defaultRoot) {
        let fileStore = LocalDataFileStore(instanceID: instanceID, accountScope: accountScope,
                                           sessionID: sessionID, rootDirectory: rootDirectory)
        self.draftStore = ChatDraftStore(
            instanceID: instanceID, accountScope: accountScope, sessionID: sessionID,
            legacyBaseURL: legacyBaseURL, defaults: defaults, fileStore: fileStore)
    }
}
