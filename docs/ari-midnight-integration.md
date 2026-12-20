# Ari on Midnight — native sidebar port

Prepared by Codex for independent review and the next combined test build. Base: fe030644a9be58d9deff335049fb248077dd7ba9. This private candidate is not installed and does not include the later room slices or follow-ups.

## Source of truth

Jason identified `/Users/fixture/Projects/silkwire/silkwire-brand-kit/Ari on Midnight`.

The broker supplied these complete design documents:
- `README.md`, SHA-256 8a4c80202460ff9499a4f017b76171b99ab81f9aa0420c5899edf73ca5576186.
- `ari-midnight-finish.md`, SHA-256 e064f7a98f455ec6e56e75613c70dc59b865c2a064eaaf0aaa53090a9654e961.

The port follows the supplied numeric finish specification, not a replacement image or a newly invented design.

## Changes

- Both AriOnWire (the actual sidebar used by SilkwireApp) and AriWalkingMark resolve dark mode to the new Midnight finish through one shared helper. Light mode remains graphite without violet.
- Midnight has the specified bright body cap, black core and violet underside, opaque legs, quieter strand and wordmark, faint light rim and revised specular highlight.
- Every posed tapered segment receives a perpendicular lighting gradient facing the supplied (-0.28, -1) light. Existing joint discs receive a radial sphere overlay. These are additional fills only; no extra clips, masks, timers or geometry.
- All other finish branches remain available. Parchment, walking geometry, cadence, random rests, hover, moonwalk behavior and app/system Reduce Motion logic are unchanged.
- ThemePalette and WorkspaceChrome need no edits: the live AriOnWire Canvas already owns its paint and uses the layout's strand/word colors rather than ThemePalette.brandMark.
- No room, storage, provider, account, permission or app-entry code was changed.

## Recorded verification before final checkpoint

The canonical native harness compiled the full test core. AriMidnightTests passed all 31 checks, covering finish selection and exact paint tables, opacity, layout, geometry equality across 120 walking/skitter poses, per-frame segment/joint lighting, degenerate inputs, Reduce Motion and six native frozen Canvas renders at 1x/2x. AriGreyFinishTests and AriStrollTests also passed.

AriWalkTests failed its existing source-string assertion expecting the superseded AriWalkingMark sidebar call. The unchanged fe03064 baseline reproduces the identical exit 133 failure; the app already calls AriOnWire. The original test is preserved, not weakened. Logs: output/ari-first-suites.log and output/ari-walk-baseline.log.

An independent frozen-render probe compared all five legacy finishes, resting and walking at 1x/2x: all 20 nonblank pixel hashes were byte-identical between fe03064 and this candidate. The initial standalone compile failed because nested compiler-plugin sandboxing was unsupported; using the same sandbox-aware compiler option as the repository harness succeeded. Logs and hash manifests are in output/ari-probe-*.log and output/ari-pixels-*.json.

Six PNG captures in output/ari-midnight were additionally checked for nonblank decompressed pixel streams. They are frozen production-renderer artwork previews, not screenshots of a running app. The broker refused preview access to output/ari-midnight/preview.html, so no visual inspection is claimed.

## Final checks and limits

The host receipt records the final checkpoint revision, exact commands, exits, build outcome and any failures. Subsequent final checks use the repository's Scripts/test.swift and Scripts/build.swift --verification. Do not infer a passing final build from this document alone.

Independent review, visual comparison on a real Mac display, and inclusion in Claude's combined build remain pending. Nothing was installed, merged, published or connected to live accounts.
