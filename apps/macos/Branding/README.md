# Talos icon

`Talos.icon` is the editable macOS Icon Composer document. Three SVG layers
form a command window: an olive backplate, a deep forest glass pane, and an
ivory prompt chevron. The larger silhouette stays readable at Dock sizes.
The neutral white/black background, translucency, highlights, and shadows are
rendered by Icon Composer rather than baked into the vectors.

Open the document in Icon Composer to inspect Default, Dark, and Mono
appearances. `TalosIcon.png` is the 1024-pixel Default macOS export.

The application target includes `Talos.icon` as a resource and sets
`ASSETCATALOG_COMPILER_APPICON_NAME` to `Talos`. Xcode compiles the layered
icon and generates the older macOS appearances. Do not add a loose
`Talos.icns` resource: it overrides the generated icon.

`Talos/Assets.xcassets/AccentColor.colorset` supplies forest and olive accents
for light and dark appearances. macOS can override the accent according to
the user’s system personalization settings.

## Palette

The green/olive/ivory selection comes from the existing Color Hunt palette
`#1C352D #A6B28B #F5C9B0 #F9F6F3`:
https://colorhunt.co/palette/1c352da6b28bf5c9b0f9f6f3

The peach is deliberately unused. The icon canvas is neutral white in Default
and system black in Dark; green is confined to the symbol. Light appearance
uses the forest accent (#1C352D). Dark uses a contrast-adjusted olive
(#627460): white controls have approximately 5:1 contrast, compared with 2.24:1
on the original pale olive. The icon keeps the original palette.

The source uses the stable Icon Composer glass/translucency format. It does not
require the newer `refractivity` feature, which older standalone editors reject.
