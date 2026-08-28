# QuickAssist

A tiny native macOS menu-bar assistant. Press **⌥ Space** (Option+Space) anywhere and a floating panel pops up over whatever you're working on. It automatically screenshots your screen, lets you attach more images, and answers using a **free OpenRouter model** — streamed live, no browser needed.

## One-time setup

1. **Get a free API key**: https://openrouter.ai/keys (OpenRouter account is free; `:free` models cost nothing)
2. Click the **✨ icon** in the menu bar → **Set API Key…** → paste it
3. First time you use it, macOS will ask for **Screen Recording** permission for QuickAssist (needed for screenshots). Grant it in *System Settings → Privacy & Security → Screen Recording*, then quit & relaunch the app.

## Usage

| Action | How |
|---|---|
| Open / hide the panel | **⌥ Space** (or Esc to hide) |
| Ask | Type and press **Enter** — answers stream in, follow-ups keep context |
| Screenshot of current screen | Taken **automatically** when the panel opens (shown as a thumbnail chip — click ✕ to drop it) |
| Add more images | **＋ Region** (drag-select any area, or press Space in that mode to snap a window), **＋ Screen**, **＋ File…**, **drag & drop** onto the panel, or **⌘V** a copied image |
| Remove an image | Click the ✕ on its chip |
| Reset conversation | **New chat** |

Up to 6 images per question. Attached images are sent with your next question, then cleared (they stay in the conversation context for follow-ups).

## Configuration

`~/.config/quickassist/config.json` (menu → *Open Config File*):

- `api_key` — your OpenRouter key
- `model` — default `google/gemma-4-31b-it:free` (free + understands images). Any OpenRouter model id works; other free vision options: `nvidia/nemotron-nano-12b-v2-vl:free`, `google/gemma-4-26b-a4b-it:free`. See https://openrouter.ai/models?max_price=0
- `system_prompt` — the assistant's standing instructions

Changes apply on the next question — no restart needed.

## Rebuild / autostart

```bash
./build.sh                # rebuild QuickAssist.app after editing main.swift
open QuickAssist.app      # launch
./install-autostart.sh    # start automatically at login
```

Everything is one Swift file (`main.swift`) — no dependencies beyond the Xcode Command Line Tools.
