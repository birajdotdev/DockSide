# Dockside

A menu bar app that gives the macOS Dock Ubuntu-style "intellihide": the Dock
stays visible until a window needs its space (filled, maximized, or dragged
over it) and comes back when none does. Filled windows extend to the bottom
edge with no gap.

## Build

    scripts/build-app.sh            # builds build/Dockside.app
    scripts/build-app.sh --install  # also installs to ~/Applications, launches it, opens at login

Needs Accessibility permission (System Settings › Privacy & Security ›
Accessibility). Builds are signed with the self-signed "Dockside Dev" identity
if it's in the login keychain, so the permission survives rebuilds.

## How it avoids the second jump

macOS fits a window above a visible Dock at the moment the window appears. So
the Dock is hidden *before* that moment wherever there's an earlier signal: an
app starting to launch, a mouse-down on a Dock icon, the Fill shortcut
(fn+Control+F). Otherwise a filled window is stretched first and the Dock hidden
second. Reopening a hidden or minimized app with Cmd-Tab or Spotlight gives no
early signal, so those windows are stretched the moment they're reported
(during their fade-in) rather than after a settle delay.

The Dock is toggled with the private `CoreDockSetAutoHideEnabled` (~1 ms; the
AppleScript route took 3–290 ms).

## Your Dock setting

Dockside drives "Automatically hide and show the Dock" while it runs. It saves
your own setting at launch and puts it back when it quits, is turned off, or is
killed with SIGTERM; after a crash, the next launch still restores the saved
value. If the Dock ever stops responding to the setting (System Settings'
switch does nothing either), `killall Dock` fixes it.

## Debugging

    defaults write local.dockside.Dockside TracePath /tmp/dockside.log
    defaults delete local.dockside.Dockside TracePath
