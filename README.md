# Postframe-NotProton

A [NotProton](https://github.com/NotProtonNot/NotProton) plugin that lets Windows games you play through NotProton
send their frames straight to [Postframe](https://postframe.net), instead of Postframe capturing your screen.

All the frame generation happens in Postframe. This plugin just passes the frames along.

## You need

- Postframe 2.2 or later
- NotProton 1.3 or later
- The game set to **D3DMetal** or **DXMT** in NotProton's Graphics setting

## Setup

**1. Download** `PostframeNotProton-<version>.zip` from [Releases](../../releases) and unzip it.

**2. Put the two files in place.** In Finder, press **⇧⌘G** (Go to Folder), paste each folder path, and drop the
file in. Create the folder if it doesn't exist.

| File | Folder |
|---|---|
| `postframe.conf` | `~/Library/Application Support/notproton/plugins` |
| `PostframeNotProton.dylib` | `~/Library/Application Support/Postframe/NotProton` |

Or in Terminal, from the unzipped folder:

```sh
mkdir -p ~/Library/Application\ Support/notproton/plugins ~/Library/Application\ Support/Postframe/NotProton
cp postframe.conf ~/Library/Application\ Support/notproton/plugins/
cp PostframeNotProton.dylib ~/Library/Application\ Support/Postframe/NotProton/
```

**3. Restart Steam** so NotProton picks up the new plugin.

**4. Turn it on for a game.** In Steam, right-click the game → **Properties → Compatibility**. You'll see a
**Postframe** switch. Turn it on.

- No switch? Check that `postframe.conf` is in the plugins folder, then restart Steam again.
- Says **Not Installed**? The `.dylib` isn't in the right folder.

**5. Play.** Start the game, then start Postframe on it like you normally would. All settings stay in Postframe's
menu bar menu.

To turn it off, flip the switch off and restart the game.

## Is it working?

You should see a 'TAP' with some latency metrics regarding it in the HUD by default if it's on, when postframe is running in the game.

## Tips

- Don't use it with online games that have anti-cheat.
- The chief benefit here is very slightly lower latency, upscaling in fullscreen and thus input is also not adjusted. 

## Build it yourself

```sh
make    # builds build/PostframeNotProton.dylib
```

## License

GPL-3.0-or-later. See [LICENSE](LICENSE). Postframe itself is a separate app and isn't covered by this license.
