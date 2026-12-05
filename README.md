# Pulshade

Anonymous, end-to-end encrypted messaging for iPhone. No phone number, no email, no username.

Built by Zeekz.

> **Pulshade hasn't had an independent security audit yet.** Its encryption is our own code following published
> designs. Until it's been audited, please don't rely on it where your safety depends on it.

## What it does

- **Nothing to sign up with.** Your account is a set of keys made on your device. A recovery code is the only way
  back in.
- **Tor, built in and on by default.** With Tor on, everything goes through Tor to Pulshade's onion server, so the
  server never learns your IP address. Nothing to install. Fast is there if you choose it, and the app tells you first
  what it gives away.
- **End-to-end encrypted, with post-quantum protection.** Every chat uses a Double Ratchet (the design Signal uses),
  started with a handshake that mixes X25519 and ML-KEM-768 and refreshed with new post-quantum keys as you chat.
  Nothing you say is signed, so a message can't be proven to anyone else.
- **Personas and burners.** Separate identities, and throwaway ones that destroy themselves on a timer. With Tor on
  they can't be tied together by address; on Fast they share your IP address.
- **One-time chats.** A chat for a single conversation, shared by QR code, link or a 20-digit code you read out.
- **Decoy and panic passcodes.** One opens a harmless empty account; the other quietly destroys the real one.
- **Lock, Detach and Burn.** Lock the app; detach this device with one tap, which wipes it at once and keeps your
  profile, contacts and groups in a sealed backup that only your recovery code opens (never your chats); or burn it
  everywhere, as if it never existed.
- **The rest of a messenger.** Groups, channels, broadcasts, voice notes, calls, reactions, replies, disappearing
  messages, and in-person verification (Pulse check). Stories you choose the audience and length of,
  can edit after posting, and see who viewed, with the views encrypted like messages.

## What the server sees

Pulshade runs its own servers, and the official app talks to no other server apart from the few listed under "Outside
the app" in the [Privacy Policy](docs/privacy-policy.md). They're built to know as little as possible:

- **Not what you say.** Messages, calls, profiles and backups are encrypted on your device, and the server only
  passes on sealed envelopes, padded to a few set sizes. (A public @handle is the exception, by choice: its name and
  picture are there for anyone to look up.)
- **Not who you are.** There are no accounts on the server, only mailboxes named by random numbers, and envelopes
  don't carry their sender.
- **Not where you are, with Tor on.** Over Tor the server sees a made-up address for each connection, and each persona
  and inbox has its own circuit, so they can't be linked by address. On Fast the server sees your IP address (it
  doesn't log it) and could tie your personas together by it.
- **Nothing for long.** Envelopes are deleted once collected, or after 30 days (so a phone that was off for a holiday still gets everything). While they wait they are written, sealed, to the server's disk (every record sealed with a key the server keeps only in memory), and the server keeps no second copy of them in memory, so a restart, crash or reboot doesn't lose them. Collected mail is overwritten and removed within minutes.
  Files you send (up to 100 MB) are the one other thing the server keeps on disk besides that journal, profiles and backups: sealed on your
  phone with a key that only travels inside the end-to-end encrypted message, sealed again by the server, erased the
  moment the message is deleted (the server's key for it is destroyed) or after 30 days (7 in groups). A phone only ever holds a
  received file in memory.
  The relay and the web server in front of it keep no request log. Your sealed backup (profile, contacts, groups and settings; never messages or chat keys) is saved again as things change and erased 180
  days after its last save, so a detached account's waits at most that long for its recovery code. Turn it off in
  Settings and it's erased at once.

The full design, from the key derivations to the decoy passcode's disk layout, is in
[How Pulshade works](docs/how-it-works.md).

## Requirements

An iPhone with iOS 26 or later.

## Building from source

The code is open so anyone can check what the app and the server do. A build you make yourself is for reading,
testing and auditing: the official app only ever talks to Pulshade's servers.

You'll need Xcode, Rust (`rustup`), Go and, for the iPhone, [XcodeGen](https://github.com/yonaskolb/XcodeGen). The first
build compiles Tor ([Arti](https://gitlab.torproject.org/tpo/core/arti)) and its bridge transports (Snowflake and
webtunnel, from Tor Project's [lyrebird](https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/lyrebird)),
which takes a few minutes.

```bash
./scripts/install-iphone.sh       # builds a development build and installs it on a plugged-in iPhone
```

```bash
swift test                        # the tests that run on their own, no server needed
./scripts/fuzz.sh 60              # mutates the parsers for a minute under AddressSanitizer
```

The app is in `Sources/Pulshade` (an iPhone app; the Swift package also builds it on a Mac so the tests can run there) and the Tor
bridge in `tor/`. The server is not published.

## Security

Found a vulnerability? Please report it privately, not in a public issue: see [SECURITY.md](SECURITY.md).

## License

Pulshade (the apps and the Tor bridge) is open source under the [MIT License](LICENSE). You can use,
study, change and share it, as long as you keep the copyright and license notice.
Bundled third-party code keeps its own license (`tor/vendor/sysinfo` is MIT).

The license covers the code, not the name: a build or fork you run yourself must use its own servers and a name of
its own, not "Pulshade".

Copyright © 2026 Zeekz.
