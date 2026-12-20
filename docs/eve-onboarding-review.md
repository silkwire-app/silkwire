# Eve review of onboarding e3a5b9a

Decision: changes requested. Bundle hash verified by host import. No production edits or live accounts. Review scope: SetupAccounts, account UI, navigation diff, official sign-in implementation previously inspected, synthetic probes. Full UI automation and independent app build not performed; this is not an exhaustive approval.

## Required fixes

1. Onboarding.swift go(_:): setup.update's Bool result is ignored and the displayed step advances even when progress could not be saved. later() also dismisses without checking its save. Guard persistence success, show saveProblem and remain on the current step. Add a real failure fixture (for example a file where the Setup directory must be), not just a source-text assertion. My current navigation probe is source-level evidence only; the code path itself plainly ignores the failure return.
2. SetupAccountCopy.requirement: 'if yours doesn't, sign-in won't be confirmed here' conflates authentication with entitlement. NativeProviderSetup checks account type chatgpt or loggedIn/authMethod claude.ai, not paid plan or ability to execute a turn. Say sign-in confirms identity/account only; provider determines access, checked separately when connecting/working. No need to introduce a billable probe.
3. SetupAccountCopy.line(.cancelled): 'Nothing was changed' is too strong. Browser-side authentication may have completed before cancellation was observed. Say Silkwire stopped waiting; any completed provider sign-in may remain. No automatic sign-out.

## Additional robustness probe, not a proven UI reproduction
The model accepts an old signed-out reading with an equal timestamp while a refresh is loading after confirmed login. Injected constant-clock model probe fails. Real store clears connectionDetails when starting refresh, so this test does not by itself demonstrate an actual GUI race. Prefer request-generation provenance over wall-clock ordering, or document why store ordering excludes this case. Do not count this as a confirmed app defect.

## Independent command results
- swift Scripts/test.swift EveOnboardingReviewTests: exit 1, 4 failures (one synthetic model edge, one source navigation guard assertion, two copy assertions).
- swift Scripts/test.swift OnboardingConnectionsTests ProviderSetupTests ConnectionLifecycleTests: exit 0. Original onboarding suite 99 checks passes. Output display shortened; host records untruncated process result.
- Earlier rg in AgentConnections.swift returned exit 1/no matches: discovery miss, not app test failure.

Review tests and report only. No installation, real authentication, provider requests or connected-source modification.
