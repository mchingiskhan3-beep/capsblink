# CapsBlink

Turns the MacBook's Caps Lock LED into a status light for Claude Code sessions. Look away from the screen, switch to another app, close the window: the little green light on the keyboard still tells you whether Claude is working or waiting for you.

| Claude is | LED |
|---|---|
| working | pulsing, on the same curve as Claude Code's own PulsingDot |
| waiting on you (a question or a permission prompt) | steady on |
| idle, or no session open | dark |

With several sessions open, the most actionable one wins: waiting beats working.

macOS only. Built and tested on an Apple silicon MacBook with the built-in keyboard.

## Install

You need macOS 14 or newer, the Xcode Command Line Tools (`xcode-select --install`) and `jq` (`brew install jq`).

```bash
git clone https://github.com/mchingiskhan3-beep/capsblink.git
cd capsblink
./install.sh          # files, LED engine, hooks
./install.sh --app    # the same, plus the menu bar app in ~/Applications
```

Restart Claude Code so the hooks load. Undo everything with `./install.sh remove`.

The installer copies the files to `~/.claude/capsblink`, compiles `capsled`, keeps your existing `config` if there is one, and adds its hooks to `~/.claude/settings.json`. The old file is saved as `settings.json.bak`, and hooks from other tools are left alone.

## Hooks

| Claude Code event | Command | LED |
|---|---|---|
| `SessionStart`, `Stop` | `capsblink start idle` | dark |
| `UserPromptSubmit`, `PostToolUse` | `capsblink start work` | pulse |
| `PreToolUse` with matcher `AskUserQuestion`, `Notification`, `PermissionRequest` | `capsblink start ask` | steady on |
| `SessionEnd` | `capsblink stop` | back to the real Caps Lock state |

Two things that cost a lot of debugging:

- `Notification` does not fire for `AskUserQuestion`, so a question needs `PreToolUse` with a matcher. Permission prompts need `PermissionRequest`.
- The session is matched to its `claude` process by executable name (`ps -o comm=`), never by command line. Every shell in the hook's ancestry carries "claude" in its argv from the `~/.claude` path, so argv matching adopts the wrong process and the marker dies the moment the hook returns.

## Parts

- **`capsled`**: the C engine. Talks to the LED over IOKit, renders the states and owns all the timing. Also the diagnostics: `bench`, `curve`, `config`, `scan`.
- **`capsblink`**: the shell glue the hooks call. Registers a session marker keyed to the owning `claude` process, starts and stops the animator, counts sessions.
- **`app/`**: a SwiftUI menu bar app (UI in Russian). Only a control surface: it edits `config`, which the running animator re-reads, so sliders move the live LED.
- **`config`**: the single source of truth, editable by hand. Its comments explain the hardware limits behind each number.

## Hardware limits worth knowing

The LED is one colour and strictly on/off. There is no colour control and no brightness element: every LED usage the keyboard exposes reports `max=1`.

Brightness is therefore synthesised. A write costs about 4 ms (measured; `SetValue` and `SetReport` are identical, async writes fail outright), which caps the LED at about 260 writes per second. PWM would spend two writes per cycle, so the engine runs a 1-bit delta-sigma stream instead: one write per slot, with the quantisation error carried forward. The average brightness is exact at any level, but the stream's own frequency collapses toward both rails. Near black the lit slots are far apart, near full the dark ones are, and either reads as flicker. It peaks around 50%.

That is the whole trade behind `CAPSBLINK_MIN` and `CAPSBLINK_MAX`: a narrow range is smooth but shallow, a wide one is deep but shimmers at the extremes. No setting is both, and no software can fix it, because the ceiling is the transaction latency to the keyboard controller.

The working pulse follows Claude Code's own `PulsingDot`: 1.5 s, ease-in-out (`cubic-bezier(.42, 0, .58, 1)`), peak at mid-cycle.

## Privacy

CapsBlink works fully offline and sends nothing anywhere. From the hook payload it reads only `session_id`; it never sees your prompts, code or keys. It stores the session id and the pid of the `claude` process in `~/.claude/capsblink/sessions/`, and `hooks.log` holds only times and event names.

## Troubleshooting

- `~/.claude/capsblink/capsblink status`: what is registered and whether the animator runs
- `~/.claude/capsblink/capsblink demo`: the working animation for 8 seconds
- `hooks.log`: which hook fired and when
- `error.log`: hook failures (empty is good)
- `capsled config config`: the settings actually in effect

Built with Claude Code. MIT license.
