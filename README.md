<p align="center">
  <img src="docs/images/icon.png" width="112" alt="Isle app icon">
</p>

<h1 align="center">Isle</h1>

<p align="center">
  Turns the MacBook notch into a place for your music, calendar, clipboard, terminal and more.
</p>

<p align="center">
  <img src="docs/images/media.png" width="688" alt="Isle open below the notch, showing the current song with playback controls">
</p>

Move the pointer to the notch and Isle opens. Move away and it closes. While something is playing or a timer is running, a small version stays visible on either side of the notch.

On a Mac without a notch, Isle sits at the top centre of the screen.

## What it does

| | |
|---|---|
| <img src="docs/images/calendar.png" alt="Calendar tab"> | <img src="docs/images/stats.png" alt="Stats tab"> |
| **Calendar.** Events and reminders for the day you pick. Click one to open it in Calendar or Reminders. | **Stats.** CPU, GPU, memory, battery, disk and network, with a detailed view for CPU, GPU, memory and network. |
| <img src="docs/images/clipboard.png" alt="Clipboard tab"> | <img src="docs/images/timer.png" alt="Timer tab"> |
| **Clipboard.** The last 30 things you copied: text, images and files. Click one to copy it again. | **Timer.** Drag the ruler to set a time, or pick a preset. |
| <img src="docs/images/airdrop.png" alt="AirDrop tab"> | <img src="docs/images/terminal.png" alt="Terminal tab"> |
| **AirDrop.** Drag files to the notch to send them. | **Terminal.** Run quick zsh commands with your own shell environment. |

**Media** shows what's playing in Music, Spotify, browsers and other apps that report to macOS as a media player. Next and previous are greyed out when the app doesn't support them.

## Using it

| Action | How |
|---|---|
| Open | Move the pointer to the notch, or press <kbd>⌃</kbd><kbd>⌥</kbd><kbd>I</kbd> |
| Change tab | Click an icon, or swipe sideways with two fingers (in Calendar and Timer, swiping moves the date or time) |
| Keep it open | Click the pin |
| Stop a terminal command | <kbd>⌃</kbd><kbd>C</kbd> |
| Earlier terminal commands | <kbd>↑</kbd> and <kbd>↓</kbd> |

The menu bar icon has the settings: launch at login, sounds, haptics, and optional CPU, GPU, memory and network icons in the menu bar.

### Mirror the timer to the Clock app

macOS doesn't let apps control Clock timers directly, so this goes through Shortcuts:

1. In Shortcuts, create a shortcut named exactly `Isle Timer`.
2. Add the **Start Timer** action and set its duration to the shortcut's input, in minutes.
3. Turn on **Mirror Timer to Clock App** in Isle's menu.

## Install

Isle needs macOS 14.6 or later. This is an early version that has only been tried on one Apple silicon Mac so far.

1. Download `Isle-1.0.zip` from the [v1.0 release](https://github.com/abhi181003/Isle/releases/tag/v1.0) and unzip it.
2. Move Isle to your Applications folder and open it. macOS blocks it, because the app isn't notarized by Apple.
3. Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.

You only do this once per version. After an update, macOS may also ask again for permissions such as Calendar.

If you would rather not run a downloaded app, build it yourself.

## Build it

Isle was last built with Xcode 27.3.

```sh
git clone https://github.com/abhi181003/Isle.git
cd Isle
open Isle.xcodeproj
```

In Xcode, select the **Isle** target, choose your own team under **Signing & Capabilities**, then press <kbd>⌘</kbd><kbd>R</kbd>. Xcode downloads the one dependency by itself.

## Permissions

Isle works without any of these. You only lose the feature that needs it.

| Permission | Used for |
|---|---|
| Calendars and Reminders | The Calendar tab |
| Notifications | Telling you when a timer ends |
| Automation (Music, Spotify) | Artwork, and playback when macOS doesn't provide it |

## Privacy

- There is no account, analytics or tracking.
- Clipboard history stays in memory and is gone when Isle quits. Items marked private by password managers are skipped.
- When a player doesn't supply a cover, Isle sends the song title and artist to Apple's iTunes Search to find one. Covers from Spotify and posters from Stremio are downloaded from the addresses those apps provide.
- For Stremio, Isle reads its Continue Watching list on your Mac to show the title and position. It never changes it.

## Known limits

- The terminal is for commands that run and finish. Programs that need a full terminal or ask for input, such as `vim`, `top` or `sudo`, won't work.
- Stremio can be played and paused, but not skipped or scrubbed. Its time is an estimate based on the position it last saved.
- Isle uses private macOS features to read what's playing. A macOS update could break this, and it means Isle can't go on the App Store.

## Project layout

| Folder | Contents |
|---|---|
| `Isle/App` | App startup, the notch window, hover handling, shared state |
| `Isle/UI` | The tabs and the notch shape |
| `Isle/Services` | Media, calendar, clipboard, terminal, timer, AirDrop and system stats |

## Credits

Now-playing information comes through [mediaremote-adapter](https://github.com/ejbills/mediaremote-adapter). Its license is in [ThirdPartyLicenses.txt](Isle/Resources/ThirdPartyLicenses.txt).

## License

[MIT](LICENSE)
