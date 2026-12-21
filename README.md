# Clipboard Sync (MacMod's tool)

A tool for [MacMod's](https://github.com/Tcord360/MacMods): copy on your Mac and paste on your Android phone, and the other way around. The phone's half is part of the [DropDroid](https://github.com/Tcord360/PhotoSync) Android app.

- **Text and pictures**, including screenshots. A single picture copied in Finder works too.
- **Straight from one device to the other** over your own Wi-Fi or your phone's hotspot, encrypted. Nothing goes through a server.
- **Catches up:** a phone that was away gets the last thing you copied if it's back within 10 minutes.
- **Passwords stay put:** what a password manager marks as private isn't sent (you can change that in Settings).

## Set up

1. In MacMod's, open Settings › Clipboard Sync and click **Pair a Phone**.
2. In DropDroid on the phone, tap **Set up clipboard sync** and choose your Mac.
3. Both show a 6-digit code. If it's the same, confirm on both.

**Mac to phone** works right away. **Phone to Mac** needs one more step, because Android doesn't let apps see the clipboard in the background:

- **By itself:** turn on *DropDroid: send what I copy* under Accessibility on the phone. It notices when you tap Copy, then sends the clipboard.
- **By hand:** *Send to Mac* in the menu of selected text, the *Send clipboard* tile in Quick Settings, or the button in the notification.

## Protocol

TCP, port 8766 (or a free one), advertised over Bonjour as `_macclip._tcp`. Every message is a 4-byte big-endian length and then that many bytes.

**Pairing** (plain JSON; only while the Mac has *Pair a Phone* open):

| From | Message |
|---|---|
| phone | `{"t":"pair","v":1,"id","name","c"}`, with `c` = SHA-256(`macclip-commit` ‖ phone key ‖ phone nonce) |
| Mac | `{"t":"pair-key","id","name","pk","n"}` |
| phone | `{"t":"pair-open","pk","n"}`; the Mac checks it against `c` |

Keys are P-256 public keys (65 bytes, uncompressed). The code is the first 8 bytes of SHA-256(`macclip-sas` ‖ phone key ‖ Mac key ‖ phone nonce ‖ Mac nonce), modulo 1,000,000. The paired key is HKDF-SHA256 of the shared secret, with SHA-256(phone key ‖ Mac key ‖ phone nonce ‖ Mac nonce) as salt and `macclip-pair` as info. Both then send an encrypted `{"t":"confirm"}` once their person agrees.

**Every connection after that:** phone `{"t":"hello","v":1,"id","n"}`, Mac `{"t":"hello-ok","n"}` or `{"t":"error","code"}`. From there on messages are AES-256-GCM. Keys: HKDF-SHA256 of the paired key, both nonces as salt, info `macclip p2m` or `macclip m2p`. Nonce: 4 zero bytes and an 8-byte counter per direction. Inside: a 4-byte JSON length, the JSON, then the raw text or picture.

| Message | |
|---|---|
| `ready` | first message from both sides |
| `clip` | `id`, `kind` (`text` or `image`), `mime`, `age` in ms; content follows |
| `ack` | `id` of a clip that arrived |
| `ping`, `pong` | every 25 seconds while the phone is awake |

## Building and testing

`macmod/build_module.sh` builds `build/macmod/ClipboardSync.macmod.zip` and `module.json`. On every push to `main`, GitHub Actions tests it with a stand-in phone (`testing/`), builds it and publishes both to the `macmod` release, where MacMod's picks it up.
