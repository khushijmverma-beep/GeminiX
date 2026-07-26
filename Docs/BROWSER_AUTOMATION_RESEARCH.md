# Browser automation research and recommendation

This is a research-only recommendation for the next ORISIS milestone. It does not add a browser automation dependency or change the current native Mac action layer.

## What the options provide

| Option | Strength | Main production concern | Fit for ORISIS |
| --- | --- | --- | --- |
| Playwright | Deterministic browser control, role/label/text locators, auto-waiting, and actionability checks. | Selectors and site-specific flows still need maintenance; attaching to a user's existing browser requires a deliberate CDP/session design. | Best low-level execution layer for repeatable browser workflows. |
| Chrome DevTools Protocol | Direct control of Chromium Page, DOM, Input, Network, and lifecycle domains. | Chromium-specific, low-level, and easy to misuse without typed wrappers and cancellation. | Best transport for a local sidecar that attaches to an explicitly approved browser profile. |
| Stagehand | Combines natural-language `observe`/`act`/`extract` with Playwright-style code, caching, and self-healing. | Node/Python runtime and optional Browserbase service add packaging, account, and privacy decisions. | Strong design reference; use its hybrid primitive model rather than a free-running agent. |
| Browser Use | Full agent loop over a browser harness, with persistent tools and CDP-based browser control. | Python/Rust sidecar, model/cloud credentials, long-horizon nondeterminism, and a separate browser profile by default. | Useful for experiments and difficult exploration, not the first production path for a native Swift app. |
| ego (lite) | A Mac browser designed to share real Chrome logins while isolating agent work in Spaces. | Requires users to install another browser and accept a separate product's migration/session model. | Optional integration for logged-in workflows, not a core dependency. |
| Unbrowse | Cache-first, first-party route/API resolution with browser fallback; potentially much faster for data retrieval. | Routes are undocumented and can change; cookie-authenticated internal APIs need careful consent, privacy, and ToS review. | Optional read/query accelerator; never the only path for consequential UI actions. |
| Computer-use / screenshot clicking | Works across arbitrary visual interfaces. | Coordinate drift, latency, accessibility permissions, and high risk of clicking the wrong control. | Last-resort fallback after DOM/accessibility and typed tools fail. |

## Recommendation

Build a local, cancellable browser sidecar around Playwright attached through CDP to an explicitly selected Chromium profile. Keep the Swift app as the policy owner: it parses intent, asks for confirmation, starts the sidecar with a per-task token, streams typed receipts, and can terminate it immediately. The sidecar should expose only a small protocol—`navigate`, `observe`, `click`, `fill`, `press`, `extract`, `screenshot`, `close`—and return structured results, not model prose.

Use a three-level execution policy:

1. **Deterministic route:** direct URL/query actions and known selectors for common tasks such as YouTube/Amazon search, Gmail compose, and closing tabs.
2. **Semantic DOM route:** Playwright role/label locators plus an `observe → act → verify` loop. Require a unique, visible, enabled target and re-observe after every navigation or page transition.
3. **Visual fallback:** ScreenCaptureKit/accessibility or browser screenshot coordinates only when the DOM is unavailable. Require a fresh screenshot immediately before the click and a post-action verification.

Stagehand's `observe`/`act`/`extract` split is a good interface model, but ORISIS should keep the execution loop in its own sidecar so the Swift policy, cancellation, receipts, and permissions remain authoritative. CDP should be the transport boundary, not exposed directly to the model.

Use Unbrowse only for read-heavy, structured retrieval after explicit opt-in. A route cache can reduce page rendering and token cost, but undocumented authenticated routes must be treated as volatile, scoped to the current user, and disabled for send/submit/purchase/delete operations. ego (lite) is worth evaluating if users strongly need their existing Chrome logins without a fresh profile; it should remain an optional integration.

## Production guardrails

- Require an explicit browser/profile choice; never silently harvest cookies or migrate a profile.
- Keep secrets and page contents out of logs and model prompts whenever possible.
- Use domain allowlists for saved workflows and a confirmation gate for send, purchase, submit, delete, account, and permission changes.
- Verify every action with a fresh DOM/screenshot observation and a typed receipt; report failures instead of claiming success.
- Propagate cancellation to the Swift coordinator, sidecar process, CDP session, network waits, audio, and pending tool calls.
- Store workflow definitions, not captured passwords or raw cookies; encrypt any required local state.
- Test against local fixture pages and real services with disposable accounts, including redirects, popups, iframes, shadow DOM, slow networks, captchas, login expiry, and layout changes.

## Sources

- [Playwright locators](https://playwright.dev/docs/locators)
- [Playwright actionability and auto-waiting](https://playwright.dev/docs/actionability)
- [Chrome DevTools Protocol](https://chromedevtools.github.io/devtools-protocol/)
- [Stagehand](https://github.com/browserbase/stagehand)
- [Browser Use](https://github.com/browser-use/browser-use)
- [ego (lite)](https://github.com/citrolabs/ego-lite)
- [Unbrowse](https://www.unbrowse.ai/what-is-unbrowse)
