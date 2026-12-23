# AgentMeter

A small Mac menu bar app that shows how much of your AI agent limits you've used and when they reset.
Hover to see limits; click to pin the panel open. It sends no prompts, so it uses none of your model usage.

## Install

1. Download `AgentMeter.zip` from the [latest release](../../releases/latest) and unzip it.
2. Move `AgentMeter.app` to your Applications folder and open it.
3. macOS will block it the first time because it isn't notarized by Apple.
   Open System Settings → Privacy & Security, scroll down and click **Open Anyway**.
   Only do this if you trust who sent it.

Needs macOS 13 or newer.

## What it reads

| Agent | Needs | How |
|---|---|---|
| Claude | Claude Code, signed in | runs its `/usage` command |
| ChatGPT / Codex | ChatGPT app or Codex CLI, signed in | asks Codex for account limits |
| Grok | Grok Bot app | reads the last usage reading Grok Bot saved; `~` in the menu bar means it is over an hour old, `?` that the week has reset since |

An agent you don't have shows a short "not found" or "no reading" note.

## Build it yourself

`sh build.sh` (needs Xcode command line tools) installs to `~/Applications/AgentMeter.app`.

## Add an agent

Put an executable file in `~/Library/Application Support/AgentMeter/providers/`
that prints one JSON object. No rebuild needed; press Refresh.

```json
{
  "name": "My Agent",
  "short": "M",
  "windows": [
    {"label": "5-hour", "usedPercent": 12, "resetsAt": 1798083581},
    {"label": "Weekly", "usedPercent": 40, "resetsText": "Monday"}
  ],
  "resetsAvailable": 1,
  "note": "optional"
}
```

`name` and `windows` are required (`windows` may be `[]`). `resetsAt` is unix seconds.
Have the script only read account or usage information, so it never spends model usage.
