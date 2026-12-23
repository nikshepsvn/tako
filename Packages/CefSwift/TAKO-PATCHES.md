# Tako's changes to vendored CefSwift

Upstream: https://github.com/Rajaniraiyn/CefSwift at `59cad64e124b8efdb6b2ee811963097bb6e689e8`.
Dropped: Examples, Tests, Plugins, the `cef-helper` target and docs (Tako bundles CEF with
`scripts/embed-cef.sh` and has its own helper target).

## Idle message pump (`CefMessagePump.swift`, `CefRuntime.swift`, browser factories)

Upstream polls `cef_do_message_loop_work()` at 30 Hz for as long as CEF is initialized, which
can't be undone because CEF can't be shut down and restarted in one process. The patch keeps
30 Hz while any browser exists or is being created, and after `CefRuntime.idleGrace` (10 s)
with none drops to a 1 s poll with 20% timer tolerance. Requests CEF makes through
`on_schedule_message_pump_work` are still honored right away (immediate work runs at once;
delayed work is clamped to the current poll interval). `CefRuntime.isPumpIdle` reports the state.

## Windowed browsers close completely (`BrowserClient.swift`, `do_close`)

Upstream returns false from `do_close`, which for a windowed browser makes CEF send
`performClose:` to the top-level window: in Tako that is the app's main window, which doesn't
close, so every closed pane left a half-closed browser behind (its page in `/json/list`, its
renderer, and a registered browser that kept the pump at 30 Hz). The patch returns true and
removes CEF's view from its superview, whose dealloc destroys the browser (`on_before_close`
then fires as usual). Browsers without a native view (OSR) still return false.

## How a load ended (`CefBrowserDelegate.swift`, `BrowserClient.swift`, `CefWebViewModel.swift`)

Upstream drops the main frame's HTTP status and keeps no record of a failed load in the view
model. The patch adds the delegate call `didFinishLoad url httpStatus` and `CefWebViewModel.lastLoad`
(address, HTTP status or error), so Tako can tell an agent which page really loaded, or why not.

## Fenced profiles (`CefFence.swift`, `CefProfile.swift`, `CefBrowser.swift`)

For browsers driven by something trusted less than the user (agents on cloud boxes). The patch adds
`CefProfile.fenced(proxyPort:)`: an in-memory profile whose every connection goes through one SOCKS5
proxy on this Mac, loopback included, which also looks up its names; with no WebRTC around it, no
clipboard, no printing, none of the user's certificates, and nothing but the web's own schemes (`file:` and `chrome:` are cancelled where requests
start). The rules are preferences of the request context, so `prepare()` must return true first. A
profile that wasn't prepared, or whose rules didn't take, gives no context and no browser is created.

## What a page may ask of the user (`CefWebViewModel.swift`, `BrowserClient.swift`, `CefBrowserDelegate.swift`)

Adds hooks to the view model for navigations and page dialogs (`onNavigationDecision`, `onJSDialog`)
and `showsFileDialogs`, which answers a page's file chooser with "cancelled" (`browserMayShowFileDialog`).
Unset, everything is as upstream.

## The pump finishes its work, and says when it can't (`CefMessagePump.swift`, `CefRuntime.swift`)

`cef_do_message_loop_work()` stops after 10 ms and doesn't ask to go on, so with work left over
upstream waits for the next poll: Chromium got about a third of the time it needed, and one page
logging every frame held up every other page for half a second. The patch goes on right after the
app's run loop had its turn. `CefRuntime.watchQueue` puts a task in Chromium's UI queue about eight
times a second while browsers exist and reports how long it waits; Tako's `FloodGuard` uses it.

## Console messages nobody reads (`CefBrowserDelegate.swift`, `BrowserClient.swift`, `CefWebViewModel.swift`)

Upstream copies every console message into Swift strings and lets CEF write it to its log. With
`wantsConsoleMessages` false (a view model without `onConsoleMessage`) neither happens. DevTools, and so
agents' tools, still get every message.

## Loading from an error page (`CefWebViewModel.swift`)

`load(_:)` skips the address in `url`. After a failed load that is often the page before it, since Chromium
tells no address for its error page: going back there did nothing. With `showsError` it loads.

## A page whose process is gone (`CefWebViewModel.swift`)

`CefWebViewModel.terminated` holds why the renderer went away until the next load starts.

## A browser in another process (`CefBrowserControl.swift`, `CefMetalHostView*.swift`, `CefWebViewModel.swift`, `SurfacePort.c`)

Tako runs cloud agents' browsers in a process of their own, which paints offscreen and hands the
pictures over. `CefBrowserControl` is what a view and a view model need of a browser; `CefBrowser`
is one, and so is Tako's stand-in for a page over there. `CefMetalHostView(remote:)` shows such a page
with the same input, IME and menus, but without drag and drop, raw touches or an accessibility tree.
`CefWebViewModel.mirror…` takes over the page's state. `SurfacePort` sends an `IOSurface` from one
process to the other over a Mach port and says which process each came from.

## Offscreen browsers (`CefBrowser.swift`, `CefBrowserDelegate.swift`, `CefMetalHostView.swift`, `CefContextMenu.swift`)

- `CefBrowserOptions.hostDrivesFrames = false` lets Chromium keep the time (`external_begin_frame_enabled`
  off), at `frameRate`: upstream asks for 60 frames a second even of a page that stands still.
- As with windowed ones, no browser is created when the profile asked for gives no context, and a
  fenced profile's rules hold (`isFenced`).
- A page changes the cursor only while the mouse is over it, and a closed dropdown leaves no picture.
  One of a page in another process is cut off at its view (`clipsToBounds`).
- Text from an input method arrives: CEF drops the whole call when it isn't given a range to replace,
  which upstream left out, so dead keys, Japanese and emoji did nothing.
- `sendKeyDown(_:commands:)` passes on what macOS makes of a Command or Control key (Command-Left, Control-K),
  over DevTools, as CEF's own call has no place for it; upstream did nothing there and beeped.
- `createOSRBrowser` takes the first address as text. Before macOS 26 a `URL` writes `about:blank#x` as
  `about:blank%23x`, which is another page.
- `CefBrowser.onCreated`: what is asked of an offscreen browser before is lost.
- `CefMenuModel.isEnabled(at:)`; menu entries that can't be chosen are grey.

## An executable outside its app (`CefConfiguration.swift`, `CefRuntime.swift`)

`CefConfiguration.mainBundlePath` passes CEF's `main_bundle_path` on.
