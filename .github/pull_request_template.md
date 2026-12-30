<!--
Before opening: read CONTRIBUTING.md, and docs/AI_CONTRIBUTING.md if an AI
helped. Fill in every section. Delete these comments if you like.
-->

## What

<!-- One or two sentences. -->

## Why

<!-- Link the issue (Fixes #123) or describe the bug. -->

## How I tested

- Unit tests: <!-- which tests you added or changed, and that you ran them -->
- Device: <!-- e.g. Pixel 8 / Android 15, WHOOP 4.0, firmware x.y.z, or "not tested on a band" -->
- Before / after: <!-- for anything a user sees: what it looked like before and after -->

## AI use

<!--
Which tool helped, and with what. For example: "Written with help from
Claude Code. I've read and tested every line." Write "None" if no AI was used.
-->

## Checklist

- [ ] I've read [CONTRIBUTING.md](https://github.com/OpenStrap/edge/blob/main/CONTRIBUTING.md) (and [AI_CONTRIBUTING.md](https://github.com/OpenStrap/edge/blob/main/docs/AI_CONTRIBUTING.md) if an AI helped)
- [ ] The change is in the right repo (bytes → protocol, metrics → analytics, app → edge)
- [ ] One problem per PR, with a test that fails before the change and passes after (not needed for docs)
- [ ] I ran `flutter analyze` and `flutter test --concurrency=1` myself
- [ ] No personal data, proprietary material, keys or tokens in the code, tests or screenshots
- [ ] No new network call, or a maintainer agreed to it and it has its own paragraph in PRIVACY.md
- [ ] I can explain every line of this change
