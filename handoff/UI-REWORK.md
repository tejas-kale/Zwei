# Handoff: UI rework (started 2026-11-29)

Resume by saying: "Read handoff/UI-REWORK.md and continue."

## The request (five parts)
1. Look and feel is outdated; should feel like a Claude app. Write an HTML file of mockups only: current look vs proposed.
2. Add a model picker (in the chat composer/toolbar).
3. Better interface for setting models (today: free-text TextFields in `App/Views/SettingsView.swift`).
4. LM Studio integration/connection does not work.
5. App reads like documentation (long footers, setup-gap banners in `ChatView`). Move docs to GitHub Pages
   (repo tejas-kale/Zwei, user will make it public): how to configure models (with screenshots) and connected apps (Gmail, X).

## Done so far
Only exploration. Nothing changed in code.

## Findings
- Views: `App/Views/{RootView,ChatListView,ChatView,SettingsView,PrivacyViews}.swift`; state in `App/AppModel.swift`.
- Settings: OpenRouter models are a multiline TextField ("one per line, applies after relaunch"); LM Studio model is a
  free-text field. Picker idea: fetch `GET <base>/v1/models` from LM Studio and `https://openrouter.ai/api/v1/models`, show as a list.
- ChatView shows every `missingSetup` gap as a text strip above the chat: main source of the "documentation" feel.
- LM Studio: `Packages/ZweiCore/Sources/ZweiEngine/LMStudio.swift`, probe at line ~173 (`GET <baseURL>/models`, ephemeral URLSession).
  macOS entitlements already include `network.client`, so the sandbox is not the cause. Still to check:
  - is `baseURL` built with `/v1` when the user types `http://127.0.0.1:1234` (docstring says baseURL must end in `/v1`)? Check `AppModel.updateLMStudio` / `liveConfiguration`.
  - plain `http://` to a Tailscale/LAN host on iOS needs `NSAppTransportSecurity` / `NSAllowsLocalNetworking` and
    `NSLocalNetworkUsageDescription` in the Info.plist (none set in `project.yml`).
  - probe timeout 2 s; LM Studio may need the model loaded and "serve on local network" enabled.
- Builds need the Claude Code command sandbox off (see handoff/HANDOFF.md, docs/dev.md).

## Next steps
1. Diagnose LM Studio (above) with the `diagnosing-bugs` skill; fix and add a test in `LMStudioTests.swift`.
2. Write `docs/mockups/ui-rework.html` (current vs proposed: Claude-style warm neutral palette, centred chat column, composer with model picker, slimmer settings).
3. Implement model picker + model settings with fetched model lists.
4. Strip doc-like footers/banners; replace with a single "Setup" indicator.
5. Build a GH Pages site under `docs/site/` (or `docs/` with Jekyll) with screenshots; add a Pages workflow.
