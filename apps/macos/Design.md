# macOS interface direction

Talos is a working environment for conversations and project tools. Use native
Mac utility and editor conventions: a source list, a quiet content canvas,
a compact composer, standard toolbar actions, and an optional inspector.

- Group chats by project in the native sidebar, with short labels and disclosure
  groups. Keep pinned chats easy to reach; put secondary actions in context menus.
- Put the conversation first. Empty states should explain the next action in
  one short sentence. Keep the title and project folder aligned with the composer.
- Use alignment, spacing, and system typography to establish hierarchy. Reserve
  borders and fills for inputs, code, and genuinely distinct content.
- Keep metadata near the control it describes or in Details. Avoid repeating
  the model, endpoint, state, and token count across several window regions.
- Use the system accent and semantic status colors. The default forest/olive
  accent adapts to appearance and respects macOS personalization. The dark
  variant is contrast-adjusted to #627460 so white primary-button symbols remain
  legible; pale olive remains confined to icon artwork.
- Animate state changes: attachment/queue insertion, output disclosure,
  completion progress, and copy feedback. Keep transitions brief (roughly
  0.16–0.25 seconds) and honor Reduce Motion. Never animate streaming text
  layout or add continuous decorative motion.
- Preserve keyboard access, labeled controls, text selection, and context menus.
- Keep view responsibilities separate. Cache unchanged local token inputs;
  don’t publish dependent state synchronously from native selection updates.

The icon uses a neutral white/black canvas with forest/olive shapes from an
existing Color Hunt palette (see `Branding/README.md`). It is a layered command window in `Branding/Talos.icon`, rendered by
Icon Composer. Its three vector layers use a broad silhouette that remains
recognizable at Dock sizes. App icon and accent resources are compiled by
Xcode. Never manually mask the source artwork or override the application icon
with an old loose ICNS file.

References:

- [Apple: Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos)
- [Apple: Motion](https://developer.apple.com/design/human-interface-guidelines/motion)
- [Apple: Icon Composer](https://developer.apple.com/documentation/xcode/creating-your-app-icon-using-icon-composer)
- [Nielsen Norman Group: AI Prototyping in Real Design Contexts](https://www.nngroup.com/articles/ai-prototyping/)

The NN/g evaluation describes generic outputs and weak product differentiation;
this is a design critique, not a reliable way to identify who made an interface.

Automatic chat titles use Apple’s on-device model when available, then a locally
installed Ollama model at a loopback address. The immediate fallback is a short
excerpt. Manual names are never overwritten; generation never changes chat order,
downloads models, or sends title requests to a hosted provider.
