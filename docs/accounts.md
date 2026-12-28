# Accounts and sharing

The plan for putting Đi Thôi on an account system: sharing first, then restoring
everything on a new phone. For whoever builds it. Nothing here is built yet.

It replaces [expansion.md](expansion.md) §2.0 (CloudKit) and reverses two older
decisions, "no backend, no accounts" ([architecture.md](architecture.md) §1) and
"no Android" (expansion.md), because people on different kinds of phone have to be
able to meet. § references below are to architecture.md.

Trips for more than two come first, in [groups.md](groups.md). The order is step 1
below, then all of that plan, then step 2 onwards.

The screens are drawn, for two travellers:
[Đi Thôi accounts: sign-in, invite and People](https://claude.ai/artifact/AkoJeP97XKLqUA72Nzoih1)
(private to the owner).

- [What is decided](#what-is-decided)
- [How it fits together](#how-it-fits-together)
- [The key design](#the-key-design)
- [Release A: sharing](#release-a-sharing)
- [Release B: restore](#release-b-restore)
- [Later](#later)
- [What only the owner can do](#what-only-the-owner-can-do)
- [Rules to add](#rules-to-add)

## What is decided

| Question | Answer | Status |
|---|---|---|
| Which server | Supabase, in an EU region | Recommended, not objected to |
| How people sign in | Email and a six-digit code. No password, no SMS | As drawn |
| Is an account compulsory | No. "Just this phone for now" keeps everything that needs one phone | Asked, not changed |
| How many people | Up to eight travellers, each with their own people at home | More than two: decided 28 December 2026. The numbers are assumed |
| What the server can read | The shared trip, yes. Letters and backups, never | Asked, not changed |
| Who can take somebody off a trip | Whoever started it. If they leave, whoever has been on it longest | **Assumed** |
| Restoring on a new phone | Everything, in the release right after sharing | Decided 28 December 2026 |
| Who holds the backup key | iCloud Keychain, with a recovery code as the fallback | Decided with it |
| CloudKit | Removed. It has never run, so nobody has data in it | Recommended |

Step 2 is the first one that is awkward to change afterwards, so anything here worth
changing is worth changing before it.

Not in this plan: live chat, finding people by email or name, one link that lets
anybody in a group chat join, a web version.

## How it fits together

Most of the hard half exists. `SyncMerge` decides everything on the phone, the
transport is a pipe that reports a conflict and never resolves one (§3.5), and
letters already travel on their own sealed channel (§8.3). The server is a new
pipe, not a new sync engine.

```
 traveller's phone                 server                    the other phones
┌──────────────────┐      ┌───────────────────────┐      ┌──────────────────┐
│ TripStore        │      │ trips      (readable) │ ───► │ other travellers │
│  SyncMerge       │ ───► │ home_trips (smaller)  │ ───► │ home             │
│  LetterSeal      │ ◄─── │ letter_boxes (sealed) │ ◄─── │ home             │
│  root key        │      │ backups (B, sealed)   │      └──────────────────┘
└──────────────────┘      └───────────────────────┘
```

### Who can see what

| | You | Other travellers | Home | Server |
|---|---|---|---|---|
| Money, day plans, cards, meeting point | yes | yes | **no** | yes |
| Your own budget, from three travellers up | yes | no | no | sealed, from B |
| Dates, itinerary, stamps, names | yes | yes | yes | yes |
| Letters | if addressed | no, nor that they exist | what they wrote | sealed |
| Pages, moments, photos, opened letters | yes | no | no | sealed, from B |
| Typed passport numbers and scans | yes | no | no | no, unless switched on in B |
| Your email | yes | no | no | yes |

**Home gets less than it does now.** `syncNow()` sends the observer the whole
`SyncPayload`, so the ledger and tonight's pinned meeting point reach a phone whose
own screen says it will never be sent "where they are right now"
(`HomeView.neverSent`). Sync has never run, so nothing leaked. The smaller copy is a
type of its own, not a filter: `HomePayload` has no field for money, exactly as
`SyncPayload` has none for the journal.

### On the server

Tables live in a schema the web API doesn't expose, with row security on and no
grants. The app only calls functions. Each function checks `auth.uid()` itself, is
`security definer` with an empty `search_path`, and is revoked from `public` and
`anon` unless the table below says otherwise. One surface, so one thing to test.

| Table | Holds | Notes |
|---|---|---|
| `trips` | trip id, payload, format, revision | One row per trip. The payload is text, kept as sent |
| `home_trips` | trip id, home payload, revision | Written in the same call as `trips` |
| `members` | trip, account, person (a traveller's id, or none for home), name for home, joined on, started it | One live account per person, one place per account per trip |
| `invitations` | trip, person or home, hash of link token, hash of code, expiry, used by | Seven days, once |
| `account_keys` | account, key id, letter public key, generation | See [the key design](#the-key-design) |
| `letter_boxes` | trip, writer, recipient's person id, key id, sealed bytes | One per writer and reader, so two people at home never replace each other's. No "collected" column, and there must never be one |

| Function | Does |
|---|---|
| `my_trips()` | The trips this account is on and who it is in each, for a new phone |
| `pull_trip(trip, known_revision)` | `none`, `unchanged`, `not_on_trip`, or the payload with its revision |
| `push_trip(trip, expected_revision, format, payload, home_payload)` | New revision, or `conflict`. Travellers only. The first push creates the trip, with the caller as whoever they say they are |
| `pull_home(trip, known_revision)` | The same for home, from `home_trips` |
| `create_invitation(trip, person or home, name)` | The token and code, once. Any traveller can invite |
| `preview_link(token)` | Trip name, inviter's name, dates, who they'll be. **Open to anyone holding the link** |
| `preview_code(code)` | The same. Signed in only, ten tries an hour |
| `accept_invitation(token or code)` | The trip and who they are on it. Safe to repeat, because the first answer can be lost |
| `cancel_invitation`, `leave_trip` | What they say |
| `remove_member(trip, member)` | Whoever started the trip, or a traveller for somebody at home they invited |
| `people(trip)` | Who is on it, who is at home, and since when. Never who writes to whom, and never when a phone was last seen |
| `claim_key(key_id, public_key, expected_generation)` | Publishes this account's key, or says which one already stands |
| `post_letters(trip, person, key_id, sealed)` | Home only |
| `collect_letters(trip)` | The caller's own boxes, or nothing |

Four details that are easy to get wrong:

- **"Not on this trip" is not "nothing here yet".** `pull` returning nil means "be
  first and push". A phone that has been taken off a trip would answer that by
  pushing its copy back. This is the silent divergence of §3.5 in a new place, so
  the server says which one it is.
- **Home's revision moves only when home's copy changes.** Otherwise every expense
  tells home that a phone was online, which §8.3 refuses.
- **No function returns a timestamp of the last write**, for the same reason.
- **`collect_letters` answers a non-recipient exactly as it answers an empty box.**
  An error would say a box exists.

### On the phone

- **No SDK.** The server speaks plain HTTPS, so a small `URLSession` client is
  enough. `run-checks.sh` compiles `Model/` with `swiftc` and no packages, and an
  SDK there would end that.
- **The address and the publishable key** go in the physical `DiThoi-Info.plist`,
  never `INFOPLIST_KEY_` (§3.5). Empty means switched off, which keeps the inert
  contract. The secret key never goes near the app or the repository.
- **The phone is the original.** The trip opens, saves and prints with no network
  and no session. A session that has ended closes the pipe and nothing else.

### The wire format

The payload stops being private to one app the day a second kind of phone reads it.

- **Dates stay as they are**: seconds since 1 January 2001 as a number, what Swift's
  encoder writes now. Converting would round them, and the merge compares
  `updatedAt` exactly. Another platform adds a constant.
- **`format` travels beside the payload, starting at 1**, which is the shape groups.md
  leaves it in. No two-person payload has ever been sent, so the server never meets one. A phone that meets a newer
  one stops and says "Update Đi Thôi to keep sharing". It must not push. An older
  app would drop the fields it doesn't know, and it throws on a `Currency` it has
  never heard of.
- **So any new field or enum case on `SyncPayload` or `HomePayload` raises
  `format`.** The reflection check that pins the field list pins the number too.
- **Golden files** in `Tools/fixtures/` hold one payload of each kind. The checks
  decode, merge and re-encode them. They are what an Android client is tested
  against.

## The key design

Settled now, because release A creates the key and release B depends on it. Once
somebody has a backup, changing this means re-encrypting it.

**One root key per account.** Thirty-two random bytes, made on the first phone that
signs in. Everything else is derived from it with HKDF, each with its own label:

| Derived | Label | Used in |
|---|---|---|
| Key id (public, names the root) | `dithoi.keyid.v1` | A |
| Letter key pair, Curve25519 | `dithoi.letters.v2` | A |
| Backup key, AES-256 | `dithoi.backup.v1` | B |

**Where it lives.** The Keychain, with `kSecAttrSynchronizable` on and
`kSecAttrAccessibleAfterFirstUnlock`, under a service of its own and filed by account
*and* key id. Apple's rules for synced items decide the rest:

- `…ThisDeviceOnly` can't sync, and that is what `DocumentCrypto` uses. This needs its
  own small store, not a parameter on that one.
- A query that doesn't ask for synced items doesn't see them.
- **Deleting a synced item deletes it on every phone they own.** Signing out,
  `resetTrip()`, closing a trip and `-resetTrip` must never touch it. Only deleting
  the account does.
- Filing by key id means a new root never overwrites an old one.

**A missing key is not "no key yet".** The Keychain rule in §3.6 (a read never mints)
gets a second half, because the item may simply not have arrived:

| Server says | Keychain has | The phone |
|---|---|---|
| No key | nothing | Makes one, and claims it with `claim_key` |
| Key K | K | Carries on |
| Key K | nothing | Waits, and looks again each time the app opens |
| Key K | a different one | Is an older phone. Never replaces K |

In release A, a phone that has waited an hour with nothing may make a new root,
because only unopened letters depend on it and home posts the whole set again. It
does so once per sign-in, and only if it holds no key at all; without that, two phones
would take turns replacing each other's. **In release B, a phone never makes a new root
silently once a backup exists.**

**What says so on screen: nothing.** "Your letters can't be opened yet" would tell a
phone that there are letters (§5.3).

**The scan key stays separate**, on one phone only. Nothing here touches
`DocumentCrypto` or `ScanVault`.

**The recovery code (B)** is 128 random bits, written as seven groups of four letters
and numbers with a check at the end. It wraps the root key and the server keeps the
wrapped copy, so a lost code can be replaced without touching the backup.

**Known limit.** The server hands out the public key letters are sealed to. An honest
server that is broken into gives up only sealed letters. A dishonest one could hand
out its own key and read letters sealed from then on. Comparing key ids between
phones would close that, and it isn't planned.

## Release A: sharing

Eight steps, each one a pull request that leaves the app working and the checks
green. Groups go between the first and the second. The order matters: nothing visible changes until step 3, and two phones first
share a trip at step 5.

### Step 1 · Take CloudKit out

Every CloudKit call is refused today, so this changes nothing on screen.

- Delete `CloudKitZone`, `CloudKitSyncTransport`, `CloudKitLetterDropTransport`, and
  the `DiThoiCloudKitEnabled` and `CKSharingSupported` keys.
- `Invitation` becomes a plain value in `Model/`. `SyncCoordinator` and `TripStore`
  still name the CloudKit one (`heldInvitation`, `pendingInvitation`).
- `canInvite` and `isShared` stop asking `transport is CloudKitSyncTransport`. The
  transport answers.
- With no server set, `SyncCoordinator` uses a closed transport that passes a sync
  version of `TransportConformance.inert`. Only the letters have one today.
- `InvitationInbox` carries a link instead of `CKShare.Metadata`. Keep its guard: it
  is what stopped the app launching blank (§3.5).

**Done when** no file imports CloudKit, and every screen reads as it did.

### Step 2 · The server

- `server/migrations/` for the tables and functions, `server/tests/` for SQL tests.
- The tests are mostly refusals: a stranger, a removed traveller, home asking for
  the trip, a traveller asking for another's letters, somebody removing a person they
  may not, a used invitation, an
  eleventh code, two phones pushing the same revision.
- `Tools/run-server-checks.sh` starts a local copy, runs the SQL tests, then runs
  `TransportConformance` against it.

**Done when** every function has a test for who it refuses. This is the first time
the conformance suite meets something that isn't a file.

### Step 3 · Accounts

- `Model/ServerClient.swift`: requests, and the session. Refreshing goes through one
  actor, because a refresh token works once, and using an old one ends the session.
  The new token is saved before it is used.
- `Model/Account.swift`: who is signed in, and the states above. Session tokens are
  in the Keychain on this phone only. The account's own details are a protected file,
  added to `Storage.appKeys`.
- `Model/AccountKey.swift`: the root key, exactly as designed above.
- `SyncState` gains "signed out", which is neither "failed" nor "on this phone".
- Screens: welcome, email, code, start or join, Account (with changing the email).
- `SetupStep` gains `account`, `code` and `startOrJoin` after `hello`. Skipping the
  account drops only later steps, which is what §5.4 allows.
- Setting up a new trip offers travellers only. Home arrives by invitation.
  `Participant.writer` stays, with its raw value, and a phone already in home mode
  keeps working.

**Watch for** a second person signing in on a phone that holds somebody else's trip.
The trip remembers which account it belongs to and is never pushed as another.

**Done when** signing out, losing signal and an ended session each leave the trip
open and writable.

### Step 4 · The trip through the server

- `ServerSyncTransport` conforms to `SyncTransport`. It remembers the revision of its
  last pull and sends it with the push; a refusal is `SyncError.conflict`, which the
  coordinator already answers by going round again. It tries three times. With eight
  phones it should wait a random moment between tries, or they collide again.
- `SyncError` gains `signedOut`, `notOnTrip` and `updateNeeded`. None is retried.
- **Sync after every shared change, in one place.** Screens call `syncNow()` by hand,
  and three important ones don't: adding an expense, setting the meeting point and
  marking an arrival wait for the next time the app opens. The store asks for a round
  two seconds after the last shared change, and the calls in the views go.
- While the app is in front, ask every minute. `unchanged` costs almost nothing.
- Signing in on a new phone: `my_trips()`, then the shared trip. The rest waits for
  release B, and the screen says which is which. Your own budget is part of the rest, so
  until then Money asks for it again.
- **Who you are comes from the server.** On a trip somebody else has joined, the picker in
  `TripSetupView` stops offering to switch who holds the phone, and `adopt(_:)` refuses.

**Done when** two simulators signed in as two people keep one trip, including both
editing with no signal. Until step 5 the second one is added by hand in the database.

### Step 5 · Inviting and People

- One invitation per person: the invite step, waiting for Sam, typing the code, joining,
  People, and People with no account.
- People is groups.md's list with a phone beside each name, or "not here yet". Everybody
  sees who is at home, because they can see where the trip goes. Nobody is told who they
  write to.
- `acceptInvitation` keeps its order: the server agrees first, then `joinTrip` (§3.5).
- The code is six characters from an alphabet without 0, O, 1, I or L. It is only
  looked up for somebody signed in, because a six-character code that anyone could
  try would be guessed. That is why the typed route asks for the email first.
- Leaving shelves this phone's copy, and the person stays in the ledger by name. Being taken off leaves it where it is, closed to
  sync, and says so once.
- `secondPhoneNote` goes. People says it better.

**Done when** two people with only the app and a six-character code are on one trip.

### Step 6 · Home and the letters

- `HomePayload`: trip id, start and length, names, itinerary, stamps. No money, budget
  or currency settings, no meeting points, no day plans, no cards. Its field list is
  pinned by reflection. `Leg.currency` and `Stamp.arrivalNote` ride inside shared types,
  so the copy blanks them.
- Home pulls and never pushes. "The observer sets no trip parameters" (§5.3) stops
  being a habit of the app and becomes the server's answer.
- **Joining from home needs its own path.** `joinTrip` takes a traveller's place, shelves
  what is open and starts empty, so letters somebody at home had already written would
  go to the shelf unsent. Theirs come along.
- `ServerLetterTransport`. Keys come from `account_keys`, and `letterKeys` leaves
  `SyncPayload`.
- `LetterSeal` gains a version byte and binds the key id, the writer and the reader as well as the trip.
  Nothing sealed the old way has ever left a phone.
- When the addressee's key changes, home posts again the next time it opens.
- The conformance suite takes people instead of one transport: two at home, the
  addressee, and two other travellers.

**Done when** a letter sealed on one phone opens on another when they arrive, the
other travellers' phones can't tell, and home's can't either.

### Step 7 · Links

Needs the paid Apple membership and a domain. Everything before it works without
either.

- One static page at `/j`, plus Apple's association file. The page gives the app and
  the code, and leaves out where and when.
- The token and the code sit after the `#`, so they are in no server log and no chat
  app's preview fetches them.
- Tapping a link with no account: the invitation, email, code, on the trip.

**Done when** the link works with the app installed, without it, signed in and not.

### Step 8 · Deleting, words, and a real trip

- Delete the account from inside the app, which Apple requires. A small server
  function with the secret key does it: their place empties, letters waiting in a box
  they posted go, a trip with nobody left goes, and other people keep their copies.
- `whatTravels` gains what the server holds and what home sees.
- "No signal, no account and no password" goes from the welcome screen, and every
  other sentence about "the other phone" is read against the new facts.
- The privacy policy and App Store privacy answers.
- architecture.md §1, §3.5, §5.3, §5.4 and §8.3, CLAUDE.md, README and the changelog.
- **A weekend with two real phones and somebody at home.** The simulator can't show a
  dead battery, a border or hotel wifi that wants a room number.

**Done when** the changelog's first "Must", letters from home reaching the travellers,
can be ticked.

### Checks and screenshots

- New model rules get checks in `VerifyTrip.swift` against an in-memory server that
  answers like the real one, conflicts included. `run-checks.sh` still needs no
  network.
- Each new rule is broken on purpose once, to see its check fail (§6.1).
- New debug routes for each screen, plus `-signedIn` and `-seedInvite`. Every screen is
  photographed at the default and the largest text size (§6.3).

## Release B: restore

Signing in on a new phone brings everything back. The shared trip already does from
step 4; this adds the private half.

**First, a test that decides it.** Put a root key in the Keychain on one iPhone and
read it on another with the same Apple account. Apple's page names no capability as
required, but it doesn't say none is. Do it during release A. If it fails without the
paid membership, the recovery code carries the release alone.

**What is backed up.** `TripSnapshot` already holds the whole trip in one file and the
shelf is a second, so gathering it is the easy part. Photos are separate objects that
never change once written, so each is uploaded once. At 2,475 px they will be nearly
all of the size; measure a real trip before choosing a plan.

**What is left out unless switched on.** Scans, *and* the typed values in `documents`.
`TripSnapshot.documents` carries passport numbers, so backing the file up as it stands
would upload them while Papers says "never uploaded". The backup empties them the way
`closeTrip()` does.

1. **The backup file.** `Model/Backup.swift`: a manifest, the trip, the shelf, the
   photos. Each sealed with the backup key and bound to the account, the object's name
   and the generation, so an old piece can't be passed off as a new one.
2. **Sending it.** After a page is saved and when the app goes quiet. Text on any
   network, photos on wifi. Account says when it last worked, and why if it hasn't.
3. **One phone at a time.** This is a copy, not a sync: moments and documents have no
   `updatedAt` on purpose (§3.5) and can't be merged. A new phone takes over when
   somebody taps "Pick it up here"; the old one's next backup is refused, and it says so.
4. **Bringing it back.** Download, check and write the files, then build the store from
   them. **Never pour a snapshot into the live store** (§3.2). Text first, then photos,
   with a page saying its photo is still coming. The shared trip then merges as usual,
   which also covers a backup older than the server's copy.
5. **The recovery code.** Shown once, checked by typing one group back, and replaceable
   from Account. Asked for on a new phone only when the Keychain has nothing.
6. **Starting over.** With no key and no code the backup can't be opened, and the screen
   says exactly that before offering to begin a new one.

The "Signing in on a new phone" screen changes: pages, moments and photos move up to
"Comes with your account", and scans stay below unless they were switched on.

**Done when** a phone is erased, signed in and shows the same book, page for page, and
when the server's copy of that account has been searched for a sentence from the
journal and doesn't contain it.

## Later

- **Sign in with Apple**, once there is a membership, as a second way into the same
  account. Accounts are never joined up by matching emails, because Apple can hide the
  real one.
- **Notifications** when the meeting point moves or a settlement waits. Never one that
  tells home a letter was opened, and never one that says a letter exists.
- **Android.** `Model/` has no Apple interface code by rule, and after step 1 no
  CloudKit. Swift has an official Android SDK since 6.3, so sharing `SyncMerge` is worth
  a trial before rewriting it. The golden files judge either. iCloud Keychain doesn't
  reach Android, so there the recovery code is the way in.

## What only the owner can do

| Needed | For | When |
|---|---|---|
| Who can remove people from a trip | Step 2 | Before step 2 |
| OrbStack or Docker on this Mac | Running the server locally | Step 2 |
| A Supabase account and an EU project | The real server. The region can't be changed later | Step 3 |
| A domain, and a service that sends email | Sign-in codes. Supabase's own sender does 2 an hour, only to the project's team, and won't let a free project change the email to show a code | Step 3 |
| Supabase Pro, from $25 a month | Backups, and no pausing after an idle week | Before step 8's weekend |
| Apple Developer Program, $99 a year | Links that open the app, Sign in with Apple, notifications, TestFlight | Step 7 |
| A privacy policy, and a contact address | App Store | Step 8 |

Holding other people's itineraries and meeting points makes the owner responsible for
them under EU privacy law. That deserves proper advice before strangers sign up.

## Rules to add

For CLAUDE.md as each step lands, with the reasoning in architecture.md. The CloudKit
rules under "Sync, pairing and the letter channel" go at step 1.

- `HomePayload` is its own type. Never build home's copy by filtering a `SyncPayload`
  at the edge. (Step 6)
- A new field or enum case on either payload raises `format`. A phone that meets a
  newer format never pushes. (Step 4)
- `notOnTrip` is not nil. Nil means push; `notOnTrip` means stop. (Step 4)
- An ended session closes the pipe, never the trip. (Step 3)
- A trip is pushed only by the account it belongs to. (Step 3)
- The root key is never deleted except with the account: a synced item goes from every
  phone. (Step 3)
- "The server has a key and the Keychain doesn't" means wait, never mint. (Step 3)
- No function, column or log tells home when a phone was last online or whether a
  letter was collected. (Step 2)
- The backup is a copy with one writer. Never merge from it, and never pour it into the
  live store. (Release B)
- Typed document values and scans are out of the backup unless switched on.
  (Release B)
