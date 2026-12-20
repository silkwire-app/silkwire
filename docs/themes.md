# Silkwire themes

The Mac app draws its own interface with SwiftUI and AppKit. Use a shared color role wherever you would use a CSS custom property on the web. Pages opened in Ariadne own their own styles.

## Where to change a color

- `ThemePalette.swift` defines sRGB values. A palette owns the canvas, sidebar, panels, message fills, ink, accent and teammate colors. `DarkRoles` holds the additional dark surfaces, controls and terminal styling.
- In dark themes, `jasonBubble` sets the message fill for both sides. `dark.controlCard` independently sets the card color in Settings, Workbench and setup.
- `WorkspaceChrome.swift` exposes shared colors through `SilkwireTheme`. Use those in views, for example `.foregroundStyle(SilkwireTheme.bodyInk)`.
- Settings, Workbench and setup can bind the same role while keeping their own Parchment value. For example, `@ThemeColor(\.dark.field, light: 0xffffff) static var field` selects the active dark field color or a white light field.
- Use `ThemePalette.adaptive` for AppKit. Capture the current dark choice when constructing a representable and update its native colors when that choice changes. A switch from Midnight to Phosphor leaves the macOS appearance at Dark Aqua, so an appearance notification alone misses the switch.

SwiftUI tracks the selected theme when the view reads a `@ThemeColor` property. Avoid storing the resulting color in a static constant. Keep the view identity stable so the composer, undo history and open panels survive a switch.

## Adding a dark theme

1. Add a palette and supply its dark roles. Check ordinary text, focus, selected rows and both foregrounds and backgrounds of buttons. Keep identity colors distinguishable, status indicators meaningful and Staging clearly marked.
2. Give the theme a stable `ThemeChoice` raw value, picker title, palette and `.darkAqua` appearance. The picker and color selectors enumerate the choices. Update Appearance search terms and help in `MemorySettings.swift`.
3. Extend `ThemePaletteTests` and `AppearanceFollowTests`. Check switches between dark themes with a draft open, as well as light and dark system changes.

Run the checks from the repository root. The optional screenshot folder receives offscreen windows with synthetic data.

```sh
SILKWIRE_APPEARANCE_SHOTS="$PWD/output/appearance" swift Scripts/test.swift ThemePaletteTests MidnightPaletteTests AppearanceFollowTests
```

An unset preference follows the Mac. Match my Mac uses Parchment in light mode and Midnight in dark mode. Phosphor is opt-in.
