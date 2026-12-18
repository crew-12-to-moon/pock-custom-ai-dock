# Pock Custom AI Dock

Two Touch Bar widgets for [Pock](https://github.com/pock/pock):

- **AI Dock**: an animated robot on your Touch Bar. Tap it to open a panel that shows your Claude and ChatGPT plan usage, picks models, and opens new chats.
- **Focus**: a Pomodoro timer with its own full-screen Focus panel. The AI Dock robot reacts to your focus sessions.

Both are plain Swift, built with the Xcode Command Line Tools. You don't need Xcode or PockKit.

![The robot in each mood](docs/images/robot-moods.png)

---

## AI Dock

The dock shows only a small robot, so it takes up very little room. Tap it and the AI panel fills the Touch Bar. **EXIT** returns you to your normal dock.

![AI panel](docs/images/ai-panel.png)

| Key | What it does |
|---|---|
| Claude / ChatGPT icon | Opens the app or brings it to the front (• means it's running) |
| Claude gauge | 5-hour and weekly plan usage, time until the reset, and today's Claude Code tokens. **Tap to refresh** the numbers right away |
| ChatGPT gauge | Plan limits read from the Codex app's local logs |
| MODEL ▾ | Pick a model. The widget clicks through the app's model menu for you |
| + NEW | Opens a new chat (⌘N) |

### The robot

<img src="docs/images/robot.gif" width="230" alt="Robot animation">

The robot's eyes look around and blink. Its mood follows what's happening:

| Mood | When |
|---|---|
| Focusing (determined orange eyes, chin progress bar) | A Focus session is running |
| On a break (lilac, content) | A Focus break is running |
| Asleep (Zzz) | No keyboard or mouse input for 3 minutes |
| Worried (sweat drop) | CPU above 85% for a few seconds |
| Happy (`^ ^`, hops) | A focus session ends, or a build passes (see below) |
| Build failed (`> <`) | A build fails |

The small light on its forehead shows your Claude usage: green normally, amber at 70% or more, flashing red at 90% or more.

**Build reactions.** Have your build send a signal and the robot reacts:

```bash
make && notifyutil -p aidock.build.ok || notifyutil -p aidock.build.fail
```

---

## Focus

![Focus button](docs/images/focus-button.png)

The dock button shows a progress ring and the time left. Tap it to open the Focus panel:

![Focus panel](docs/images/focus-screen.png)

- **Status**: countdown, session number, and when it ends. Tap to start, pause or resume
- **▶ / ❚❚**, **+5** (add 5 minutes), **▶|** (skip to the next phase), **■** (stop)
- **FOCUS 15 / 25 / 45 / 60**: focus length
- **BREAK**: tap to cycle the short break between 5, 10 and 15 minutes. Every 4th break is a 15-minute long break
- **Today**: sessions done against your daily goal (tap to change it), plus total focus time
- **🔊** turns the chimes on or off. **AUTO** starts the next focus session by itself after a break

The timer keeps running when the panel is closed, and it survives Pock restarting.

---

## Install

You need **Pock 0.9** (the Touch Bar version) on a Mac with a Touch Bar.

```bash
git clone https://github.com/crew-12-to-moon/pock-custom-ai-dock.git
cd pock-custom-ai-dock
./build.sh                      # builds build/AI Dock.pock and build/Focus.pock
```

1. Quit Pock.
2. Copy `build/AI Dock.pock` and `build/Focus.pock` into `~/Library/Application Support/Pock/Widgets/`.
3. Open Pock and add **AI Dock** and **Focus** to your Touch Bar in Pock's widget customisation.

### Live Claude usage from the Claude CLI (recommended)

If you use the [Claude CLI](https://docs.claude.com/en/docs/claude-code) (Claude Code), it can feed the widget the same plan usage shown on Claude's Usage screen, after every reply:

```bash
cp extras/aidock-statusline.py ~/.claude/
```

Then add this to `~/.claude/settings.json`:

```json
"statusLine": { "type": "command", "command": "/usr/bin/python3 ~/.claude/aidock-statusline.py" }
```

The script saves only the rate limits and prints nothing. If you already have a status line, call the script from yours and pass it the same input.

**Permissions.** Model switching needs Accessibility. macOS asks the first time you use them, or you can add Pock in *System Settings → Privacy & Security → Accessibility*.

To build it yourself you need the Command Line Tools (`xcode-select --install`). The script builds a universal binary (Apple silicon and Intel) and signs it locally (ad-hoc).

---

## Settings

Change settings with `defaults write`, then restart Pock.

**AI Dock** (`io.github.crew-12-to-moon.aidock`)

```bash
defaults write io.github.crew-12-to-moon.aidock ClaudeModels  -array "Opus" "Sonnet" "Haiku"
defaults write io.github.crew-12-to-moon.aidock ChatGPTModels -array "Auto" "Instant" "Thinking" "Pro"
defaults write io.github.crew-12-to-moon.aidock UsePlanUsage -bool NO     # never read the Keychain or call the usage endpoint
defaults write io.github.crew-12-to-moon.aidock RefreshSeconds -int 300
defaults write io.github.crew-12-to-moon.aidock SleepAfterSeconds -float 180
```

**Focus** (`io.github.crew-12-to-moon.focus`)

```bash
defaults write io.github.crew-12-to-moon.focus FocusMinutes -float 25
defaults write io.github.crew-12-to-moon.focus BreakMinutes -float 5
defaults write io.github.crew-12-to-moon.focus LongBreakMinutes -float 15
defaults write io.github.crew-12-to-moon.focus LongBreakEvery -int 4
defaults write io.github.crew-12-to-moon.focus DailyGoal -int 8
defaults write io.github.crew-12-to-moon.focus Sound -bool YES
defaults write io.github.crew-12-to-moon.focus AutoStart -bool NO
```

---

## Where the usage numbers come from

The widgets never send your data anywhere except the one request below.

- **Claude plan usage** comes from, in order:
  1. **The Claude CLI status line** (see above): live while you use the CLI.
  2. **Anthropic's usage endpoint**, called with the login token the Claude CLI keeps in your Keychain. The token is read on your Mac and used for this request only. The endpoint isn't officially documented and is rate limited, so the widget spaces requests out and backs off when asked. Tapping the gauge checks right away. The CLI renews the token, so this works best if you run the CLI now and then.
  3. **Claude desktop's own usage history**: a local file it updates whenever you open its Usage screen.

  Numbers older than a few minutes are marked `~` and show an `AGE`.
- **ChatGPT plan usage** comes from the rate-limit records the Codex app writes to `~/.codex/sessions`, so it's only as fresh as your last Codex session.
- **CODE tokens** are added up from Claude Code's local logs in `~/.claude/projects`.

Turn the network request off entirely with `UsePlanUsage -bool NO`.

## Known limits

- Model switching drives the apps' menus through Accessibility. If Claude or ChatGPT redesigns them, it may stop working until the widget is updated.
- If the gauge says `token expired: run claude CLI`, run `claude` once: only the CLI renews its Keychain login.
- The Touch Bar panels are shown with Pock's own helper. If you rename `Pock.app`, the widget falls back to a private Touch Bar API.

## Credits

Built for [Pock](https://github.com/pock/pock). Not affiliated with Anthropic, OpenAI or the Pock project. Claude and ChatGPT are trademarks of their respective owners.

Released under the [MIT License](LICENSE).
