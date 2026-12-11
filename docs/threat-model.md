# Threat model

This is what Pulshade is built to protect, from whom, and what it explicitly does not protect. It is the
document the code and the tests should be read against. It describes intentions and mechanisms; it is not a
claim that every mechanism has been independently verified.

## Assets

- **Message content** — text, photos, videos, voice notes, files, calls, stories, reactions, replies.
- **Account keys** — the seed, the device keys, the ratchet state, the group keys.
- **Social graph** — who talks to whom, who is in which group, who follows which channel.
- **Identity linkage** — which personas, devices and inboxes belong to the same person.
- **Location** — the IP address behind a connection.
- **The fact that an account exists** — including whether a decoy or panic passcode is set.
- **Data after Lock / Detach / Burn** — what remains on the device and on the relay.

## Adversaries

1. **Network observer** (ISP, Wi-Fi, a national firewall). Sees connections, addresses, sizes and timing.
2. **Relay operator** (whoever runs the server, including a compromised one). Sees mailboxes, envelopes,
   request metadata, and can drop, delay, duplicate or reorder mail.
3. **Malicious or curious contact** (someone you chat with). Sends crafted messages, links, files, stories,
   codes; may try to make you open something.
4. **Device thief / someone with the locked or unlocked device**, including a border agent demanding a passcode.
5. **Platform** (Apple). Sees app installs, push tokens, crash reports, App Store identity.
6. **Persona/device correlator.** Tries to tie two identities, two devices or two inboxes together.

## Assumptions

- The device's OS and Secure Enclave are not compromised; iOS Data Protection and the Keychain work.
- Apple's push service (APNs) is honest but *does* see push metadata (see "Out of scope").
- Tor is not broken in real time; Arti is used correctly as built.
- The user's contacts are not all colluding to reconstruct a conversation by comparing what they received.
- Endpoints are not compromised: malware with the unlocked device can read what is on screen.

## Guarantees and the mechanisms behind them

| Promise | Mechanism | Where |
|---|---|---|
| Message content is readable only by the two ends | Double Ratchet with ChaCha20-Poly1305; X25519 + ML-KEM-768 handshake; per-message keys | `Ratchet.swift`, `Handshake.swift`, `Envelope*.swift` |
| No sender identity on the wire | Sealed envelopes; sender bound inside the AEAD, not in the outer header | `EnvelopeCore.swift`, `EnvelopePQ.swift` |
| The relay isn't told who is talking to whom | Random mailbox names, one circuit per persona/inbox, padded envelope sizes (with Tor on; on Fast the relay sees one IP address for all of a phone's personas and inboxes). Timing can still pair mailboxes over time, and a wake-up token ties one phone's mailboxes together (see protocol.md, section 6) | `Relay.swift`, `Tor.swift` |
| The relay can't read profiles, backups or files | Client-side sealing; files sealed with a key that travels only in the E2EE message | `Envelope*.swift`, `Blob.swift` |
| A copied lock file can't be guessed off the device | Argon2id (128 MiB, 8 passes since lock file format 5) per guess, then each slot's key needs the Secure Enclave's answer for that passcode (an OPRF-style point multiplication), so every guess needs this device's chip; the whole file re-sealed with a rotating Keychain key. Without a Secure Enclave, Argon2id alone. Code running on the unlocked device can still guess. The Argon2id run for a guess needs only the salt, which is in the lock file, so it can be done on other computers, many at once; what has to happen on the phone is one Secure Enclave operation per guess, and how fast the chip does those has not been measured. So assume a 6-digit PIN (a million guesses) falls to that; a long passcode with letters is what holds. 6-digit PINs stay allowed, with a suggestion to use a longer passcode | `Vault.swift`, `LockStyle.swift` |
| A phone taken during Detach or Burn holds nothing that opens the account (a Burn's sealed order stays until the relay confirms, 30 days at most, and shows that a Burn happened) | The vault, media and file keys are destroyed (or, for Detach from the lock screen, the lock file's key leaves the Keychain) before any relay request; the relay work runs from memory, and a wipe-due mark makes the next launch finish a wipe cut short | `AppModel.swift` (`wipeDiskFirst`, `detach`, `burn`), `Vault.swift` (`holdFileKeys`) |
| The lock file and data files don't show whether a decoy or panic passcode is set, within the limits listed | Three same-shaped slots, all decrypted on every attempt; always four data files, real or filler, whose Keychain items have one length and were made in one pass; every lock writes all four files and items again, whichever passcode was open. Limits: a decoy holds no other account's keys, so it writes the other files back unchanged, and someone who copies the phone twice can see whether their contents changed in between; filler sizes follow a real file's growth only in the real account's session; a copy taken while Pulshade is open, or after a lock made while the iPhone itself was locked (only the open account's file can be written then), shows which file was in use. The media pool's count and size still show roughly how much media the device keeps | `Vault.swift`, `FileKeys.swift` |
| Old messages don't open after a compromise | Forward secrecy via the ratchet and removal of skipped keys | `Ratchet.swift` |
| Out-of-order, duplicated and lost mail is survivable | Skipped-key cache, replay rejection, chunked PQ exchange | `Ratchet.swift`, `DeliveryChaosTests.swift` |
| Crafted codes, links and files are meant not to crash the app | Bounds-checked parsers; fuzz-style, crash-only tests (they show no crash was found, not that none exists) | `ParserFuzzTests.swift`, `Wire.swift`, `ChatLinks.swift` |
| A wrong key for a @handle doesn't go unnoticed | The relay's name record: a hash tree of handle-to-key with a signed chain of its fingerprints, one published change per link; every lookup is proved against it, the app follows every link from the last it saw and looks for its own names among the changes, friends compare signed fingerprints, and outside witnesses (once configured) sign only one version of the record | `NameRecord.swift` |
| The app writes no logs | No logging calls in the app; sealed storage only. (The relay prints start-up and error lines without addresses or mailboxes; its code is not published) | whole tree |

## Out of scope (and why)

- **APNs.** Apple sees that a device received a push. The payload carries nothing about the message (a fixed text
  and a random one-time code), but the token and timing are visible to Apple, and Apple can tell a call from a message.
  A wake-up leaves the relay a random few seconds after the mail that caused it (longer for a group and for a
  stranger's request), which blurs the timing and does not hide it. Push stops when notifications are turned off (there is no separate switch); the app documents this rather than claiming otherwise.
- **Traffic analysis by a global observer.** Sizes are padded and, with Tor on, Tor hides the address, but timing and
  volume can still say "someone is active".
- **A compromised endpoint.** Malware, a keylogger or someone reading an unlocked screen is outside the
  cryptographic guarantees. Decoy/panic passcodes address coercion, not live compromise.
- **A modified client or relay.** Running a build you changed may weaken every guarantee here.
- **Contacts keeping what you sent them.** The protocol cannot unsend what the other end already has.
- **A timer that ends while the phone is fully locked or Pulshade is closed.** The message is removed the next time
  the app is opened, not at the moment the timer ends. Someone who has both the phone and its passcode before then
  can still read it.
- **A timed message nobody opens.** On the receiving device the timer starts when the chat is opened and the message
  seen, as in other messengers. Until then it stays in that device's sealed vault, however short the timer.
- **Group mail waiting on the relay.** A group's sealed posts stay there for the group's holding time (1 to 7 days);
  an unsend or a Burn removes them from members' phones, not from the relay before then.
- **The app switcher's picture with "Hide in app switcher" off.** iOS keeps a picture of the screen as it was when
  Pulshade left it, in the app switcher and on the phone's disk, and keeps it after Pulshade locks. Pulshade covers
  itself when it locks in the background, but cannot make iOS take a new picture. With the switch on (the default) the
  picture is of a solid cover.
- **Keys in a device backup.** Vault files are left out of iCloud and Finder backups, and their Keychain keys are
  bound to this device. Whether an older Keychain key can come back from an encrypted backup restored to the same
  device has not been tested; it would also need the old file's bytes from the flash and the passcode.
- **A swapped @handle is detected, not prevented.** Every change to a name is a signed, public link in the record,
  so a swap shows to the name's owner (whose phone reads every change) and to anyone on the same record. No outside
  witnesses are configured yet. Until they are, a relay that can tell one device from another (on Fast it sees the IP
  address) could keep a separate record for that device; that is found only when a friend's fingerprint is compared.
  Someone who trusts a looked-up name at once, has no friends on Pulshade to compare with, and never checks a safety
  number can still be misled.
- **The record of name changes is public.** It holds hashes, not names or keys, but anyone who guesses a handle can
  see the days on which it changed owner, for good, and names claimed in one sitting sit side by side in it.
- **The relay's own build.** The server is not published, so its behaviour is not independently checkable.
  That is a verifiability gap, not an assumption that it is malicious.

## What would falsify a guarantee

Each promise above should have a test that fails if the mechanism is removed. The delivery-chaos suite and the
parser fuzz suite are the first of those. The remaining ones — vault/Keychain behaviour on a real device, relay
metadata, push behaviour — need either a device test or an external reviewer, and are listed in
[security-assurance.md](security-assurance.md).
