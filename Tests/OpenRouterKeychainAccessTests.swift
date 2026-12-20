// Can also compile directly with OpenRouterKeychainAccess.swift under each release/test flag combination.
@main struct OpenRouterKeychainAccessTests {
    static func main() {
        #if SILKWIRE_TEST_HARNESS
        let previewAllowed = false
        #else
        let previewAllowed = true
        #endif
        #if SILKWIRE_STAGING && !SILKWIRE_TEST_HARNESS
        let stagingAllowed = true
        #else
        let stagingAllowed = false
        #endif

        for preview in [false, true] {
            let previewAccess = OpenRouterKeychainAccess(bundleIdentifier: "app.silkwire.native.preview", preview: preview)
            precondition(previewAccess.service == "app.silkwire.preview.openrouter.v1")
            precondition(previewAccess.authorized == (preview && previewAllowed))
            let stagingAccess = OpenRouterKeychainAccess(bundleIdentifier: "app.silkwire.staging", preview: preview)
            precondition(stagingAccess.service == "app.silkwire.openrouter.staging.v1")
            precondition(stagingAccess.authorized == stagingAllowed)
            for id in [nil, "", "app.silkwire.native", "app.silkwire.native.contextaccess.preview",
                       "app.silkwire.native.preview.other", "app.silkwire.staging.other"] as [String?] {
                precondition(!OpenRouterKeychainAccess(bundleIdentifier: id, preview: preview).authorized)
            }
        }
        print("PASS OpenRouter authorization, edition services and refusal of other bundle identities")
    }
}
