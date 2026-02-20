# TokenBar

Track AI token usage and costs from your menu bar. Supports Anthropic and OpenAI.

![macOS 12+](https://img.shields.io/badge/macOS-12%2B-blue)
![Swift](https://img.shields.io/badge/Swift-5.9-orange)
![License](https://img.shields.io/badge/license-MIT-green)

## Install

### Homebrew

```bash
brew tap n0xer90/tap
brew install --cask tokenbar
```

### Download

Grab the latest `.zip` from [Releases](https://github.com/n0xer90/TokenBar/releases), unzip, and drag to Applications.

> Unsigned app — right-click → Open on first launch.

### Build from source

```bash
git clone https://github.com/n0xer90/TokenBar.git
cd TokenBar
./build.sh
open TokenBar.app
```

## Features

- **Menu bar cost display** — shows daily spend across Anthropic and OpenAI
- **4 display modes** — Combined cost, Split per-provider, Dual sparkline graph, Total tokens
- **Time periods** — Switch between Today, 7 days, and 30 days
- **Per-model breakdown** — see exactly which models cost the most
- **Secure key storage** — API keys stored in macOS Keychain
- **Configurable refresh** — 5, 15, 30, or 60 minute intervals
- **Launch at Login** — optional startup via LaunchAgent
- **Lightweight** — single-binary, no Electron, no dependencies

## How It Works

TokenBar queries the Anthropic and OpenAI billing/usage APIs using admin-level API keys:

- **Anthropic**: `/v1/organizations/usage` with `x-api-key` header
- **OpenAI**: `/v1/organization/costs` and `/v1/organization/usage/completions` with Bearer token

Both providers are fetched concurrently. If one fails, the other still works. Data is cached per the configured refresh interval to avoid rate limits.

API keys are stored in the macOS Keychain — never in UserDefaults or plaintext files.

## Setup

1. Launch TokenBar — you'll see `⬡` in the menu bar
2. Click it → expand Settings → Configure API Keys
3. Enter your **Anthropic Admin key** (`sk-ant-admin...`) and/or **OpenAI Admin key**
4. Save — costs appear immediately

## Requirements

- **Anthropic**: Admin API key (not a regular API key). Generate at [console.anthropic.com](https://console.anthropic.com) → Settings → Admin API Keys
- **OpenAI**: Admin API key. Generate at [platform.openai.com](https://platform.openai.com) → Settings → Admin API Keys

## License

MIT
