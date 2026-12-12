# Satellite Station interface review

This review covers the shared Flutter interface on Android, Windows, macOS, and Debian 13. It checks task order, resizing, navigation, hardware feedback, readable text, and keyboard or touch access.

## Verification

- On Windows and Debian 13, the Flutter suite used simulated station data to exercise navigation, pass controls, map interactions, settings, and hardware warnings. The Android layout checks covered 320 × 580 and 384 × 812 portrait viewports, an 800 × 360 landscape viewport, and an 834 × 1194 tablet viewport. The responsive check used 150% text scaling.
- The Android views were also reviewed from headless renders with a simulated pass. The macOS review covered the shared widgets and native runner source. A native macOS session, physical Pixel interaction, and operating-system screen-reader sessions remain outside the verification evidence.

| Platform | What works | Highest-priority usability gap |
| --- | --- | --- |
| Android | The **Pass** tab opens first. **Listen** and **Take control** stay above the tab views. **Satellites**, **Map**, and **Station** have independent scroll positions. Wider and short landscape layouts use a navigation rail. | Check the world map toolbar, pairing flow, and settings with TalkBack and Android Accessibility Scanner. Keep frequently used map targets at least 48 dp and offer a list route to crowded map markers. [Android adaptive navigation](https://developer.android.com/design/ui/mobile/guides/layout-and-content/layout-and-nav-patterns) · [Android touch targets](https://support.google.com/accessibility/android/answer/7101858?hl=en) |
| Windows | The catalog stays alongside the dashboard at typical desktop widths. Visible hardware warnings and settings links support recovery. | The narrow desktop layout puts a fixed-height catalog before the pass. A collapsible catalog would keep pass controls reachable in a snapped window. Check focus order, Narrator, and Windows high-contrast mode. [Windows app design guidance](https://learn.microsoft.com/en-us/windows/apps/get-started/best-practices) |
| macOS | The shared dashboard groups the pass, hardware, and maps. The runner uses a native window. | Wire the application menu’s Settings item and Command-, to the same settings page as the in-app gear. Exercise keyboard navigation, VoiceOver, and trackpad map gestures in a native build. [Apple macOS design guidance](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos) |
| Debian 13 | The desktop layout and map behavior use the same Flutter widgets. The Linux runner provides a native GTK window. | Check the packaged app under GNOME at 1024 × 600, with fractional scaling, keyboard-only navigation, and Orca. The fixed catalog height and compact action styling deserve particular attention at small sizes. [GNOME adaptive design](https://developer.gnome.org/hig/guidelines/adaptive.html) · [GNOME accessibility](https://developer.gnome.org/hig/guidelines/accessibility.html) |

## Shared findings

- The default dark palette has strong text contrast on dashboard panels. Calculated ratios against the panel background are 14.7:1 for primary text, 7.7:1 for secondary text, and 7.0:1 for hardware errors. Thin borders are more subtle at 1.6:1. Controls that depend on their outline or focus ring need a separate check. [Flutter accessibility guidance](https://docs.flutter.dev/ui/accessibility/ui-design-and-styling)
- The Android **Station** tab shows the reason cable confirmation is blocked, including missing position readback, view-only access, or antenna activity. This makes the recovery path visible on a touch screen.
- Sky markers have larger hit areas on mobile. The satellite list gives users a second way to select targets when markers overlap. Map buttons and tooltip-only details still need an accessibility pass, particularly with large text.
- Use the operating system’s accessibility settings for native follow-up. Headless widget checks exercise layout and interaction. Native screen readers, system theme integration, and actual radio and rotator behavior require device testing. [Flutter accessibility testing](https://docs.flutter.dev/ui/accessibility/accessibility-testing)

## iPad

An iPad app can share the rail, pass layout, and gateway connection. A signed iPadOS build needs local-network and camera permissions, secure saved pairing, an Apple audio playback implementation, and verification in iPad split-screen and with VoiceOver. [Flutter platform support](https://docs.flutter.dev/reference/supported-platforms)
