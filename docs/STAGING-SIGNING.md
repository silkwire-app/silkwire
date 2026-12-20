# Staging signing: keep Screen Recording and Accessibility across updates

## Why permissions are lost

Every Staging build is signed ad-hoc (`codesign --sign -`). An ad-hoc signature has no signer,
so its designated requirement is only that build's own code hash:

    # designated => cdhash H"…"

When Jason grants Screen Recording or Accessibility, macOS saves the app's designated requirement
with the grant. The next build has a different code hash, so it does not meet the saved
requirement and the grant no longer applies to it. This holds even for two builds of the same
source, because each build's Info.plist carries its own build time and that file is sealed into
the signature.

## The fix: Jason's Developer ID Application certificate

Signed with Developer ID, every build carries the same requirement. It is the form Apple itself
gives Developer ID apps:

    designated => identifier "app.silkwire.staging"
                  and anchor apple generic                                  (the chain ends at Apple's root)
                  and certificate 1[field.1.2.840.113635.100.6.2.6]         (issued by Apple's Developer ID CA)
                  and certificate leaf[field.1.2.840.113635.100.6.1.13]     (a Developer ID Application certificate)
                  and certificate leaf[subject.OU] = "<Jason's Team ID>"    (issued to Jason's team)

The helper (`Contents/Helpers/silkwire-staging-installer`) carries the same requirement with its own
identifier.

**The requirement names no certificate.** When Apple renews or reissues Jason's certificate, the
new one has a new hash but the same team, so the next build still meets the saved requirement and
the grants stay. This matters because a Developer ID certificate from Apple's current (G2)
authority is valid for one year and must be renewed every year.

The requirement refuses, among others:

- an ad-hoc build (no Apple chain, no Team ID);
- an app with the right bundle ID signed by another team;
- an app from Jason's own team with a different bundle ID;
- a self-signed, Apple Development or Mac App Store signature, which lacks the Developer ID
  certificate fields. This follows from the requirement and isn't tested here.

The bundle ID (`app.silkwire.staging`) and install path (`/Applications/Silkwire Staging.app`)
already stay the same, and Staging has no entitlements. Only the signer was missing.

Self-signed certificates are no longer supported. They would need a second requirement form,
pinned to one certificate's hash, which breaks on every new certificate.

## Jason's one-time steps

Agents never create, import, read or export certificates or Keychain items, so these steps are
Jason's.

### 1. Create the certificate (Account Holder only)

Apple lets only the Account Holder of the developer account create a Developer ID Application
certificate. Use either route:

- **Xcode:** Xcode › Settings › Accounts, select the team, then Manage Certificates… › + ›
  Developer ID Application. Xcode makes the private key in the login keychain and installs the
  certificate.
- **Web:**
  1. In Keychain Access, choose Certificate Assistant › Request a Certificate From a Certificate
     Authority…, and save the request to disk.
  2. On developer.apple.com, go to Certificates, Identifiers & Profiles › Certificates › + ›
     Developer ID › Developer ID Application.
  3. If asked for an intermediary, choose **G2 Sub-CA**. Apple's original Developer ID authority
     expires on February 1, 2027.
  4. Upload the request, download the certificate, and double-click it to install it.

**Limit:** an account can hold at most five Developer ID Application certificates at a time.
Don't create spares. A certificate you don't need still takes a slot, and Apple's pages don't say
that revoking one frees a slot.

**Never revoke a certificate a build is signed with.** Apple says a Developer ID app signed with
a revoked certificate can no longer be installed, and won't launch if it is already installed.
That includes the installed Staging app.

### 2. Back up its private key

Apple keeps the certificate but never the private key. If the Mac or the login keychain is lost,
the key is gone, and the only fix is a new certificate, which takes another of the five slots.
(Thanks to the Team ID requirement, a new certificate still won't cost a re-grant.)

1. In Keychain Access › login › My Certificates, find
   "Developer ID Application: <Name> (<TEAMID>)". It has a disclosure arrow; the key is inside.
2. Right-click the certificate › Export…, and save it as a .p12 with a strong password.
3. Keep the .p12 and its password offline or in a password manager. Never put either in a
   repository, a handoff or a Silkwire room.

### 3. Find the name and the Team ID

    security find-identity -v -p codesigning

This prints a line like `1) <SHA-1> "Developer ID Application: <Name> (<TEAMID>)"`. Builds need:

- the quoted name, or the SHA-1, to choose the certificate;
- the Team ID (the 10 characters in the parentheses) for the requirement.

None of these are secret. The Team ID is also under Membership details on developer.apple.com.

### 4. Sign the first build, and choose "Always Allow"

Build and sign in one step:

    swift Scripts/build.swift --staging \
      --sign-identity="Developer ID Application: <Name> (<TEAMID>)" --sign-team-id=<TEAMID>

The first time, macOS asks whether `codesign` may use the private key. Enter the login password
and choose **Always Allow**. "Allow" works too, but it asks again on every build.

### 5. Re-grant Screen Recording and Accessibility one last time

Install that first signed build, then grant Screen Recording and Accessibility again in System
Settings › Privacy & Security. The old grants are tied to the last ad-hoc build's code hash. If
an old Silkwire Staging entry is still listed, remove it with "–", then add the app again. From
then on, signed updates, including ones signed with a renewed certificate, keep the grants.

## Signing a Staging build

Signing runs only outside a sandbox, in Jason's session, because it needs his login keychain.

    swift Scripts/build.swift --staging --sign-identity=<name or SHA-1> --sign-team-id=<TEAMID>

Or sign a Staging build that was already built and tested. This changes only its signatures:

    swift Scripts/sign-staging.swift --identity=<name or SHA-1> --team-id=<TEAMID> --plan  "output/staging/Silkwire Staging.app"   # prints the commands; signs nothing
    swift Scripts/sign-staging.swift --identity=<name or SHA-1> --team-id=<TEAMID>         "output/staging/Silkwire Staging.app"   # signs, then checks
    swift Scripts/sign-staging.swift                            --team-id=<TEAMID> --check "/Applications/Silkwire Staging.app"     # read-only check

`--identity` takes only a Developer ID Application certificate: its full name, whose Team ID must
match `--team-id`, or its SHA-1. Ad-hoc (`-`), self-signed, Apple Development and Developer ID
Installer names are refused before anything runs. A SHA-1 could point at another kind of
certificate, so the check after signing refuses anything but Developer ID Application for that team.

After a renewal, the old and new certificates have the same name. If both are still in the
keychain, codesign refuses the name as ambiguous. Either pass the new certificate's SHA-1, or
remove the expired one.

How signing works:

- The helper is signed first, then the app.
- Both are signed with `--timestamp=none`, so no network is used.
- Signing checks every file before and after. An executable must be the same once its signature
  is removed, and every other file except `_CodeSignature` must match byte for byte.
- It then checks each piece:
  - it carries exactly the requirement above, compared in codesign's own form via `csreq`;
  - it is not ad-hoc;
  - its TeamIdentifier and signing authority are Developer ID Application for that team;
  - it really meets the requirement (`codesign --verify -R`). An ad-hoc binary can carry the
    right requirement text without meeting it, so the text alone isn't trusted.

Sign before the promotion record is written. The dock record's bundle tree SHA-256 must be taken
from the signed app, because signing changes the bundle.

Without `--sign-identity`, `build.swift` signs ad-hoc exactly as before. Builds that agents use for
tests stay ad-hoc and never touch the Keychain.

## Not in this change: public release

Staging is signed for Jason's own Mac only. A build for other people also needs:

- the hardened runtime;
- a secure timestamp (`--timestamp`, which contacts Apple's timestamp server);
- notarization and stapling.

That is public-release work, not part of this change. (An earlier, unmerged branch,
`claude-code/dev-signing` at 3fc4fce, drafted it in `docs/SIGNING.md`.) None of it is needed for the
grants to survive.

## Not yet proven

The fix is proven only by the real test:

1. Install a signed build and grant both permissions.
2. Update to the next signed build.
3. Check that Screen Recording and Accessibility are still granted, with no re-grant.

The test needs Jason's certificate, so it hasn't run. Also unverified:

- **Renewal:** a build signed with a renewed certificate. The requirement has no hash in it, and
  real Developer ID apps from other teams meet it, but no second certificate of Jason's was used.
- **Expiry:** what macOS does with an installed build whose certificate has expired, signed
  without a secure timestamp. Apple says distributed apps keep running after expiry. Whether
  macOS still matches that build to the saved grants is untested. The next update, signed with
  the renewed certificate, matches again either way.
