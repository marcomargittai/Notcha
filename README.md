# Notcha

A tiny macOS companion for [Claude Code](https://claude.com/claude-code) that lives in your MacBook's notch.

- **See what's working.** While Claude is working, a small wing appears to the right of the notch: a spinning ring with the number of running chats inside it.
- **Know when it's done.** When a chat finishes, the notch briefly grows into a "✓ *chat name* finished" alert. The spinning ring contracts into a small white dot until you've opened the finished chat.
- **Jump straight there.** Click the dot to go to the oldest finished chat you haven't seen. Click again for the next one.
- **Ask Claude from anywhere.** Click the notch (or flick the cursor up against the top edge by the notch, or press **⌥Space**, tap **⌥⌘**, or press **⌃⌥Space**) and it grows into a panel with an *Ask Claude…* box. Claude answers right there in the project you pick, without opening a window. Tab and ⇧Tab switch between your recent chats, ⌘K finds any chat. Follow-ups continue the same conversation, and *Continue in Terminal* hands it to a full session. Pick **Claude** or **Codex** (ChatGPT's agent) for new chats in the menu above the box; replying to a Codex chat goes to Codex. Codex needs the `codex` CLI, signed in with ChatGPT.
- **Show Claude something.** While the notch is open, drag anywhere else on the screen: the rest dims, and the area you frame is captured (with the screenshot sound) and lands in the chat box (and on your clipboard). Click a thumbnail to see it big and draw on it (pen, box, text) before sending. Pictures stay there when you switch chats. ⌘V pastes an image too. Needs Screen Recording permission the first time.
- **Big chat.** Pull the open panel further down and it drops open into a full chat: your recent chats on the left, the real conversation on the right.
- **Quiet mode.** In the **…** menu, *When a Chat Finishes → Just a White Dot* skips the banner: the spinning ring just contracts into a small white dot.
- **Stays out of the way.** It doesn't notify you about a chat you're already looking at, and it works in full-screen apps.

Works with chats in the Claude desktop app (Code tab) and with `claude` in any terminal, and also shows **Codex** and **Cursor** agent chats (running and finished; Codex also "needs you"). Chats from all three can run at the same time.

## Requirements

- macOS 14 Sonoma or later (Apple silicon)
- Claude Code: the Claude desktop app, or the `claude` CLI
- Xcode command line tools to build (`xcode-select --install`)

## Build and run

```bash
./install.sh      # builds, replaces ~/Applications/Notcha.app, registers it and starts it
```

On first launch the panel opens and offers **Connect to Claude Code**. This installs a small hook script to `~/.claude/menubar/hook.sh` and registers it in `~/.claude/settings.json` (a backup is written next to it as `settings.json.claude-runs-backup`). Turn on **Open at Login** from the **…** menu in the panel.

## How it works

```
Claude Code ──hooks──▶ ~/.claude/menubar/hook.sh ──▶ ~/.claude/menubar/sessions/<session>.jsonl
                                                               │
                                              Notcha tails these files
```

| Hook | What the app does with it |
| --- | --- |
| `UserPromptSubmit` | chat starts running |
| `PreToolUse` / `PostToolUse` | still working; leaves "waiting for permission" |
| `Notification` (permission prompt) | chat needs your OK |
| `Stop` / `StopFailure` | chat finished, or failed |
| `SessionEnd` | chat closed |

All hooks except `SessionEnd` run with `"async": true`, so they never slow Claude down.

- **No stuck spinners.** A chat stops counting as running when its Claude Code process exits, or when its transcript ends with an interrupt (you pressed Esc), even if no `Stop` hook fired.
- **"Seen" detection.** For Claude desktop chats the app reads `lastFocusedAt` from the app's own session records (`~/Library/Application Support/Claude/claude-code-sessions`). Terminal chats count as seen when you switch to that terminal.
- **Quick chat** runs the Claude Code CLI headless (`claude -p --output-format stream-json --resume …`) in the chosen folder, using your login shell's `PATH`. It uses the CLI bundled with the Claude desktop app if there is one.

## Privacy

Everything stays on your Mac, and the app makes no network requests of its own. The hook logs store each event's prompt, working folder and transcript path, never tool inputs or outputs. Logs older than 24 hours are deleted.

## Notches and Macs without one

All sizes come from the screen's real notch (`NSScreen.safeAreaInsets` / `auxiliaryTopLeftArea`), so any notch size works. Without a notch, the same shape hangs from the middle of the menu bar. To try other shapes on your own Mac:

```bash
open ~/Applications/"Notcha.app" --args --simulate-notch=none   # or small, large
```

## Debugging

```bash
NOTCHA_DEBUG=1 ~/Applications/"Notcha.app"/Contents/MacOS/Notcha
```

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Disclaimer

Community project, not affiliated with or endorsed by Anthropic. "Claude" is a trademark of Anthropic.

## License

MIT
