# Privacy Policy

Last updated: 24 December 2026

Pulshade is made by Zeekz ("we", "us"). This policy says what Pulshade does with information. It is written to match
how the app and server really work, which you can check for the app in its open source code (the server's code is not
published) and in [How Pulshade works](how-it-works.md).

## The short version

We can't read your messages, and we don't know who you are. You don't give us a phone number, email address or name
to use Pulshade, and over Tor the server never sees your IP address. We don't sell data, show ads or track you.

## What is stored on our servers

**Everything private is encrypted, on our servers and on your phone.** We take every precaution we can for your
privacy: every message has its own fresh key, sizes are padded, there are no accounts or phone numbers, the server keeps
no log of requests, and what is stored is sealed so we can't read it. Everything we store is encrypted so that we can't
read it, public because you chose to make it public, or one of the server's own working records in the table below
(the wake-up token, for example), which are sealed with the server's own key (all but one, which the table names). Even the server's own files are sealed,
with a key that is kept in its memory, not on its disk (a new server's key is on its disk until we move it). Here is every kind of thing, in plain words:

| What | Where it is kept | How long | Can we read it? |
| --- | --- | --- | --- |
| **Messages** (text, receipts, calls' set-up, typing and "online" signals) | The server's disk, sealed in segments that each have a key of their own (the server keeps no second copy of messages in its memory) | Until the other person's phone collects it, or 30 days (if the server runs short of room, messages that have waited more than a week go first). A mailbox no phone has ever collected from, such as a new invite's, keeps mail for 2 days, or half a day if made-up mailboxes are filling the server. When it is collected, the key of any segment with nothing else waiting in it is forgotten and its file is overwritten and deleted at once; a segment that still holds someone else's waiting mail is rewritten without the collected mail once at least half of it is collected mail. Messages in a group are different: they stay, sealed, for up to 7 days whoever has read them | No. Sealed on your phone with keys only you and they have. |
| **Files, chat videos, and bigger photos and voice notes you send** (files up to 100 MB; videos a few MB; photos and voice notes over about 48 KB) | The server's disk, in pieces | Erased when you delete the message, or after 30 days at most (7 days in groups; if the server runs short of room, files older than a week go first). In a one-to-one chat it usually goes sooner: once the other person's phone has it and your own Pulshade has done its part, as explained below the table | No. Sealed on your phone with a key that travels only inside the encrypted message, and sealed a second time by the server with a key of its own. Its name and type are inside the encrypted message, so we don't even know those. |
| **Video stories, and photo stories over about 48 KB** (up to a few MB) | The server's disk, one copy for everyone | Until the story's timer runs out (then overwritten and erased), or sooner if you delete the story | No. The same two layers of encryption. |
| **Backup** (profile, contacts, groups and settings; never chats themselves or the keys for any chat, so mail sent while you were logged out can't be opened afterwards; a friend's app from 1.1.2 on sends again what hadn't reached you) | The server's disk | Until you switch it off, Burn, or 180 days without an update | No. Sealed with a key only your recovery code makes. |
| **Spare keys** (up to three per friend, so a friend who logs back in or whose keys need mending can write to you straight away) | The server's disk, in the sealed-backup store | One-time ones erased by your friend when they use one, all of them by you when you remove that friend; otherwise replaced every 5 to 10 days, and 180 days without an update at most | No. Only you and that friend can work out where it is or open it, and it holds no message. |
| **Group link previews** (one per join link an admin makes) | The server's disk, in the sealed-backup store | Rewritten while the link is in use; erased when the link is reset or deleted; 180 days without an update at most | No. Only people who have the link can find or open it. It holds the group's name, picture, description and size, which anyone with the link can see. |
| **Public @handle and profile** (only if you choose one) | The server's disk | Until you let it go. The server also keeps a public record of every change to a handle (claimed, moved to another key, let go), as hashes and not as the name or key, and that record is kept for good | Yes, it is public by your choice. Anyone who guesses a handle can see the days on which it changed owner. |
| **Recent changes to @handles** (claimed, let go, burned, taken down, banned and the like) | The server's disk, sealed with its own key, and a sealed copy on our own computer | 90 days | Yes, only us: the handle, what happened and when (for a burn, only the day). Not whose it was. |
| **What was done about abuse** (banned handles and accounts, and a note of each step taken) | The server's disk (the lists sealed; the note of what someone helping us did is not), and our own computer | Bans until they are lifted; the notes may be kept longer | Yes, only us: the handle or account key and the step taken, never what a report said. |
| **Collectibles you hold** | The server's disk | Until you let them go or Burn | They're not secret: the item, its number and the key that holds it. |
| **Collectible gifts waiting to be opened** | The server's disk | Until opened or taken back, 30 days at most | The item, its number and a hash of the gift's one-time code; not who sent it or who it's for. A server that logged requests could match the opening to the sending and so link the two collector keys; ours keeps no such log. |
| **The server's own records and keys** (handle directory, held handles, moderation lists, announcements, the collectibles list and records; its push, onion and collectible-signing keys) | The server's disk | While the service runs | Only the server, which needs them to work. Sealed with its storage key, which is held in the server's memory and on our own computer, not on the server's disk; after a reboot the server stays locked until we unlock it. A new server's key is on its disk until we move it into memory, and a deleted copy can survive on a disk, so the server can seal everything again with a new key that was never on the disk. The admin password is kept only as a hash. |
| **Wake-up token** (while notifications are on, which is the default) | The server's memory, and a sealed file on its disk | While notifications are on (gone within seconds of turning them off; dropped after 30 days without a renewal) | It is your phone's device token, kept with the mailboxes it wakes you for (your chats, your groups and your @handle's request mailbox), and when it runs out, to the hour, with the alert tone you picked and, for calls, a call token. Whoever runs or seizes the server can see which mailboxes belong to one phone, and which phones read one group. |
| **Short-lived notes** | The server's memory only | Which messages have reached a phone: up to 7 days, as a code the sender's app made up, so it can show "delivered". One-time codes of wake-ups: 15 minutes. Mailboxes closed by a Burn: 30 days. Request counts: an hour, or a day for daily limits | They name no person, message or address. |
| **Which mailboxes have been collected from** (so made-up mailboxes can't fill the server) | The server's memory, and a sealed file on its disk | 12 weeks after your phone last fetched from it | A mailbox id with roughly how much has been collected from it, the day it was first used (for its first week only) and the week it was last used. No name, address or message. |

Text, and photos and voice notes up to about 48 KB, travel inside the encrypted message itself, so they wait like any
message: sealed on the server's disk, until collected. Bigger photos and voice notes are sealed on your phone and uploaded
the way a file is, and are kept and erased like the files and chat videos in the table. The encrypted message then carries
the key, with a tiny preview of the photo or the length and waveform of the voice note. A friend on an older version still
gets them inside the message.

A file in a one-to-one chat is erased from the server once two things have happened: the other person's phone has it, and
the phone that sent it has told the server that nobody else is waiting for it. It does the second at a random moment in the
six hours after sending, or when Pulshade is next open on it, so that the server can't count how many people a file
went to. If the sender doesn't open Pulshade again, the file stays, sealed, for 30 days at most. Your phone does not keep received files:
you open it once, from memory, and "Save a copy" is how you keep it. Photos, voice notes and chat videos are kept in your chat.

Your phone keeps what you receive in memory and in its own encrypted vault. A file someone sends you is fetched into
your phone's memory when you open it and is never written to the phone's disk by Pulshade, unless you choose
"Save a copy".

When you delete something you sent (by deleting the message), it disappears from your phone straight away, your app
tells the server in the same moment, and the server erases it on the spot: the piece files are overwritten with random bytes and removed, and the key the server sealed them with is
destroyed, so even a stray copy left on a solid-state disk can't be opened. If your phone can't reach the server at
that moment, it tries again until it does. A file nobody deletes is erased after at most 30 days (7 days in groups). Detach, the panic
passcode and Burn also erase your files from the server. All three wipe your phone at once and send the erase
requests in the same moment without waiting (on an account's only device; if your phone is offline then, the server
forgets the files within 30 days at most). Burn goes further: see below.

What the server can still see about a file, as with any message: that something was uploaded, its size rounded up to
a step (from build 22 files are padded, so the server sees roughly how big, not the exact size), when it was uploaded and
when each copy was collected, and, if you connect without Tor, your IP address while you do. It can't see what it is,
what it's called or who it is for, and from build 22 its list of collectors always has the same shape, so it doesn't say
how many people it went to. A picture you send as a file goes without its hidden details (where and when it was taken,
the camera), and any file goes under a plain name such as "photo.jpg" unless you choose to send its own; documents and
videos can carry details of their own that Pulshade can't remove, and the app says so before they go.

## What we collect

**Account information: none.** Pulshade has no sign-up. Your account is a set of keys made on your device. We never
see your recovery code, your passcode, your keys or your contacts.

**Messages and calls.** These are encrypted on your device before they leave it. Our server only passes on sealed
envelopes, padded to a few fixed sizes. We can't read them. Envelopes wait on the server's disk, sealed in segment files that each have a key of their own (the keys are kept in a file sealed with the server's storage key, which is kept in its memory, not on its disk). They are deleted once collected (the file that held them is overwritten and removed at once, or, if it still holds someone else's waiting mail, rewritten without the collected mail once at least half of it is collected mail) or after 30 days (2 days in a mailbox no phone has ever collected from), and are not logged.

**Files.** A file you send is encrypted on your device in pieces, with a fresh key that is sent only inside the
end-to-end encrypted message, and uploaded once to our server, which seals it again and keeps it on its disk until
you delete the message, everyone it was for has it (see above) or 30 days pass (7 days in groups). We can't open it. See "What is stored on our servers" above.

**Public handles and profiles (only if you choose them).** If you claim a public @handle, its name, your picture and
banner and the key it belongs to are stored on our server so anyone can look it up. This is public by your choice.
A handle you let go of is held for a while so nobody else can take it straight away; a burned account's handles are
retired and no longer tied to anyone. So that the server can't quietly hand out a different key for a handle, it keeps a
signed, public record of every change to every handle, and the app checks each lookup against it. The record holds hashes, not
names or keys, but it is kept for good: anyone who guesses a handle can see the days on which it changed owner, also after you
let it go. Apart from that record, which anyone can check, the server keeps a list for us of what happened to each handle in the last 90 days, by
name and time but not by whom, to help with abuse and disputes over names. It isn't public.

**Backup (on by default, switch in Settings).** So that Detaching a device can be instant, the app keeps an
encrypted copy of your profile, contacts, groups, personas and settings on the server, saved again a few minutes
after they change, so your recovery code can restore it. We can't open it, and it isn't tied to your account on the
server. It is deleted when you switch the backup off or Burn, and 180 days after it was last saved if the app never
saves it again (for instance after a Detach). Chats are never included. The server sees when it was saved and its
rough size, and, if you connect without Tor, your IP address during the upload, as with any connection.

**Group join links.** An admin can make a link that lets people join a group without being anyone's contact. The
group's name, picture, description and number of members are kept, sealed, in the sealed-backup store, at a place
worked out from the link; anyone who has the link can find and read them. The server can't without the link, which reaches it only when a
link is opened in a browser or previewed by another app; it keeps no logs of that. Asking to join sends
one sealed message to the group's admins, from a key you use only in that group, with your name and picture as the group
will see them and an optional note. It waits, sealed, for an admin's answer for up to a week. The admins' answer comes
back the same way. Your account is never named.

**Spare keys.** After you log back in (Detach and your recovery code), or when the keys of a chat need mending, the app
needs new keys with that friend. So that you don't have to wait for them to open Pulshade, each friend's app leaves up
to three spare keys for you on the server ahead of time, and yours leaves the same for each of them. It's kept in the sealed-backup store, at a place only the
two of you can work out, sealed with a key only the two of you can make, and every spare is the same size. The server
can't open it or tell whose it is. Each one is written and read on its own connection, at random times, so the server
can't easily tie the spares of one person together, but it does see when a spare is written, read or erased, and if
you connect without Tor, your IP address during that request. Two of the spares are used once: the server hands
one out and erases it in the same step, so two of a friend's devices can't both use it. The third is only used when those are gone, and can be used more than once until it's replaced.
Removing a friend erases yours for them. Otherwise each is replaced every 5 to 10 days, and one nobody updates
(after a Burn, say) is erased after 180 days; it is no use to anyone without your keys.

**Reports.** If you report something, the report is sealed so that only Pulshade Admin can read it. It is sent from a
throwaway key and carries your handle only if you add it. It says who is reported (their account key, name and handle), the
reason and what you wrote. It waits, sealed, on the server until we pick it up (30 days at most) and is then kept, sealed, on
our own computer for up to 90 days, or a month after it is dealt with. Older ones are erased when our tool is running or
next opened. If someone helps us with reports, the list is shared with them, sealed, through the server.

**Network information.** Over Tor, the server sees a made-up address for each connection, not your IP address. If you
connect on Fast (set at the start unless you choose Tor, and changeable in Settings), the server sees your IP address and roughly where you are, and your personas could be tied
together by it. To limit abuse, the server counts requests per sender using a hash of the address with a salt that is
replaced every hour (once a day for limits that count by the day). It never keeps the address itself: there is no request log, and the web proxy in front of the
server keeps no access log. On Fast your address is still in the server's memory while you're connected, and a server
could in principle match the address that sent a message with the one that collected it. Ours doesn't record that, but
on Fast you are trusting us not to; Tor removes the need.

**What the server can see about traffic.** It can see that a sealed envelope arrived at a random mailbox, when, and
how large (within a few set sizes). It can't see who sent it, who you are behind Tor, or what is inside. Over Tor the app
spreads what it does over separate connections (each chat's mailboxes over a few, each group, each delivery receipt and
each file on their own), moves to new mailboxes every week and waits a random 1 to 5 seconds before saying a message
arrived, so the server can't simply read off who talks to whom. It can still try to match them up from timing over a
long time, as any server that carries both ends can, and the wake-up token above links the mailboxes of one phone.

**Your phone's address book: never.** Pulshade doesn't ask for your contacts and doesn't read them. You add friends
by scanning a code or sharing a link, so there is no phone-number matching and nothing to upload.

**Camera, microphone and photos.** The camera scans codes and takes photos and videos for chats and stories, and the
microphone records voice notes, videos and calls. Both are encrypted on your phone before they leave it, and camera
frames are never saved. Pulshade can only add pictures to your photo library when you choose "Save", and never reads it.

**Disappearing messages.** If a chat has a timer, each message is removed from each device when its timer ends there: on
the other person's phone the timer starts when they open the chat and see the message, and a phone that is locked or has
Pulshade closed removes it the next time Pulshade is opened. A
timer is a promise made by the apps, not by the law of physics: a friend could still screenshot or copy a message before
it goes.

## Why we handle this information

We handle only what is needed to carry your sealed messages and files, keep the backup you switch on and show the
public handles people choose to publish, and to keep the service safe from abuse (the hourly-salted
request counts, the list of handle changes and the reports above). We have no other purpose for it, and no use for it in advertising or profiling.

## Who may see it

- **Other Pulshade users** see what you send them and what you make public (your handle, picture and banner).
- **The people who run the server and the network it sits on** can see the same traffic facts as any server: that a
  sealed envelope arrived, when, and how large, plus your IP address if you connect without Tor.
- **Hosting.** The server runs on a rented server. The company that rents it can see the machine's network traffic and
  could take it offline. Its disk holds nothing readable, because the key that opens the server's files is kept in memory, not
  stored there (a new server's key is on its disk until we move it, as the table says). Like anyone who controls a running computer, the host could in principle read its memory, which is why
  everything personal is sealed on your phone first.
- **Law enforcement and other legal requests.** We can only hand over what we hold, and what we hold is sealed,
  public or one of the server's own records, as the table above shows. We have no message content, no account identity, no phone numbers or emails, no
  contact lists and no request logs to give. If a lawful order arrives we will review it, answer it only as far as the
  law requires, and tell the person it concerns whenever we are allowed to and can reach them.
- **Nobody else.** We don't sell, rent or share your information with advertisers or data brokers.

## What we don't do

- We don't sell, rent or share your information.
- We don't use advertising, analytics or tracking, in the app or on the server.
- We don't build profiles of you. Over Tor we can't link your personas to each other by address; on Fast they connect from the same
  IP address, which we don't record.
- We don't ask for your phone number, email address, name or contacts.
- The app has no connection to any analytics or advertising service. What it does connect to besides Pulshade's server is
  listed under "Outside the app" below: Apple's push service, the sites behind link previews you turn on, the
  addresses of the Snowflake bridge if you choose it, and any link you tap, which opens in your browser.

## Outside the app

- Wherever you download Pulshade from, such as the App Store, sees your IP address and what you download. These
  services have their own policies.
- While notifications are on (the default; you can turn them off in Settings → Notifications), Pulshade
  wakes your locked phone for new messages and friend requests. The app asks Apple's push service for a device token,
  outside Tor, and notifications go through Apple's service: Apple sees your device token and when a notification is
  delivered, never message contents, and Pulshade's server keeps your token, in memory and in a sealed file on its
  disk, linked to your mailboxes (including your public @handle's request mailbox, if you have one) while
  notifications are on. Pulshade recommends turning notifications off if you need the strongest anonymity.
- On Fast, when Apple wakes your locked phone, Pulshade's helper connects to our server directly and hands back a
  one-time code from that wake-up, so your friend sees "delivered". It holds no keys and says nothing about the message.
  It never runs with Tor on. You can turn it off in Settings → Notifications ("Confirm delivery when locked").
- Link previews are off by default. When you turn them on, your device fetches the page you link to (and its picture)
  from that site directly, so the site sees that fetch. With Tor on, or for an onion link, no preview is made at all. The people you send
  the preview to never contact it.
- If you choose the Snowflake bridge, the app reaches the bridge through a content-delivery network's front and uses
  public STUN servers to set up the connection, and those see your IP address (Tor itself still carries your traffic).
- A link you tap in a message opens in your browser or another app, which has its own policy.
- Your phone may keep its own records of notifications and app use, which we can't control. By default,
  notifications say only "New message".

## Your choices and rights

- **Lock, Detach and Burn** on the Burn tab control what stays on your device and the server. Burn deletes your account
  everywhere, and it can't be undone. It wipes your phone at once, whether or not you are connected. At the same
  time it sends the server an order, signed on your phone, to erase your encrypted backup, retire your @handles, take back
  any sealed messages you sent that are still waiting for friends to collect, erase your files and empty and close your
  mailboxes. If the server can't be reached, your phone keeps that order, sealed, and tries again a minute later, then
  every hour while Pulshade is open, until the server confirms, and then deletes it; a message tells you when it is done.
  The order can erase things but can't open anything: it holds the codes of the mailboxes it still has to clear, which
  could collect sealed messages still waiting there but not open them. Until it is deleted (at most 30 days), someone who examines the
  phone can tell that an account was burned on it, and see the mailbox codes it still has to clear (not names or
  messages); the Burn screen says so. Messages already collected by a friend's phone can't be taken
  back, though an up-to-date Pulshade on their side forgets you and everything you sent.
- Because we hold no account details about you, we usually can't tell which data is yours. For a public handle, contact
  us at support@pulshade.com and we'll act on what we can verify.
- **If you live in the EU, UK or a similar region**, you may have rights to access, correct and delete your data,
  to move it, to restrict or object to how it is used, and to complain to your data-protection authority. We can't
  look up what we can't link to you, and the above is what we hold. The tools that answer most of these are already in
  the app: you can see and edit your own profile, turn the backup off, and Burn erases what we hold for you (except the public record of handle changes, our 90-day list of them, reports and bans, and group posts still waiting, which run out within 7 days). For a
  public handle, ask us as above.
- **How long things are kept**, in one place: messages up to 30 days, sealed on the server's disk (2 days in a mailbox never collected from);
  files, and bigger photos and voice notes, up to 30 days (7 in groups); the backup
  until you switch it off or Burn, or 180 days after its last update; handles until you let them go; the list of changes to handles, 90 days (the
  public record of them, as hashes, for good); reports up to 90 days after we pick them up;
  the wake-up token while notifications are on; and request counts for an hour (a day for daily limits). Nothing is kept "just in case".

## Children

Pulshade is not for children under 16. We don't knowingly collect their information and, with
no accounts, can't tell who is a child. If you think a child is using Pulshade, contact us.

## Changes

If we change this policy we'll update the date above, add a line to the list below and tell people in the app's
announcements. The code and documentation show what the app does at any time.

- **Build 30 (1.1.3):** photos, videos, voice notes and stories you send are kept on your phone the way received ones are:
  each in an encrypted file with a key of its own. If you use Tor bridges, their details are kept only in Pulshade's own
  encrypted file and in memory. When you unsend something in a group that is still uploading, the upload stops and
  what had reached the server is erased.
- **22 December 2026 (corrections):** some descriptions here didn't match how Pulshade works, and now do. A file in a
  one-to-one chat is not erased the moment the other phone has it, but once the sending phone has also done its part, 30 days at most.
  Bigger photos and voice notes are kept the way files are, not inside the message. Typing and "online" signals wait on
  the server's disk, sealed, like messages, not in its memory alone. A mailbox nobody has collected from yet keeps mail for 2 days. Added: the 90-day list of changes to
  handles, the server's short-lived notes, how long reports are kept, and what was done about abuse. On the website, the text about Fast
  also now says that it is the connection chosen at the start unless you choose Tor, and the note on what an unfinished Burn leaves on the phone is complete.
- **Build 29 (1.1.2):** when someone clears a chat with you, or gets their account back on a new phone, messages of yours
  that haven't reached them stay on your phone and are sent again, instead of being cleared with the rest. A recovered
  account asks its groups for what was said since the first post it can't open, to the hour, so the members' phones learn
  roughly when that was. On iOS 27 the system leaves location and captions out of a photo or video before the app is
  given it; the app still takes them out of what it sends. Corrected on 24 December 2026: photos and voice notes over
  about 48 KB are uploaded like files, not carried inside the message; Fast, not Tor, is the connection set at the start;
  and a waiting Burn order holds mailbox codes.
- **Build 28 (1.1.1):** at sign-up, Fast is the connection chosen already and Tor is one tap away. On Fast the server
  sees your IP address; with Tor it doesn't. You can switch at any time in Settings. Abuse reports and requests to
  join a group by link are sealed to two keys together (X25519 and ML-KEM-768). Pinned messages and polls travel like
  any other message, end to end encrypted; a poll shows only how many chose each answer, but in a group every member's
  app does receive who chose what, so a poll is not anonymous towards the other members. The recovery code is shown
  after sign-up, on a card that stays until you save it.
- **Build 26 (1.0.9):** the server keeps a signed, public record of which key each @handle belongs to and of every
  change to it, as hashes, kept for good; the app checks every lookup against it and tells you if a name of yours
  changes hands. A received message's timer starts when you open the chat and see it, not when it was sent. A wake-up
  registration is kept for 30 days without a renewal instead of 7, and follows a chat's mailbox when it moves. The
  server overwrites a message as soon as it has been collected, tells the sender that a message arrived a random 2 to
  8 seconds after your phone collects it, and sends a wake-up a random few seconds after the message that caused it.
  With Tor on, or with "Confirm delivery when locked" off, the server is not told that your phone has collected a
  message. Every text box has autocorrect off, so the keyboard doesn't learn what you type, and text copied with the
  system menu stays on this device and expires.
- **Build 25 (1.0.8):** someone newly added to a group gets its recent messages from the admin who added them, always
  (the switch to turn that off is gone); disappearing messages and ones marked not to be passed on are never included.
  No link preview is made with Tor on or for an onion link. On Fast, confirming delivery while locked is on for
  everyone again, whatever an older build saved. The backup keeps no group chat sessions or key chains. A request
  to join a group waits, sealed, for up to a week.
- **Build 24 (1.0.7):** confirming delivery while locked no longer gives the notification helper any keys: it only hands
  the server back a one-time code from the wake-up, and only on Fast (keys an older build left for it are overwritten).
  A friend can put you straight into three groups or channels a day at most; past that they wait for a
  yes. Anonymous voice notes turn what you say into text on the phone and send it in a computer voice.
  Collectibles can be given inside a chat as a one-time claim, so the server never sees giver and receiver together.
  The passcode is stretched harder (Argon2id, 128 MiB, 8 passes), and Detach and Burn wipe the phone before they talk
  to the server.
- **Build 23 (who can reach you):** someone who finds your @handle can message you without a request you accept first:
  their chat waits under Message requests, with no read receipts or typing sent until you reply, and they are not added
  to your contacts unless you choose to. Your phone answers their first message by itself, so they can tell it was
  online then. Settings → Privacy → What others see → Who can message me → "Only people I accept" keeps the request
  you accept, as before. A friend who adds you to a group or channel puts you straight in (three a day from one friend at
  most; past that they wait for a yes), and your group card goes back to it at once. Someone you put into a channel is
  sent its newest 100 posts, with their photos, voice notes and videos, by your phone over your chat with them.
- **Build 22 (one iPhone):** Pulshade is iPhone only and an account works on one device. Linking a second device and
  copying chats or settings between your own devices are gone, so nothing about your account is sent to another device
  of yours. Devices linked on an older build are signed out after the update, and your contacts are told they're gone.
- **Build 22 (who talks to whom):** Tor is chosen already on the first screen (Fast is still there, with what it shows the
  server said plainly; from build 28 Fast is the one chosen already and Tor is one tap away); typing indicators are off for new accounts; the second tick comes 5 to 20 seconds (1 to 5 from build 27) after a message
  arrives, on a connection of its own; each chat's mailbox moves every week; files are padded to size steps and pictures
  sent as files lose their hidden details and their name; the wake-up token's link to your mailboxes, and that it outlives
  a Burn on an iPhone, are said plainly.
- **Build 22:** a one-time spare key is erased by the server as it is handed out, so it can't be used twice; the server
  can seal everything it keeps again with a new storage key; the side files kept beside an encrypted backup are sealed by
  the server too. Corrected: the server's storage key is kept off its disk once we move it into memory, not from the
  start (a new server's key is on its disk until then).
  The passcode is stretched with Argon2id and checked with the device's Secure Enclave on every try; the
  lock screen's settings (which keypad, wiping after wrong guesses) are kept sealed with your passcode file instead of
  as plain app preferences; new accounts wipe the device after 10 wrong guesses in a row; auto-lock can lock at once,
  locks when the phone locks, and can close everything; the Burn screen says what a Burn leaves on the phone
  until the server is done.
- **Build 21:** spare keys: up to three per friend instead of one, also used when the keys of a chat need mending; one of
  the three can be used more than once until it's replaced.
- **Build 14:** waiting messages are no longer limited by the server's memory. They wait on its disk, sealed in segments
  that each have a key of their own, and a segment with nothing waiting in it has its key forgotten and is overwritten and
  deleted as soon as the last message in it is collected (before, collected mail was cleared out of one journal file every
  ten minutes). If the share of the disk for waiting mail is ever full, the server turns new mail away and keeps what
  waits; before, it dropped the oldest.
- **Build 10:** waiting messages are now also kept in a journal on the server's disk, every record sealed with a key that
  is never written to the disk, so a restart, crash or reboot no longer loses them; collected mail is overwritten in the
  journal within minutes. They used to be in memory only, never on the disk. Wake-up tokens are kept the same way, only for phones with notifications on. Calls and rate-limit counts
  are still memory only.
- **Build 10:** the server's own records and keys are sealed with a key that is never written to its disk; the admin
  password is kept only as a hash; what Fast means for your IP address, and that the web proxy keeps no access log;
  what the hosting company could see.
- **Build 8:** added what Pulshade never asks for (address book), what the camera, microphone and photo permissions
  are used for, disappearing messages, why we handle information, who may see it (hosting, legal requests), and a single
  list of how long everything is kept.
- **Earlier builds:** files and videos on the server's disk, the backup, and Burn and Detach wiping.

## Contact

Zeekz, support@pulshade.com
