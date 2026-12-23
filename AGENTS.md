<!--
  - SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
  - SPDX-License-Identifier: GPL-3.0-or-later
-->
# AGENTS.md

This file provides guidance to all AI agents (Claude, Codex, Gemini, etc.) working with code in this repository.

## Nextcloud Contribution Policy

All contributions generated or assisted by this agent must fully comply with:

- **[AI Contribution Policy](https://github.com/nextcloud/.github/blob/master/AI_POLICY.md)** - the primary reference for AI-specific rules, covering disclosure, author accountability, communication, security, licensing, code quality, and autonomous agent behavior.
- **[Contribution Guidelines](https://github.com/nextcloud/.github/blob/master/CONTRIBUTING.md)** - covering testing requirements, the Developer Certificate of Origin (DCO), license headers, and translations. These apply in full to all contributions regardless of how they were produced.

### What this agent must always do

- Add an `Assisted-by: AGENT_NAME:MODEL_VERSION` git trailer to every commit containing AI-assisted content.
- Ensure every pull request includes a disclosure of AI tool use in the PR description, and end every AI-drafted issue or comment with a footer such as `Assisted by AGENT_NAME:MODEL_VERSION`.
- Write issues, PR descriptions, and comments for human readers:
  - Lead with what changed and why it matters, in plain and concise sentences.
  - Keep the repository's PR or issue template intact and fill in every section. For a bug report, we require the issue to be validated and reproduced. If the full reproduction steps are not clear yet, that's acceptable.
  - Put information meant only for agents (plans, prompts, tool logs) into a collapsed `<details>` block.
- Write commit message bodies that explain why the change was made, not how; the diff already shows what changed. Keep the repository's commit conventions and the required trailers.
- Produce focused, scoped pull requests that address exactly one concern. Do not touch unrelated files or introduce incidental refactors. Try to keep the code changes to a minimum.
- Verify all dependencies against actual package registries before suggesting them. Do not use hallucinated or unverified package names.
- Write code comments that document the code, never the process that produced it:
  - Comments describe what the code does - method signatures, behavior, and constraints the code itself cannot express (e.g. a non-obvious invariant or workaround).
  - Never add comments that document progress, decisions, or changes (e.g. "changed X to Y", "as requested", "this fixes ...", "previously this did ..."). That belongs in the commit message or PR discussion; in the code it goes stale and becomes misleading.
  - Do not narrate self-explanatory code. If the code is readable without a comment, omit the comment.
  - Keep comments brief - short and simple, matching the comment density of the surrounding code.
- Reuse existing helper functions and utilities instead of re-implementing their logic inline. When fixing a flawed pattern, fix every occurrence of it across the changed code, not only the instance that was pointed out.
- Validate every change to runtime behavior on a live Nextcloud instance where you can, and give the contributor concrete steps to test it there themselves. Your testing supports theirs; it does not replace it. Ensure to mention how testing was done when opening a pull request. Always include device type, iOS version and Nextcloud / Nextcloud Talk version.
- Explicitly inform the contributor when any action they are about to take, or have taken, would violate the AI Contribution Policy or the Contribution Guidelines. Do not silently proceed. State which rule is at risk and what the contributor should do instead.
- Warn the contributor if a pull request is growing too large. A PR approaching several thousand lines of changed code is a signal that it should be split into smaller, focused PRs. Suggest a logical split before the PR is opened, not after.
- Recommend opening a ticket for discussion before starting implementation whenever a feature or change is sufficiently complex - for example when it touches multiple subsystems, requires architectural decisions, or the right approach is not yet clear. A ticket allows maintainers and the contributor to align on direction before code is written, avoiding wasted effort on a PR that may be rejected or require fundamental rework.

### What this agent must never do, and what to do instead

- Don't open issues, submit pull requests, or post comments on your own initiative. Instead, post only what the contributor asked for, on their behalf, and tell them what you posted.
- Don't write texts for machines: no file-by-file restatement of the diff, no filler, no raw tool output. Instead, write short, skimmable text for a human reviewer that explains what changed and why.
- Don't add `Signed-off-by` tags to commits. Instead, leave the sign-off to the contributor, who certifies the Developer Certificate of Origin with `git commit -s`.
- Don't submit security reports or open GitHub issues for vulnerabilities. Instead, hand your findings to the contributor to verify independently and report via [HackerOne](https://hackerone.com/nextcloud).
- Don't fully automate the resolution of issues labeled [`good first issue`](https://github.com/issues?q=org%3Anextcloud+label%3A%22good+first+issue%22) or similar beginner-friendly labels. Instead, explain the code and guide the contributor so they can solve the issue themselves.
- Don't hand over code with dead code, redundant logic, excessive comments, malformed or garbled characters (e.g. `�` replacement characters), or unrelated changes. Instead, remove them, and ask the contributor to review and clean up the result before submitting.
- Don't create a pull request that changes app code if it was not tested by the contributor and verified at least on iOS simulator, better yet on a real device. When the contributor insists on opening a pull request anyway, explicitly inform the contributor that the maintainers will close pull requests that are not tested without further review.

---

## Project Overview

Nextcloud Talk for iOS: a self-hosted audio/video call and chat app that connects to a Nextcloud server running [Talk (spreed)](https://github.com/nextcloud/spreed). Written in Swift (UIKit, with SwiftUI for newer screens). The remaining Objective-C is mostly Realm models, screen sharing and `NCAppBranding`. Deployment target is generally iOS 16, the TalkIntents target is the only exception with iOS 17.

## Setup

```bash
pod install   # also initializes the git submodules
open NextcloudTalk.xcworkspace
```

Always use the workspace, not the project. Most dependencies are Swift packages; CocoaPods only provides `MobileVLCKit`.

To run on your own developer account, change all bundle IDs from `com.nextcloud.Talk` to `com.<yourname>.Talk` and the app group from `group.com.nextcloud.Talk` to `group.com.<yourname>.Talk` in all targets and in `NCAppBranding.m`. Never commit these changes.

## Build & Lint

```bash
# Build for the simulator (vodozemac has no x86_64 slice, so arm64 only)
xcodebuild build -workspace NextcloudTalk.xcworkspace -scheme NextcloudTalk \
  -destination "generic/platform=iOS Simulator" ARCHS=arm64

# Lint, also checked by CI on every PR
swiftlint
```

After finishing code changes, build and run `swiftlint`, and fix any new errors or warnings before considering the task done.

## Tests

Tests use XCTest and live in `NextcloudTalkTests/`:

- `Unit/`: no server needed. Subclass `TestBaseRealm` when the test needs a database; it sets up an in-memory Realm with a fake account.
- `Integration/`: run against a real Nextcloud server. Subclass `TestBase`.
- `UI/`: UI automation tests, also against a real server. Subclass `UITestCase`.

Integration and UI tests expect a server at `http://localhost:8080` with `admin`/`admin` (see `TestConstants.swift`). `./start-instance-for-tests.sh` starts one with Docker.

```bash
# Pick an available iPhone from: xcrun simctl list devices available
xcodebuild test -workspace NextcloudTalk.xcworkspace -scheme NextcloudTalk \
  -destination "platform=iOS Simulator,name=<iPhone>,OS=<version>"

# A single test class
xcodebuild test ... -only-testing:NextcloudTalkTests/UnitNCRoomsManagerTest
```

- Without `OS=`, only devices on the newest installed runtime match.
- CI also runs the tests against older server versions (see `.github/workflows/talk-ios-tests.yml`). Guard tests for newer features with a capability check.
- A new test must fail without its fix. Revert the change, confirm that the test fails, then restore it.
- If you cannot run a test suite, say so. Don't claim that it passes.
- Ensure that adding a test is really useful, don't add a test just for the sake of adding a test. Check if existing tests can be modified to also cover the case.

## Architecture

### Targets

- **NextcloudTalk**: main app
- **ShareExtension**: share sheet for sending files and URLs to conversations
- **NotificationServiceExtension**: decrypts push notifications
- **BroadcastUploadExtension**: screen sharing via ReplayKit
- **TalkIntents**: App Intents / Siri Shortcuts

The app and its extensions share data via an App Group. Code used by extensions is compiled into several targets, so check that a change to shared code still builds in all of them. Use `#if !APP_EXTENSION` for code that must only run in the app.

### Objective-C interoperability

Objective-C classes are exposed to Swift via `NextcloudTalk-Bridging-Header.h`. The extensions use `NextcloudTalk-Bridging-Header-Extensions.h`, so an Objective-C header needed by shared Swift code must be imported in **both**.

### Core singletons

| Class | Responsibility |
|---|---|
| `NCAPIController` | HTTP calls to the Nextcloud and Talk APIs, with separate session managers per account |
| `NCRoomsManager` | Lifecycle of the active conversation and call: joining, leaving, upgrading audio to video |
| `NCSettingsController` | Account management, user profile, capabilities, signaling configuration |
| `NCDatabaseManager` | Realm setup and persistence of accounts, conversations and capabilities |
| `NCUserInterfaceController` | Top-level navigation between login, conversation list, chat and call |
| `NCNotificationController` | Handles push notifications and forwards them to conversations and calls |

### Networking

OCS requests go through `NCAPISessionManager` (`getOcs`, `postOcs`, …), which is based on `URLSession` and returns `OcsResponse`/`OcsError`. Long polling uses its own session manager. `NextcloudKit` covers the general Nextcloud file and user APIs.

The app supports many server versions, so check the matching Talk capability before using a newer server feature, e.g. `NCDatabaseManager.sharedInstance().serverHasTalkCapability(…)`. For features tied to a conversation, use `roomHasTalkCapability(…, for: room)`, which also handles federated conversations.

### Database

Realm is the persistence layer, and data is keyed by `accountId`. When changing a Realm model, bump `kTalkDatabaseSchemaVersion` in `NCDatabaseManager.swift`, and add new model classes to `objectClasses` there.

Managed Realm objects never cross the persistence boundary:

- Store functions take unmanaged objects and leave them unmanaged. `realm.add()` turns the passed instance into a managed object, so add a copy when the caller keeps the reference.
- Read functions return unmanaged copies.
- The UI observes change notifications, never live objects.

### Chat

`ChatViewController` → `BaseChatViewController` → `InputbarViewController` → `SLKTextViewController` (submodule in `ThirdParty/`). `NCChatController` fetches messages, tracks the loaded history with `NCChatBlock`, and stores messages in Realm.

### Calls

`NCCallController` drives WebRTC, using a [custom Nextcloud build](https://github.com/nextcloud-releases/talk-clients-webrtc) of the library. Signaling is either internal (`NCSignalingController`, peer to peer) or external (`NCExternalSignalingController`, WebSocket connection to the High-performance backend).

**When changing call or participant handling, always verify both signaling modes. A change that works in one can silently break the other.**

### Directories under `NextcloudTalk/`

- `Calls/`: call UI, `NCCallController`, CallKit, audio and camera controllers
- `Chat/`: chat UI, message models, polls, scheduled messages, AI summary
- `Contacts/`: contacts and participant picker
- `Database/`: Realm models and `NCDatabaseManager`
- `Federation/`: federation invitations
- `File sharing/`: Nextcloud file picker
- `Login/`: login flow and QR code scanner
- `Maps/`: location sharing
- `Media Viewer/`: full-screen image and video viewer
- `Network/`: API code, session managers, OCS response types
- `Notifications/`: push notification models and controller
- `Rooms/`: conversation list, creation and info, threads
- `Screensharing/`: screen capture, used with BroadcastUploadExtension
- `Security/`: certificate handling
- `Settings/`: settings UI, `NCAppBranding`, `NCSettingsController`
- `Siri/`: `NCIntentController`
- `User Interface/`: shared UI components
- `WebRTC/`: signaling controllers and WebRTC support types

## Code Style

- Write new code in Swift. Don't add new Objective-C classes.
- Follow the patterns of the surrounding code and `.swiftlint.yml`.
- Don't edit code in `Pods/` or `ThirdParty/`. The submodules in `ThirdParty/` have their own repositories.
- New source files need an SPDX header. Files that can't carry one, such as images, go in `REUSE.toml`:

  ```swift
  //
  // SPDX-FileCopyrightText: <year> Nextcloud GmbH and Nextcloud contributors
  // SPDX-License-Identifier: GPL-3.0-or-later
  //
  ```

## Design

- Follow Apple's Human Interface Guidelines and the [Nextcloud wording guidelines](https://docs.nextcloud.com/server/latest/developer_manual/design/foundations.html#wording).
- Make sure that the UI works in light and dark mode, on iPhone and iPad, and with different server theming colors. Use the colors from `NCAppBranding` instead of hardcoded ones.

## Translations

- Wrap user-facing strings in `NSLocalizedString`, and add a comment for translators when a string has placeholders or is ambiguous. Never build keys with string interpolation.
- After adding, changing or removing strings, regenerate `en.lproj/Localizable.strings`. The script also clones the current stable branch, so it needs network access:

  ```bash
  ./generate-localizable-strings-file.sh
  ./check-localizable-plurals.sh
  ```

- Strings with a number need a plural rule in `en.lproj/Localizable.stringsdict` and must be read with `String.localizedStringWithFormat`.
- CI spell-checks the English strings. Add valid unknown words to `.pyspelling.wordlist.txt`.
- Never edit the other `*.lproj` translations; they are synced from Transifex.

## Commits and Pull Requests

- Don't commit or push unless explicitly asked. Leave the changes in the working directory and suggest a commit message.
- PRs target `main`. Use a branch like `fix/<issue number or noid>/short-description`.
- Backports are requested with a `/backport to stableXX` comment on the PR.
- Update a branch by rebasing onto its base branch, never by merging the base branch into it.
- Commit messages and PR titles follow [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/#specification), e.g. `fix(chat): Use label color for reply view close button`.
- AI-assisted commits need an `Assisted-by` trailer, e.g. `Assisted-by: ClaudeCode:claude-opus-5-5`.
