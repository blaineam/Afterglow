# Security Audit

- **Last audit:** 2026-12-09 (AI-assisted, Claude, iterative loop)
- **Audited commit:** c37de8662195b728398445b126190561a1c541fb
- **Result:** clean with accepted risks after 2 passes (not built or run locally: static review; CI builds and runs the new unit test)
- **Method:** see AUDIT-PROMPT.md template (checklist + fix-until-clean loop)

## Findings fixed
| # | Severity | Area | Summary | Fix commit |
|---|----------|------|---------|------------|
| 1 | Medium | AuthZ / data exposure | The browser took the host for "offer the saved login" and "save this password" from the page's own message, so a page or an iframe could name another site and be offered that site's saved login (the user's Yes then filled it into the attacker's page), or plant a password under another host. The host now comes from the main frame's real URL as reported by WebKit, frames are refused, and a fill is only applied while the tab is still on that host (Browser.swift, `loginHost`; unit test added). | c37de86 |
| 2 | Low | Data exposure | browser.json (history, open tabs, bookmarks) was written with default file protection; now `completeUntilFirstUserAuthentication`. | c37de86 |
| 3 | Low | XSS hardening | The start page only renders tiles whose URL is http(s) or afterglow (no javascript: tiles from a hand-edited browser.json). | c37de86 |

## Accepted risks (do not re-raise)
- The tempo catalogue key is XOR-masked inside the app bundle (Tools/embed_tempo_key.sh, TempoAnalyzer.swift): extractable by design, never in the repository, free read-only catalogue (documented in code).
- UIFileSharingEnabled: Documents (browser.json, session.log, skybox key file, media) is visible in Files by design.
- The passcode lock is a viewer privacy lock (salted SHA-256 in the Keychain, Unity-app-compatible format), not a defence against someone with the unlocked phone's Keychain.
- Google Fonts stylesheet on the static docs site (no SRI possible on a dynamic CSS endpoint).

## Owner action required
- None. (Optional: enable branch protection; pin actions/checkout to a SHA like the other actions in the workflows.)

## History
| Date | Commit | Passes | Result |
|------|--------|--------|--------|
| 2026-12-09 | c37de86 | 2 | clean with accepted risks |
