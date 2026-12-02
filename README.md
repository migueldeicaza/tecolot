<p align="center">
  <img src="website/public/assets/owl.png" alt="Tecolot owl" width="180">
</p>

<h1 align="center">Tecolot</h1>

<p align="center">
  A high-performance native terminal for macOS, built with SwiftTerm,
  CoreText, and Metal.
</p>

<p align="center">
  <a href="https://tecolot.com/">Website</a>
  · <a href="https://github.com/migueldeicaza/tecolot/releases/latest">Download</a>
  · <a href="https://tecolot.com/#docs">Getting started</a>
  · <a href="https://tecolot.com/#features">Features</a>
  · <a href="https://github.com/migueldeicaza/tecolot/issues">Issues</a>
  · <a href="https://discord.com/invite/rgN3yzHg8G">Discord</a>
</p>

Tecolot combines a high-throughput terminal engine with native macOS behavior
and modern terminal protocols. You get native windows, tabs, menus, panels,
and automation. You also get Unicode text, modern keyboard input, inline
graphics, and automatic shell integration.

The application uses SwiftUI and AppKit around the
[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) terminal engine. It is
designed for people who want a capable terminal that looks and works like a
Mac application.

## Why Tecolot

I have been working on terminal emulators for a few years, first with
XtermSharp, and then SwiftTerm (and before that, a failed attempt in
the Moonlight/Silverlight days) and exposed to the requirements and
challenges from the Gnome era from Zvt and Vte.

While I have maintained the SwiftTerm library for a while, I never
used my own library in practice, other than on La Terminal because I
did not have the time to build the configuration settings that I had
come to love in Apple's Terminal.app.

Then one day my friend Sergi told me "You have to try Warp!" not
having any idea that I had written SwiftTerm.  I was already familiar
with Warp, but it is not really my thing for assorted reasons.  So I
put together Tecolot, bringing some features from Terminal.app that I
really wanted, and some that despite not wanting, I knew from years of
user feedback on Gnome were needed (like the profiles).   

Once I had a baseline of features that was close enough to
Terminal.app, I called it a day: it was suitable for my own uses and I
could dogfood my own library on a daily basis, and I would reap the
fruits of improvements to the library across the board.

And then Rex came into the scene, and boy did they have a nice UI, and
I really wanted it, but I also wanted to keep using my own SwiftTerm
library, so I started adopting various elements of Rex.  So modern
versions of Tecolot now incorporate plenty of Rex features and user
interface elements.

Rex has a nice multiplexor that replaced Tmux, or my own
SwiftTerm/Panes, but it is nicely integrated into their app, and I am
exploring bringing those capabilities as well (it is a bit of a bitter
pill to swallow, as so much work on SwiftTerm has been spent catching
up to Ghostty performance and introducing an additional process kills
some of those benefits).

Tecolot is a MacOS-only app, because that is what I use, and have no
plans to bring it to other platforms.

## What is in Tecolot

- **Native macOS workflow.** Use tab groups, Above or side tabs, split panes, Quick Look, Find,
  Print, the system font panel, Secure Keyboard Entry, AppleScript, and App
  Shortcuts.
- **High-throughput terminal core.** In local `vtebench` tests, Tecolot needed
  15% less combined mean time than a released Ghostty build across 10 shared
  workloads. A newer Ghostty development build was 26% ahead of Tecolot.
- **Visual configuration.** Create profiles in Settings. Configure the shell,
  working directory, environment, font, colors, cursor, opacity, key mappings,
  scrollback, and window behavior without a configuration language.
- **Theme exploration.** Search 141 built-in themes. Browse them in a grid or
  on a visual color map, sort them by color and contrast, and preview them
  before you apply them.
- **Modern terminal support.** Use TrueColor, bidirectional text, the Kitty
  keyboard protocol, mouse reporting, semantic prompts, hyperlinks, and Sixel,
  iTerm2, or Kitty graphics.
- **Restorable groups.** Keep named groups of tabs and splits across launches,
  with window positions, profiles, working directories, and theme overrides.
  Close a window to keep its group in the background, or duplicate a group
  to start fresh shells with the same layout. **Close Group** keeps persistent
  and remote sessions running; **Close Group and End Sessions** ends them too,
  with a warning for busy panes or persistent sessions.
- **Pane cards.** Each pane has a title bar with app icons and split, zoom,
  and close controls. Rounded panes share the window chrome by default; an optional theme gradient or
  desktop blur also extends across the chrome. Use View → **Show Pane Headers** or Settings → Panes
  to hide headers; Right Side and hidden sidebars retain them for window controls. **Pane style**
  independently selects Comfortable or Compact. These settings apply to all windows. When a window is too
  small for the title bars, its panes also use the compact layout.
  Settings → **Panes** groups padding, style, headers and backdrop with an active-pane
  highlight toggle and a color well with opacity. The highlight follows the system
  accent unless overridden, and appears immediately when switching tabs.
- **Tab styles.** Choose Above, Left Side or Right Side, and switch with ⇧⌘S.
  Sidebars list every group, including background and saved groups. Filter,
  collapse, reorder, and move tabs between groups or windows. ⌘/ hides the sidebar.
- **Tab icons.** Program tiles follow pane focus order: up to five in the Above
  fan or three in the sidebar deck. Live activity appears as dots, progress,
  badges and messages, including for background groups.

## Performance

Tecolot uses SwiftTerm's optimized terminal engine and a dedicated render loop
that combines pending screen updates. Metal draws the terminal by default.
This design keeps high-volume output fast without making the interface
unresponsive.

The following results come from local
[`vtebench`](https://github.com/alacritty/vtebench) tests that used the same Mac
and the 12 default workloads.
[Ghostty](https://ghostty.org/docs/about#fast) is a useful reference because it
also targets the high-performance terminal class. It is a demanding baseline,
not an average terminal. The SwiftTerm column is a Release build of
MacTerminal, the SwiftTerm sample app. It uses the same terminal engine and
Metal renderer as Tecolot, at a newer SwiftTerm revision than the current
Tecolot release.

![vtebench mean sample time for SwiftTerm and Ghostty](website/public/assets/vtebench-2026-11-18.svg)

| Workload | SwiftTerm (ms) | Ghostty (ms) | SwiftTerm / Ghostty |
| --- | ---: | ---: | ---: |
| `cursor_motion` | 6.0 | 5.8 | 1.02 |
| `dense_cells` | 4.8 | 4.9 | 0.99 |
| `light_cells` | 3.2 | 3.2 | 1.01 |
| `medium_cells` | 5.2 | 5.2 | 1.00 |
| `scrolling` | 11.4 | 13.3 | 0.86 |
| `scrolling_bottom_region` | 14.9 | 13.0 | 1.15 |
| `scrolling_bottom_small_region` | 14.0 | 12.1 | 1.16 |
| `scrolling_fullscreen` | 3.6 | 5.9 | 0.61 |
| `scrolling_top_region` | 14.4 | 12.6 | 1.14 |
| `scrolling_top_small_region` | 14.0 | 12.0 | 1.16 |
| `sync_medium_cells` | 5.4 | 5.4 | 1.00 |
| `unicode` | 4.0 | 3.7 | 1.07 |
| **Sum** | **101.0** | **97.2** | **1.04** |

Lower values are better. Each value is the mean time for one sample of at
least 1 MiB. Ghostty is faster by 4% on the sum of the suite. SwiftTerm is
faster by 39% on full-screen scrolling and by 14% on plain scrolling. Ghostty
is faster by 14% to 16% on the four scrolling-region workloads and by 7% on
the Unicode workload. The other workloads are equal to within 2%.

Measured on 2026-11-18 on a Mac Studio (M3 Ultra) with macOS 27.2.1, SwiftTerm
`main` at `6ae3d832`, and Ghostty 1.4.1 tip (`542611b3d`). Each terminal used
a window of 100 by 37 cells and SF Mono at 13 points. Each workload ran for
three seconds. The table shows the median of three runs for each terminal.
Suite sums repeat to about 1%. Individual workloads repeat to about 7%, and
some repeat to about 14%. Treat small differences as ties.

These tests measure PTY write and terminal processing throughput. They do not
measure application startup, complete frame latency, or power use.

## Highlights

### Windows, tabs, and panes

- Open multiple native windows and tabs.
- Split a terminal vertically or horizontally.
- Move between panes by order or direction.
- Resize a split by one terminal cell, equalize panes, or zoom one pane.
- Restore window size and position after you restart the application.
- Save and reopen named groups of windows and tabs.

### Profiles and appearance

- Create, duplicate, rename, import, export, and apply profiles.
- Run the login shell or a custom command.
- Set profile-specific environment variables and terminal identity values.
- Configure fonts, cursors, opacity, window titles, scrollback, exit behavior,
  and key mappings.
- Import JSON themes and iTerm2 `.itermcolors` files.
- Edit a copy of any supplied theme.
- Use the built-in Nerd Font Symbols fallback when your selected font does not
  contain a required symbol.

### Text, input, and terminal protocols

- Emulate common VT100 and Xterm behavior, including ANSI and VT500 escape
  sequences.
- Render emoji, combining characters, grapheme clusters, and bidirectional
  Arabic and Hebrew text.
- Use Unicode 18 character-width data, 256 colors, and 24-bit color.
- Use the Kitty keyboard protocol and X10, SGR, UTF-8, or URxvt mouse reports.
- Display Sixel images and images that use the iTerm2 or Kitty graphics
  protocol.
- Use OSC 8 hyperlinks, OSC 52 clipboard access, OSC 133 prompt markers,
  bracketed paste, focus reports, and synchronized output.

### Shell and macOS integration

- Load shell integration automatically for supported Zsh, Fish, Nushell,
  Elvish, and Bash sessions.
- Open a new tab in the current working directory.
- Move to the previous or next semantic shell prompt.
- Select and search terminal text with native macOS controls.
- Export the buffer or the current selection, and print terminal text.
- Receive terminal-bell attention and Dock badge notifications.
- Check for signed updates in the application.

### Rendering and reliability

- Use Metal to render the terminal, with a Core Graphics fallback.
- Keep the interface responsive while the terminal receives large amounts of
  output.
- Reduce graphics work for hidden, occluded, or minimized windows.
- Detect damaged settings data and restore an available backup.

See the [complete feature list](https://tecolot.com/#features) for more detail.

## Install

Tecolot requires **macOS 15.5 or later**.

1. Download the DMG from the
   [latest GitHub release](https://github.com/migueldeicaza/tecolot/releases/latest).
2. Open the DMG.
3. Drag `Tecolot.app` to the Applications folder.
4. Open Tecolot from Applications.

Release builds are signed and notarized. Tecolot can use Sparkle to check for
and install later updates.

Early builds are also available on the **Preview** channel (`Tecolot Preview.app`).
Preview installs alongside Tecolot with a separate icon, settings, session
directory, and update feed so you can test changes without affecting your main
install. Download it from [tecolot.com/#download](https://tecolot.com/#download)
or from **Settings > General > Updates**.

## Get started

Tecolot opens your login shell when it starts. Open **Tecolot > Settings** to
choose a default profile or create a profile for a specific task. New windows
use the default profile. You can also select a profile when you open a window
or tab.

Useful default shortcuts:

| Action | Shortcut |
| --- | --- |
| New window | Command+N |
| New tab | Command+T |
| Split pane vertically | Command+D |
| Split pane horizontally | Command+Shift+D |
| Select the previous or next pane | Command+[ or Command+] |
| Select a pane by direction | Command+Option+Arrow |
| Zoom or restore the selected pane | Command+Shift+Return |
| Go to Group… | Command+K |
| Clear to Start | Control+Command+K |
| Find terminal text | Command+F |
| Open the theme browser | Command+Control+T |

You can change terminal key mappings in each profile. For more setup details,
see the [getting-started guide](https://tecolot.com/#docs).

## Build from source

The known build environment is Xcode 26.x. Continuous integration currently
uses Xcode 26.6. The first build needs internet access to resolve Swift package
dependencies.

Clone the repository and open the project:

```sh
git clone https://github.com/migueldeicaza/tecolot.git
cd tecolot
open Tecolot.xcodeproj
```

Select the `Tecolot` scheme in Xcode, then build and run the application.

You can also build an unsigned debug application from the command line:

```sh
xcodebuild -resolvePackageDependencies \
  -project Tecolot.xcodeproj \
  -scheme Tecolot

xcodebuild build \
  -project Tecolot.xcodeproj \
  -scheme Tecolot \
  -configuration Debug \
  -destination 'platform=macOS' \
  -skipPackagePluginValidation \
  -derivedDataPath ./build \
  CODE_SIGNING_ALLOWED=NO

open ./build/Build/Products/Debug/Tecolot.app
```

Run the test suite with this command:

```sh
xcodebuild test \
  -project Tecolot.xcodeproj \
  -scheme Tecolot \
  -configuration Debug \
  -destination 'platform=macOS' \
  -skipPackagePluginValidation \
  -derivedDataPath ./build \
  CODE_SIGNING_ALLOWED=NO
```

In Settings → Profiles → Advanced, use **Enable OSC 8 links** to control links
set by terminal programs. The setting is on by default. Changes apply to open
terminals. When the setting is off, Tecolot ignores OSC 8 links and can still
detect web addresses in text. Capability reports and the shell environment
use the setting from terminal creation. Open a new terminal to update these
values. Exported profiles store this setting as `linkOsc8`.

## Crash reports

When Tecolot crashes, macOS saves a crash report on your Mac. Tecolot does not
capture crashes itself, and it does not send reports automatically. A report
leaves your Mac only when you submit or export it.

1. Start Tecolot again after the crash. Tecolot shows a notice when macOS has a
   new report.
2. Click **Show Crash Reports**, or open **Tecolot > Settings > Crash
   Reports**.
3. Find the report by its date. Click **Submit…** to send it to the Tecolot
   project on sentry.io. Tecolot asks you to confirm and shows the Sentry ID.
   Include that ID if you open a GitHub issue.
4. You can also click **Export…** to save a copy of the report, or open it in
   Console from the **More actions** menu.

macOS saves reports in `~/Library/Logs/DiagnosticReports/` as
`Tecolot-<date>.ips` files, moves older reports to the `Retired` subfolder,
and removes old reports. Tecolot shows the reports from both folders. Debug
builds have their own bundle identifier and show only their own reports.

**Submit…** does not send the `.ips` file. Tecolot converts the report to a
Sentry event. The event has the exception, the stack of each thread, the thread
names, and the error messages from the crash. It also has the loaded libraries
and the versions of Tecolot and macOS. It does not have register values,
memory, or identifiers of your Mac. Tecolot replaces your home folder path with
`~` in all text. Sentry symbolicates the stacks with the dSYMs that the release
workflow uploads.

**Export…** saves the full macOS report. It also contains register values and
identifiers of your Mac, so share it only if you agree. Debug builds have no
**Submit…** button. To share an exported report instead, attach it to a
[GitHub issue](https://github.com/migueldeicaza/tecolot/issues). GitHub issues
are public. If you do not want the report to be public, ask a maintainer on
[Discord](https://discord.com/invite/rgN3yzHg8G) for a private way to send it.
Each release on GitHub has a `Tecolot-<version>-dSYMs.zip` asset to
symbolicate a report.

## Help and contributions

- Use [GitHub Issues](https://github.com/migueldeicaza/tecolot/issues) for bugs,
  feature requests, and terminal compatibility problems. For a compatibility
  problem, include the command, shell, and steps that reproduce it.
- Use [Discord](https://discord.com/invite/rgN3yzHg8G) for questions and project
  discussion.
- Pull requests are welcome. Build the application and run the test suite
  before you submit a change.
- Maintainers cutting Stable or Preview releases can follow
  [RELEASING.md](RELEASING.md).

## License

Tecolot is available under the [MIT License](LICENSE). See the bundled
[Nerd Font notices](Tecolot/NerdFont/NerdFontResources/THIRD_PARTY_NOTICES.md)
and [shell-integration license](Tecolot/Profiles/Resources/shell-integration/LICENSE)
for third-party attribution.
The [terminal command artwork notices](Tecolot/Profiles/Resources/TerminalBrandNotices/README.txt)
cover the Bun and Git logos used for command icons. Tecolot does not include
the Bun runtime.
