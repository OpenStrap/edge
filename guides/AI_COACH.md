# AI Coach — your own model, or your ChatGPT plan

The AI features in OpenStrap Edge (the Coach chat, the morning and evening
briefings, and the pre-sleep journal) are all powered by a model **you**
choose.
You can [use an API provider or a model you host](#setup-with-an-api-key),
[sign in with ChatGPT](#use-your-chatgpt-plan), or use
[Apple Intelligence](#use-apple-intelligence).

Your key is stored in the device keychain/keystore and is only ever sent to
the base URL you configure — never to OpenStrap.

When you use a cloud provider, it receives your chat messages and the
health metrics the coach reads to answer them. Check the provider's data
retention and training policies before you connect it. A model you host
receives the data at the server address you enter.

## Open AI settings

On **Today**, tap **Set up the coach**. To change your provider later,
tap your avatar and open **Connected apps → AI coach**.

[Download the in-app setup walkthrough (MP4)](images/ai-coach/setup.mp4).

The walkthrough shows one provider-choice step. Tap a provider to move on,
or scroll down to configure the provider already selected. Scroll back to
the picker to change your choice.

## Ask your first question

After saving a model, sync your band so the coach has data to read.
Return to **Today** and tap **Ask the coach**.
Try asking “How has my sleep been this week?”

To review the data the app records as shared, open the Coach menu (**⋯**)
and tap **Briefing, and what was sent**.

## Tell the coach about yourself

Once a model is saved, **AI settings** has an **About you** section at the
bottom. Write a short note in **Notes for the coach**, up to 500 characters. For example: "Training for a
half marathon in April. Keep answers short."

The note is saved as you type and sent with every question in the coach
chat, to the same model as your data. Leave out anything you wouldn't send to
that provider. The note goes after the coach's own rules, and the prompt tells
the model that those rules come first and that numbers in the note are what
you told it, not measurements.

The note isn't used by the morning and evening briefings, the pre-sleep
journal, or Apple Intelligence, whose on-device window is already full with
your data.

## Use your ChatGPT plan

1. In **AI settings**, tap **ChatGPT**. If prompted, tap **Continue with ChatGPT**.
2. Review the terms, sign in in the browser, and allow OpenStrap to use your ChatGPT plan.
3. Back in Edge, dismiss the welcome message if it appears. Tap **List
   models** if the list is empty, including when switching back to an
   account you already authorized. Choose a model and tap **Save**.

Eligible requests use your ChatGPT plan or credits balance.

Before the sign-in starts, the app links OpenAI's
[Terms of Use](https://openai.com/policies/terms-of-use/) and
[Usage Policies](https://openai.com/policies/usage-policies/). They apply to
your use of ChatGPT here, so read them before you continue.

- This uses OpenAI's official
  [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source)
  for open-source apps. OpenStrap never sees your password, and never charges
  for it.
- Set a limit, or disconnect OpenStrap, under
  [ChatGPT settings → Usage](https://chatgpt.com/settings/usage). The
  **Manage usage** button in AI settings goes there.
- When the limit is reached the coach says so and stops; it never quietly
  switches to an API key.
- Your questions and the rows the coach reads go to OpenAI under your ChatGPT
  account. Your ChatGPT data controls, including whether your content may be
  used to train models, may apply to these requests, and they are not the same
  terms as an OpenAI API key. Check them in ChatGPT settings before using this.
- **Sign out of ChatGPT** asks OpenAI to revoke the sign-in and clears it from
  the phone. If the app says revocation wasn't confirmed, also disconnect
  OpenStrap in ChatGPT settings. The coach then stays off until you sign in
  again or pick another provider.

## Use Apple Intelligence

On a supported iPhone running iOS 26 or later, turn on Apple Intelligence
in iOS Settings. In Edge, turn on **Apple Intelligence on this iPhone** in
**AI settings**. The switch saves your choice. Apple Intelligence processes
your questions and the health data it reads on your iPhone. It can answer
questions about the last two weeks of data.

## Setup with an API key

1. In **AI settings**, choose a preset under **Where the model runs**.
   Check **Base URL** against your provider's endpoint. Enter the API base URL
   from the table below.
2. Paste a key from your provider's dashboard into **API key**. For a
   self-hosted server, use its network address and enter a key if it requires one.
3. Tap **List models** and choose a model that supports tool calling. If the
   provider returns no list, type the exact model ID in **Model**.
4. Tap **Save**.

For OpenRouter, you can also use **Sign in with OpenRouter** to fill in the key.

## Providers

### Free to start

You don't need a paid account to try the AI features.
[OpenRouter](https://openrouter.ai) offers a set of
[free models](https://openrouter.ai/collections/free-models) — sign up, create
a key, set the base URL to `https://openrouter.ai/api/v1`, tap **List models** and
pick a model whose id ends in `:free`. Free models are rate-limited and vary
in quality, so prefer one of the larger ones and check it supports tool
calling. Running a model on your own hardware via Ollama or LM Studio (see
the table) is also free.

### Base URLs

`gpt-4o` on OpenAI is a known-good paid default. Any OpenAI-compatible
provider works — here are common base URLs:

| Provider | Base URL |
|---|---|
| OpenAI | `https://api.openai.com/v1` |
| Anthropic (Claude) | `https://api.anthropic.com/v1` |
| OpenRouter | `https://openrouter.ai/api/v1` |
| Groq | `https://api.groq.com/openai/v1` |
| Together AI | `https://api.together.xyz/v1` |
| Mistral | `https://api.mistral.ai/v1` |
| DeepSeek | `https://api.deepseek.com/v1` |
| xAI (Grok) | `https://api.x.ai/v1` |
| AI API (aiapi.network) | `https://api.aiapi.network/v1` |
| Google (Gemini) | `https://generativelanguage.googleapis.com/v1beta/openai` |
| Ollama (self-hosted) | `http://YOUR_SERVER_IP:11434/v1` |
| LM Studio (self-hosted) | `http://YOUR_SERVER_IP:1234/v1` |

Notes:

- **Pick a model that supports tool calling.** The Coach chat is agentic —
  it queries your health data through tools — so bare completion-only models
  will fail or give empty answers. Flagship models from the providers above
  (GPT-4o, Claude, Llama 3.3+, etc.) are fine.
- **Anthropic** works via their OpenAI-compatible endpoint: the app fetches
  the model list from Anthropic's native Models API and strips the sampling
  parameters newer Claude models reject. Anthropic describes the
  compatibility layer as having some limitations versus their native API,
  but none of the missing features (strict tool schemas, prompt caching)
  are used by this app.
- **Local models** (Ollama, LM Studio): your phone can't reach `localhost`
  on your computer — use the machine's LAN or Tailscale IP, make sure the
  server listens on that interface, and enter any non-empty string as the
  API key if your server doesn't check one.
  ⚠️ The `http://` URLs above are plaintext: anyone on the same network can
  read your key and health data in transit. Only use them on a network you
  trust or over an encrypted tunnel (Tailscale traffic is
  WireGuard-encrypted, so `http://` over a Tailscale IP is fine), and never
  expose the server to the internet without TLS and authentication.
- **OpenRouter** is handy for trying many models on one key.

## Troubleshooting

- **"Enter your API key first"** — List models needs the key filled in before it
  can list models.
- **"Provider returned no models"** — the provider answered with an empty
  list; type the model id manually.
- **"Models request failed (404)"** — the gateway doesn't implement
  `GET /models` (or the base URL is wrong). If the base URL checks out,
  skip List models and type the model id manually.
- **Provider error 401/403** — wrong key, or the key isn't enabled for the
  model you picked.
- **Provider error 404** — the base URL is usually wrong; check it against
  the table above (Groq notably needs `/openai/v1`, not `/v1`).
