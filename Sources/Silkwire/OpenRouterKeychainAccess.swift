/// An OpenRouter seat uses its UUID as the account and its bundle's service as the namespace.
struct OpenRouterKeychainAccess {
    let service: String
    let authorized: Bool

    init(bundleIdentifier: String?, preview: Bool) {
        if bundleIdentifier == "app.silkwire.native.preview" {
            service = "app.silkwire.preview.openrouter.v1"
            #if SILKWIRE_TEST_HARNESS
            authorized = false
            #else
            authorized = preview
            #endif
        } else {
            // Each edition reads and writes only its own items (Beta never sees Staging's keys).
            let edition = AppEdition.current ?? .staging
            service = edition.openRouterService
            #if SILKWIRE_STAGING && !SILKWIRE_TEST_HARNESS
            authorized = (bundleIdentifier == edition.bundleIdentifier && !AppEdition.currentIsUnknown)
                || (StagingInstaller.isUpdaterTestBuild && bundleIdentifier == edition.updaterTestIdentifier && RehearsalKeychain.available)
            #else
            authorized = false
            #endif
        }
    }
}
