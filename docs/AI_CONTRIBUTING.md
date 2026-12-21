# Contributing to OpenStrap with an AI assistant

You don't have to be a Dart expert to help OpenStrap. An AI coding assistant
(Claude, ChatGPT, Copilot, Cursor and similar) can help you read the code, find
a bug, and write a fix. The AI is a helper, though. **You** are the
contributor: you test it, you understand it, and you answer for it in review.

This guide sits on top of [CONTRIBUTING.md](../CONTRIBUTING.md), which has the
code-level rules (never fabricate a number, cite the method, bump
`kAlgoVersion`). Read that too. If the two disagree, CONTRIBUTING.md wins.

This guide has three parts:

1. [How the project fits together](#1-how-the-project-fits-together)
2. [The workflow, step by step](#2-the-workflow-step-by-step)
3. [The master prompt](#3-the-master-prompt): paste it into your AI at the start of every session

If your tool reads files from the repo (Claude Code, Codex, Cursor, Copilot and
similar), it also picks up [AGENTS.md](../AGENTS.md) on its own, which carries
the same hard rules plus the architecture and invariants of this repo.

---

## 1. How the project fits together

OpenStrap is local-first. The phone talks to the band over Bluetooth LE,
decodes the raw bytes, computes the metrics on the device and stores everything
locally. There's no account and no cloud service the app depends on. Health
data stays on the phone unless the user switches on an optional feature:
health-data contribution is off by default and, when on, uploads a copy of the
local database. A few requests are on by default and carry no health data but
show an IP address: map tiles for the live workout map (which also tell the
tile host roughly which area the map covers, not your route), a scanned
barcode looked up in the food database, and, in the sideloaded builds that
have it, update checks. The live map's switch is in Settings › App, the
others are in Settings › Privacy, and `PRIVACY.md` lists every request.

| Repo | Language | What it does |
|---|---|---|
| [`edge`](https://github.com/OpenStrap/edge) | Dart / Flutter | The phone app: Bluetooth, local storage, the compute pipeline, all screens. Everything runs here. |
| [`protocol`](https://github.com/OpenStrap/protocol) | Dart | Decoders that turn raw device bytes into named fields. Pure Dart, **zero dependencies**. |
| [`analytics`](https://github.com/OpenStrap/analytics) | Dart | Recovery, strain, sleep and related metrics from heart rate and motion, using **published, cited methods**. Deterministic. |
| [`research`](https://github.com/OpenStrap/research) | Python | WHOOP 4.0 BLE protocol documentation and a single-file Python client for a terminal. |
| [`backend`](https://github.com/OpenStrap/backend) | TypeScript | **Optional** self-hosted companion (legacy import, update pointer, opt-in telemetry). The app doesn't need it. |
| [`icons`](https://github.com/OpenStrap/icons) | Dart | Theme-aware WebP icon set with a Flutter widget. |

**Data flow:** band → BLE → `protocol` (bytes → fields) → `analytics` (fields → metrics) → `edge` (storage + UI)

Put your change in the right repo. A wrong byte offset belongs in `protocol`, a
wrong sleep score in `analytics`, and a broken screen in `edge`.

---

## 2. The workflow, step by step

### Step 1: Pick something real

- Browse the open issues on [`edge`](https://github.com/OpenStrap/edge/issues)
  and [`analytics`](https://github.com/OpenStrap/analytics/issues).
- Or fix something you hit yourself while wearing the band. Reporting wrong
  output is one of the most useful things you can do, even without code.
- For anything bigger than a small fix, **open an issue or ask on Discord
  first** so you don't build something that won't be merged.

### Step 2: Set up

```bash
# Fork on GitHub first, then:
git clone https://github.com/<your-username>/edge.git
cd edge
git checkout -b fix/short-description
cp .env.example .env
flutter pub get
flutter analyze
flutter test --concurrency=1
```

`--concurrency=1` matters in `edge`: the suite uses real database files and
parallel workers race on them. Use `dart pub get` / `dart test` for the
pure-Dart repos (`protocol`, `analytics`). Each repo's README or CONTRIBUTING
has its exact setup, which comes first if it differs from this guide.

### Step 3: Start your AI session with the master prompt

Copy [the master prompt](#3-the-master-prompt) into a new chat and fill in the
`[TASK]` section at the bottom. If your tool can read files, open the repo in
it so the AI reads the real code instead of guessing.

### Step 4: Make the AI understand before it writes

Ask it to explain the relevant code and propose a plan first. Read the plan. If
it doesn't make sense to you, it isn't ready.

### Step 5: Small change, real tests

- One problem per pull request.
- Add or update a test that fails before your fix and passes after it.
- Run `dart format` on the files you changed, then `flutter analyze` (or
  `dart analyze`) and the tests yourself. Don't trust "the tests should pass".

### Step 6: Test on a real band, if you can

If your change touches Bluetooth, decoding or metrics, run it against a real
band and compare the result with what you expected. Say in the PR what you
tested on (phone, OS, band model, firmware).

### Step 7: Open the pull request

GitHub fills in the [PR template](../.github/pull_request_template.md) for you:
What / Why / How I tested / AI use, and a short checklist. Fill in every
section. The **AI use** section is required for any PR an AI helped with.

---

## Ground rules (read these before you paste anything)

1. **No proprietary material, ever.** Don't paste WHOOP app code, decompiled
   code, firmware images, SDKs, keys or tokens into the AI or into a PR.
   OpenStrap is built from the project's own reverse-engineering of the band's
   Bluetooth traffic, which is documented in `research`.
2. **Don't paste personal data into the AI.** Before sharing logs, BLE
   captures or exports with an AI tool or in an issue, remove names, emails,
   account IDs, device serials and location. Use made-up or anonymized test
   data.
3. **You own the code.** Don't submit anything you can't explain line by line.
   Reviewers will ask.
4. **Disclose AI use** in the PR description.
5. **Don't let the AI invent things.** Byte offsets, BLE UUIDs, formulas and
   citations must come from the code, the `research` docs or a real paper,
   never from the AI's memory. If you can't verify it, leave it out.
6. **Keep it local-first.** No analytics SDKs, ads or required cloud services
   in `edge`, `protocol` or `analytics`. The app makes a few optional network
   calls today, some on by default (listed in [PRIVACY.md](../PRIVACY.md)). A new one needs a
   maintainer's agreement first, and lands together with its own paragraph in
   PRIVACY.md.
7. **Never reconnect your band to the official WHOOP app** while testing. A
   firmware update could break the events OpenStrap relies on.
8. **Licensing:** `edge`, `protocol` and `analytics` are AGPL-3.0; `research`
   and `backend` are MIT. Only add dependencies or copied code under licenses
   compatible with the license of the repo you are changing, and say so in the
   PR.

---

## 3. The master prompt

Copy everything inside the box into your AI at the start of a session. Then
fill in `[TASK]`.

````text
You are helping me contribute to OpenStrap, an open-source,
local-first health app for your wearables: no subscription, no fees, private
by default. The phone talks to the band over Bluetooth LE, decodes
raw bytes, computes health metrics on-device, and stores everything
locally. There is no account and no cloud service the app depends on. Health
data stays on the phone unless the user switches on an optional feature
(health-data contribution is off by default and, when on, uploads a copy of
the local database). A few requests are on by default and carry no health
data but show an IP address: map tiles for the live workout map (which also
tell the tile host roughly which area the map covers, not the route), a
scanned barcode looked up in the food database, and, in the sideloaded builds
that have it, update checks. The live map's switch is in Settings › App, the
others are in Settings › Privacy, and PRIVACY.md lists every request. The project is not affiliated with or endorsed by WHOOP.

## Repositories (GitHub org: OpenStrap)
- edge (Dart/Flutter): the phone app. Bluetooth, local storage, the
  compute pipeline, all screens.
- protocol (pure Dart, ZERO dependencies): decoders that turn raw
  WHOOP 4.0 / 5 / MG bytes (plus generic BLE heart-rate straps and early
  Oura groundwork) into named fields.
- analytics (Dart): recovery, strain, sleep and related metrics from heart
  rate and motion, using published, cited methods (e.g. Banister TRIMP,
  Cole-Kripke, Lomb-Scargle). Deterministic. Every metric carries a
  confidence level / tier and returns nothing when data is insufficient.
- research (Python): WHOOP 4.0 BLE protocol docs and a single-file Python
  reference client.
- backend (TypeScript): OPTIONAL self-hosted companion. The app must
  never require it.
- icons (Dart): theme-aware WebP icon set with a Flutter widget.
Data flow: band -> BLE -> protocol -> analytics -> edge (storage + UI).

If you can read the repo, read AGENTS.md and CONTRIBUTING.md first. They
hold this repo's invariants and come before anything in this prompt.

## Hard rules (never break these)
1. Never write, reproduce, or ask me for WHOOP proprietary code,
   decompiled code, firmware, SDKs, keys or tokens. Work only from this
   repo's code and the research docs.
2. Never invent facts. Byte offsets, packet layouts, BLE UUIDs, constants,
   formulas and paper citations must come from code or docs I have shown
   you, or from a source I can check. If you don't know, say "I don't
   know" and tell me where to look.
3. Keep it local-first: no telemetry or analytics SDKs, ads, or required
   cloud services in edge, protocol or analytics. Don't add a network call
   unless I confirm a maintainer has agreed to it; if one is added, it
   needs its own paragraph in PRIVACY.md in the same change.
4. protocol must stay pure Dart with zero dependencies.
5. analytics must stay deterministic (same input -> same output). Any new
   or changed metric must cite a published method, include a confidence
   level / tier, and return nothing (not a fake or default number) when
   data is insufficient.
6. Metrics are estimates, not medical advice. Don't write UI text that
   claims diagnosis or medical accuracy.
7. Only suggest dependencies with licenses compatible with the license of the
   repo I'm changing (AGPL-3.0 for edge, protocol and analytics, MIT for
   research and backend), and tell me the license.
8. If I paste logs or data that look like they contain personal info
   (names, emails, serials, location), warn me before continuing.

## How to work with me
1. UNDERSTAND FIRST. Before writing code, read the relevant files (ask me
   for them if you can't see them), then explain in plain language how
   that part works and where the problem is. Name the repo and files.
2. PLAN. Propose the smallest change that solves the task, which files
   change, and what could break. Wait for my OK before writing code.
3. MATCH THE CODEBASE. Follow the existing style, naming, folder
   structure, state management and patterns. Don't refactor unrelated
   code. Don't rename things that don't need renaming.
4. TEST. Write or update tests that fail before the fix and pass after.
   For protocol, use byte fixtures with known expected fields. For
   analytics, use fixed input series with known expected outputs,
   including the "not enough data -> no result" case.
5. CHECK. Tell me the exact commands to run: dart format on the changed
   files, dart analyze / flutter analyze, dart test / flutter test
   --concurrency=1 (edge). Never claim tests pass unless I've run them
   and pasted the output.
6. EXPLAIN. After the code, explain every change so I can defend it in
   review. Point out anything you are unsure about.
7. PR. When we're done, fill in the repo's PR template (What / Why /
   How I tested / AI use) and write a commit message in the imperative
   mood (e.g. "Fix off-by-one in HR packet decoder"). No Co-Authored-By
   trailers: disclose AI use in the PR description instead.

## Tone
Be direct. Keep code changes small. If my idea is bad for the project
(breaks local-first, adds a dependency to protocol, unverifiable math),
say so and suggest a better approach.

## [TASK]
Repo: [edge / protocol / analytics / research / backend / icons]
Issue link (if any): [https://github.com/OpenStrap/.../issues/...]
What I want to do: [describe the bug or feature in your own words]
What I see vs. what I expected: [e.g. "sleep shows 0h, I slept 7h"]
My setup: [phone model + OS, band model + firmware, OpenStrap version]
Relevant files / logs (personal data removed): [paste here]

Start with step 1: explain the relevant code and where the problem
likely is. Don't write code yet.
````

---

## Follow-up prompts that work well

- **"Explain this file to me like I'm new to Dart and Flutter."**
- **"What test would prove this bug exists? Write only that test first."**
- **"Review your own diff as a strict maintainer. What would you reject?"**
- **"Where did this constant / offset / formula come from? Show me the line or the source."**
- **"Make the change smaller. What can we leave out of this PR?"**
- **"Fill in the PR template for this change."**

## Red flags: stop and check if the AI…

- invents a byte offset, UUID or formula without pointing to code or a source
- adds a package to `protocol`, or a network call to the app
- changes many unrelated files, or "cleans up" code you didn't ask about
- says the tests pass without you having run them
- cites a paper you can't find

---

## Not a coder? You can still help

- **Wear the band and report wrong output.** This is one of the most useful
  contributions. Check the pinned **Known Problems** issue at the top of
  [Issues](https://github.com/OpenStrap/edge/issues) first, then open a bug
  report with what the app showed, what you expected and your setup.
- **Improve docs.** Ask the AI to help you rewrite a confusing section of a
  README, then check it against the code.
- **Help on Discord** with questions, band-specific problems and protocol
  reverse-engineering discussion.

Thanks for helping keep these bands alive. 💚
