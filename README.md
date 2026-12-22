# Pulshade

End-to-end encrypted messaging for iPhone, with Tor built in. No phone number, no email, no username.

Built by Zeekz.

> **Pulshade hasn't had an independent security audit yet.** Its encryption is our own code following published
> designs. Until it's been audited, please don't rely on it where your safety depends on it.

## What it does

- **Nothing to sign up with.** Your account is a set of keys made on your device. A recovery code is the only way
  back in.
- **Tor, built in.** With Tor on, everything goes through Tor to Pulshade's onion server, so the
  server never learns your IP address. Nothing to install. The app asks at the start: Fast is set for you (quicker, but
  the server sees your IP address) and Tor is one tap away, with what each gives and gives up said first.
- **End-to-end encrypted, with post-quantum protection.** Every chat uses a Double Ratchet (the design Signal uses),
  started with a handshake that mixes X25519 and ML-KEM-768 and refreshed with new post-quantum keys as you chat.
  In a one-to-one chat nothing you say is signed, so a message can't be proven to anyone else (a group post is signed
  with a key made for that group alone).
- **Personas and burners.** Separate identities, and throwaway ones that destroy themselves on a timer. With Tor on
  they can't be tied together by address; on Fast they share your IP address.
- **One-time chats.** A chat for a single conversation, shared by QR code, link or a 20-digit code you read out.
- **Decoy and panic passcodes.** One opens a harmless empty account; the other quietly destroys the real one.
- **Lock, Detach and Burn.** Lock the app; detach this device with one tap, which wipes it at once and keeps your
  profile, contacts and groups in an encrypted backup that only your recovery code opens (never your chats); or burn it:
  the phone is wiped at once and the server is ordered to erase what it holds for the account (what a Burn can't
  take back is listed in [How Pulshade works](docs/how-it-works.md)).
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
  don't carry their sender. While notifications are on (the default) the server also keeps your phone's Apple device
  token with the mailboxes it wakes, which ties those mailboxes to one phone.
- **Not where you are, with Tor on.** Over Tor the server sees a made-up address for each connection, and each persona
  and inbox has its own circuit, so they can't be linked by address. On Fast the server sees your IP address (it
  doesn't log it) and could tie your personas together by it.
- **Nothing for long.** One-to-one envelopes are deleted once collected, or after 30 days (so a phone that was off for a holiday still gets everything; a mailbox no phone has collected from yet, such as a new invite's, keeps mail for 2 days); group mail stays, sealed, for up to 7 days whoever has read it. While they wait they are written, sealed, to the server's disk, in segment files that each have a key of their own (those keys sit in an index sealed with the server's storage key, which is kept in memory), and Pulshade's server keeps no second copy of them in memory, so a restart, crash or reboot doesn't lose them. A segment with nothing left waiting in it has its key forgotten and is overwritten and deleted at once; one that still holds other people's waiting mail is rewritten without the collected mail once at least half of it has been collected.
  Files you send (up to 100 MB) are the one other thing the server keeps on disk besides that journal, profiles and backups: sealed on your
  phone with a key that only travels inside the end-to-end encrypted message, sealed again by the server, erased the
  moment the message is deleted (the server's key for it is destroyed), once everyone it was sent to has it and the sending phone has said so (one-to-one chats), or after 30 days (7 in groups). Bigger photos and voice notes go the same way. A phone only ever holds a
  received file in memory.
  The server and the web server in front of it keep no request log. Your encrypted backup (profile, contacts, groups and settings; never messages or chat keys) is saved again as things change and erased 180
  days after its last save, so a detached account's waits at most that long for its recovery code. Turn it off in
  Settings and it's erased at once.

The full design, from the key derivations to the decoy passcode's disk layout, is in
[How Pulshade works](docs/how-it-works.md).

## Requirements

An iPhone with iOS 26 or later.

## Building from source

The app's code is open so anyone can check what the app does. The server's code is not published, so what this page
says about the server can't be checked from the code. A build you make yourself is for reading, testing and auditing:
the official app only ever talks to Pulshade's servers.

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

Pulshade (the app and its Tor bridge, not the server) is open source under the [MIT License](LICENSE). You can use,
study, change and share it, as long as you keep the copyright and license notice.
Bundled third-party code keeps its own license (`tor/vendor/sysinfo` is MIT).

The license covers the code, not the name: a build or fork you run yourself must use its own servers and a name of
its own, not "Pulshade".

Copyright © 2026 Zeekz.
