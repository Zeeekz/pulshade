# Pulshade FAQ

Short answers to common questions. For the full design, see [How Pulshade works](how-it-works.md); for what we keep,
see the [Privacy Policy](privacy-policy.md).

**Contents:** [General](#general) · [Getting started](#getting-started) · [Privacy and anonymity](#privacy-and-anonymity) ·
[Friends and chats](#friends-and-chats) · [Groups, channels and stories](#groups-channels-and-stories) ·
[Files and media](#files-and-media) · [Passcodes, Lock, Detach and Burn](#passcodes-lock-detach-and-burn) ·
[Recovery and devices](#recovery-and-devices) · [Network](#network) ·
[Notifications](#notifications) · [Handles and extras](#handles-and-extras) ·
[Reporting and safety](#reporting-and-safety)

## General

**What is Pulshade?**
An end-to-end encrypted messenger for iPhone. There is no phone number, email address or username
to sign up with. The first time you open it you choose how it connects: privately through Tor, built in, or Fast.

**Who is it for?**
Anyone who wants to talk without handing over who they are. It has not had an independent security audit yet, so
please don't rely on it where your safety depends on it.

**What do I need to run it?**
An iPhone with iOS 26 or later.

**Is it free? Do you show ads?**
Yes, it's free, on the App Store for iPhone (not in France or mainland China). No ads, no analytics and no tracking, in the app or on the server. We don't sell or share your information.

**Who makes it?**
Zeekz. The app is open source under the MIT License, so anyone can check what it does. The server is not published, so
what we say about the server can't be checked from its code.

**Where do I download it?**
From the App Store. Wherever you download from can see your IP address and
what you download, as with any app. See the Privacy Policy, "Outside the app".

## Getting started

**Do I need a phone number or email?**
No. Your account is a set of keys made on your device, and you give us nothing that identifies you. (On Fast the server
does see your IP address; see below.)

**What is the recovery code?**
The only way back into your account if you lose the device or forget the passcode. We never see it and can't
recover it for you, so keep it somewhere safe and private. It is never offered for copying inside the app.

**What is the passcode for?**
It seals your account on the device. You can also use Face ID or Touch ID, except while a decoy or panic passcode is set.

**Can I try it without committing?**
Yes. One-time chats use a throwaway identity for both sides and end after the time you choose, and personas can be
set to destroy themselves on a timer.

## Privacy and anonymity

**Can Pulshade read my messages?**
No. Messages, calls, files, profiles and backups are encrypted on your device before they leave it, and the server only
passes on sealed envelopes.

**What does the server know about me?**
That a sealed envelope arrived at a random mailbox, when, and roughly how large. It has no accounts, no names, no
contacts, no sender on envelopes and no request logs. On Tor it doesn't see your IP address either. On Fast it does,
while you're connected, but doesn't write it down. While notifications are on (the default) it also keeps your phone's
Apple device token with the mailboxes it wakes, so it can tell those mailboxes belong to one phone. A @handle, if you
claim one, is public.

**Does the server log my IP address?**
No. There is no request log, the web proxy in front of it keeps no access log, and rate limits keep only a hash of your
address that is thrown away every hour (after a day for the limits that count by the day). On Fast your address is still in the server's memory while you're connected,
and in principle a server could match who sent a message with who collected it; ours doesn't record that, but if it
matters, use Tor.

**Is anything on the server readable?**
Nothing private. Messages, files and backups are sealed on phones before they arrive. What you publish (a @handle, its
profile, the collectibles a key holds) is readable by design. The server's own records and keys (wake-up tokens among
them) are sealed with a key it keeps in memory, not on its disk, so a copy of the disk holds nothing that can be
opened; whoever controls the running server could read that key from memory. A new server's key is on its disk until
we move it into memory.

**Does it protect against quantum computers?**
Chats start with a handshake that mixes X25519 and ML-KEM-768, and new post-quantum secrets are mixed in as you chat
(about every 6 to 10 messages of a back-and-forth conversation).

**Can someone prove I said something?**
Not in a one-to-one chat: nothing you say there is signed, so a message can't be shown to a third party as coming from
you. A group post is signed with a key made for that group alone, so members can show it came from that key.

**What are personas?**
Separate identities with their own keys, mailboxes, contacts and chats. With Tor on the server can't tie them to each
other by address, because each connects over its own circuit (timing is not hidden). On Fast they share your IP address, so the server could tie them together.
Burners are personas that destroy themselves on a timer.

**Do you read my address book?**
Never. You add friends by scanning a code or sharing a link, so there is nothing to match or upload.

## Friends and chats

**How do I add a friend?**
Open **Add a friend** (on the empty chat list, in New chat, or on the Me tab). There are three ways, and none needs the
other person to have a username:

- **In person:** one of you shows the QR code, the other scans it.
- **From a distance:** send your invite link in any other app, or paste theirs. Each code works for one person.
- **By username:** if they chose one, type it and tap Message. Your chat opens at once; on their phone it waits under
  Message requests until they reply (or, if they take requests from contacts only, until they accept). Tap Add to
  contacts instead if you want them in your contacts too.

A one-time chat can also be started with a 20-digit code you read out loud.

**Do I need a username?**
No. Without one, only people you give your code or link to can reach you, and everything else works the same:
chats, groups, calls and stories. A username only adds a way to be found by people who know it.

**How do I know I'm talking to the right person?**
Use Pulse check. Both of you see the same 60 digits (30 worked out from each person's own keys), ten emoji, colours and
QR code. Scan their screen, or check all 60 digits match: then nobody is in the middle. The emoji are only a quick look.

**What are disappearing messages?**
A chat can have a timer, from 30 seconds to 30 days; when it ends, each message disappears from every device. It works only as far as the other
device plays fair.

**Can I unsend a message?**
Yes, by deleting it. It disappears from your phone at once, and your app tells your friend's app and the server. In a
one-to-one chat you can delete your friend's messages for both of you as well, and they can delete yours. An app that
hasn't been updated keeps its own messages.

**Can I send voice notes and make calls?**
Yes. Voice notes are recorded and played from memory, never a file, and calls are set up through the same encrypted
channel.

**Why are some messages "waiting"?**
Unread messages wait, sealed on the server's disk, until your friend's phone collects them, or for 30 days at most (mail to a phone in use waits
at least a week even if the server is full; mail to someone whose phone has never collected any from you, 2 days). A
restart, crash or reboot of the server doesn't lose them. Until your friend's phone confirms it has a message, yours
quietly sends it again now and then, for as long as the server would keep it.

**What are link previews?**
Off by default. When on, the sender's device builds the preview and sends it inside the encrypted message.

## Groups, channels and stories

**What is the difference between a group, a channel and a broadcast?**
A group is a conversation among members. A channel is for posting to followers. A broadcast sends one message to
several people individually. Groups and channels post each message once, sealed, into a mailbox the members share; a
broadcast sends a sealed copy to each person. Someone newly added to a group or channel gets its last 100 messages from
the admin who added them, each checked against its author's key; disappearing messages and ones marked not to be passed
on are never included, and someone added back after being in it gets nothing.

**Who can see my story?**
Only the audience you choose, for the length you choose. You can edit it after posting, see who viewed it (the views
are encrypted like messages) and delete it. A story you delete or that expires is gone from every unmodified app.

**Do I keep my friends' stories if I Detach and log back in?**
Yes, for the ones still up, as long as your friend's app is on a recent version. Stories live only on your device, like
chats: a friend's story reaches you once, as an encrypted message, and Detach wipes it with the rest of the device. The
encrypted backup never holds stories, so nothing is kept on the server for you. Instead, when you log back in your app asks
each friend to send you the stories they still have up, to the people each one is shared with, and they arrive again as
soon as the new chat keys are ready. A friend on an older version ignores the request, so you see only what they post
next. Your own stories are cleared by Detach, and ones that have run out are gone for good.

A story a friend posts *while you are logged out* arrives the same way after you are back, because it is sent again; you
don't lose it. Other mail sent in that time is lost, since the backup holds no chat keys.

## Files and media

**How big can a file be?**
Up to 100 MB. Chat videos are up to 30 seconds.

**Does the server keep my files?**
Briefly, and only sealed. A file is encrypted on your phone, uploaded, sealed again by the server, and erased when you
delete the message or after 30 days at most (7 in groups). In a one-to-one chat it usually goes sooner: once the other
person's phone has it and yours has told the server nobody else is waiting for it, which it does at a random moment in the
six hours after sending, or when you next open Pulshade. Bigger photos and voice notes are kept the same way.

**Does the app save the files I receive?**
No. They open from memory. Tap "Save a copy" if you want to keep one. Saving a picture from a chat adds it to Photos;
Pulshade can only add to your library, never read it.

**Why does the camera or microphone ask for permission?**
The camera scans codes and takes photos and videos for chats and stories, and the microphone records voice notes,
videos and calls. Both are encrypted on your phone first, and camera frames are never saved.

## Passcodes, Lock, Detach and Burn

**What are Lock, Detach and Burn?**
All three are on the Burn tab.
- **Lock** closes the vault. Everything stays on the device, encrypted.
- **Detach** wipes this device at once. Your profile, contacts and groups come back with the recovery code. Chats on
  this device are gone for good.
- **Burn** deletes the account: the phone is wiped at once and the server is ordered to erase what it holds for it. It
  can't be undone. What a Burn can't take back is listed in [How Pulshade works](how-it-works.md).

**What are decoy and panic passcodes?**
The decoy passcode opens a separate, harmless, empty account. The panic passcode quietly destroys the real account and
opens an empty one. The disk doesn't show whether either is set up.

**What if I'm offline when I Burn?**
Your phone is wiped at once regardless. It keeps a signed order and sends it again until the server confirms, then
tells you.

## Recovery and devices

**I lost my phone. What now?**
Install Pulshade on a new device and use your recovery code. Your profile, handles, contacts, groups, personas and
settings come back from the backup. Chats don't: they never leave your phone.

**What is the backup?**
A copy of your profile, contacts, groups, personas and settings (never the messages or any chat keys), encrypted
with a key only your recovery code makes. After you log back in the app opens new chat keys with each contact, so mail
sent while you were logged out can't be opened. We can't open it or link it to you. It is on by default and erased when you switch it off in Settings, Burn,
or 180 days after its last save.

**Can I use Pulshade on several devices?**
No. An account lives on one iPhone at a time. To move it to a new phone, use your recovery code there: your profile,
contacts and groups come back, but not your chats. If you linked devices on an older build, one of those used in the
last month keeps the account once they've updated, and the others are signed out and wiped.

**What happens to my chats if I Detach?**
The people you chat with are told to clear their one-to-one chat with you (they keep you as a contact). If you are
offline, they are told when the account is next recovered. A message of theirs that hadn't reached you yet stays on
their phone and is sent again once you've recovered your account.

In a group, what others said while you were gone comes back too, and sometimes up to an hour from before. It needs their
Pulshade to have been open.

**Can I message everyone straight away after I log back in?**
Your contacts and groups are there at once, but each chat starts with fresh keys. A friend's Pulshade has to be open
once to answer before your messages reach them; until then the chat says it is setting up new keys.

## Network

**How does Pulshade connect?**
The first time you open the app you choose Tor or Fast. Tor is built in, with nothing to install, and hides your IP
address from the server. Fast skips it and is quicker, but the server then sees your IP address (it doesn't log it).

**Can I change it later?**
Yes, in Settings → Network. Turning Tor off is for speed, and the app explains first: the server then sees your IP address and your personas
could be tied together by it.

**My network blocks Tor.**
Turn on bridges in Settings → Network → Bridges. Without bridges, your network can see you use Tor, though not that it
is Pulshade.

**How can I see what the server sees?**
Settings → Network → Anonymity Report shows the address the server sees for you.

## Notifications

**Why don't I get messages when the app is closed?**
While notifications are on (the default), the server wakes your locked phone through Apple for new
messages and friend requests; turn notifications off in Settings → Notifications and messages arrive only while the
app is open. Apple learns your phone was woken, and when, though never what was said. Turn notifications off if you
need the strongest anonymity.

**What do notifications show?**
Only "New message" unless you choose otherwise, because the system stores notification text outside Pulshade's
encryption.

## Handles and extras

**What is a username (@handle)?**
An optional public name you can claim per persona, so people can look you up. Its name and picture are public by
your choice. A username you let go of is held for a while so nobody takes it straight away.

**What are announcements?**
Notes from the operator, delivered to a read-only chat from Pulshade. Nobody can reply to them.

## Reporting and safety

**How do I report something?**
Use the report option on the thing you want to report. The report is sealed so only Pulshade Admin can read it, and it
is sent from a throwaway key. It carries your handle only if you add it.

**Can you read or moderate private chats?**
No, and we can't. We can act on what is public, such as handles and public profiles.

**I found a security problem.**
Please report it privately, not in a public issue. See [SECURITY.md](../SECURITY.md).

**Something here is wrong or missing.**
This page is written to match the app and the code; if it doesn't, the code and
[How Pulshade works](how-it-works.md) are what count. Tell us at support@pulshade.com.
