# Trips for more than two

The plan for letting more than two people travel together: who they are, how money is
split and settled between them, and how letters find the right one. For whoever builds
it. Nothing here is built yet.

It comes before [accounts.md](accounts.md), because the server files everything by
person and that can't be changed cheaply once trips are on it. § references are to
[architecture.md](architecture.md).

**The order:** accounts step 1 (take CloudKit out, so nobody adapts code that is about to
be deleted), then the seven steps here, then accounts from step 2.

- [What is decided](#what-is-decided)
- [Where two is built in](#where-two-is-built-in)
- [The design](#the-design)
- [The steps](#the-steps)
- [What stays as it is](#what-stays-as-it-is)
- [Rules to add](#rules-to-add)

## What is decided

| Question | Answer | Status |
|---|---|---|
| More than two travellers | Yes, planned before accounts | Decided 28 December 2026 |
| How many | Up to eight | **Assumed** |
| Whose budget it is | One for the trip with one or two travellers, as now. [Each person's own](#a-budget-each) from three up | Decided 28 December 2026 |
| How a debt is paid | "Cash or transfer tonight". The app isn't linked to a bank and moves no money | Decided 28 December 2026 |
| Who a payment is between | The fewest payments that make everybody square, even between two people who never shared a bill | Recommended |
| Who agrees to a payment | The two people in it, nobody else | Recommended |
| People at home | Each traveller can have their own, and one person can write to several | **Assumed** |
| Somebody without a phone on the trip | Allowed. They can be in the ledger, and settle in person | Recommended |

**The test for all of it: a trip for two looks exactly as it does today.** Same words,
same screens, same balances to the cent. The one exception is the new name for "Cash
tonight", which is for everybody.

**Drawn on [the canvas](https://claude.ai/artifact/AkoJeP97XKLqUA72Nzoih1)** (private to
the owner): Money with a budget each, a new expense with one person left out, and Settle up.

## Where two is built in

`Traveller` is an enum with two cases, and "the other one" is a property on it.
Everything below follows from that.

| Where | What it assumes |
|---|---|
| `Expense` | One payer or "both", and one share: the fraction owed by whoever didn't pay |
| `netBalanceHome`, `debtor`, `creditor` | One signed number. Positive means two owes one |
| `SettlementProposal` | Names who owes. Who is owed, and who must agree, is "the other one" |
| `TripNames`, `LetterKeyring` | Two fields each, `one` and `two` |
| `SyncMerge` notices | "Sam changed the itinerary" means "whoever isn't me". With three phones it would name the wrong person |
| `Letter` | Doesn't say who it is for. See [letters](#letters) |
| Onboarding | One field, "The other one" |
| `missedNights` | Everybody was there from day 1 |
| Words | `otherName` in 15 places, and "both phones", "between you", "made for two people" |

## The design

### A person

A traveller stops being one of two cases and becomes an id. On disk it is still the bare
word it always was, so `"one"` and `"two"` in a saved trip read back as themselves. That
was tried, not assumed. `Traveller.one` and `.two` stay as constants for those trips.

```swift
struct Traveller: RawRepresentable, Codable, Hashable { let rawValue: String }

struct Person: Codable, Hashable, Identifiable {
    let id: Traveller
    var name: StampedName       // its own stamp, as now (§5.3)
    var addedAt: Date           // the order they are listed in
    var firstDay: Int?          // nil: there from the start
    var lastDay: Int?           // nil: there to the end
    var updatedAt: Date
    var deletedAt: Date?
}
```

- **A new person gets a random id, never "three".** Two phones adding somebody with no
  signal would both make a "three", and the merge would turn two people into one.
- **A person is not an account.** They exist because somebody typed a name. An account is
  joined to a person when an invitation is accepted, and may never be.
- **Lists, never dictionaries keyed by person.** Swift writes those as
  `["one", 1, "two", 2]`, which loses its order and is a trap for an Android client.
- **Days are trip-day offsets**, like the itinerary, so moving the departure leaves them
  alone and `TripShift` doesn't need them (§3.2).
- **Somebody named on a ledger line can't be removed**, only given a last day. If one
  phone removes them while another adds their dinner, the line wins and they come back.
- `Participant` keeps `writer` as a stored word. Any other word is a traveller.

### Money

**A line says who paid and who it was for.**

```swift
var payer: Traveller?        // nil: everybody paid their own
var shares: [Share]          // who it was for, each with a whole-number weight
```

One sentence gives everybody's balance: *what you paid, less your share of what it was
for*. A payment between two people is a line paid by one and entirely for the other, so
settlements need no case of their own. Everybody's balances add up to nothing by
construction.

| Saved today | Becomes |
|---|---|
| Evenly | One share each |
| Mine only | One share, the payer's |
| Custom, 30% | Shares of 70 and 30 |
| Both paid | No payer, one share each |
| A settlement | Paid by the debtor, one share, the creditor's |

Run over 20,000 random lines, the old formula and the new one agree.

- **A line names its people. It never means "everybody".** Otherwise somebody joining on
  day 20 owes for nineteen days of dinners.
- **Weights are whole numbers.** Exact amounts are weights too, counted in the
  currency's smallest unit, so there is one rule and no drift.
- **Who a new line is for** starts as everybody travelling on that line's day, and
  tapping a name leaves them out.

### Settling up

Balances are worked out in home money, each line at its own rate (§3.3). Then the person
who owes most pays the person owed most, until nobody owes anything.

Tried on 20,000 random groups of two to eight: never more than one payment fewer than
there are people, and always square afterwards. Three things came out of the trial:

- **Round once, and make it add up.** Rounding each balance by itself left a cent over in
  36% of groups. The odd cent goes to the largest balance, ties broken by id.
- **Add up in one order.** Every phone sums `ledger` in its sorted order, or two phones can
  round the same balance differently and suggest different payments.
- **A suggestion is only a suggestion.** Paying one changed the others 2% of the time. So
  the list is worked out fresh each time and never stored. Only a payment somebody has
  asked to make is a record.

A payment that has been asked for, `SettlementProposal`, keeps its two steps (§3.4, §3.5):

- It gains `creditor`. The one who must agree is whichever of the two didn't ask.
- **What is waiting counts as paid** when suggestions are worked out, or the same debt is
  offered twice.
- **One waiting payment per pair.** If two phones each ask with no signal, the later one
  stands, and agreeing to it calls off the other.
- **Agreeing beats calling off.** Today, if one phone agrees while the other calls it off,
  the money moves and the proposal says cancelled. The merge should keep the agreement,
  as it keeps an arrival over a skip (§3.9).
- **In person** becomes a question about one payment, not the whole build: it is offered
  when the other person has no phone on the trip. Where neither of them has one, anybody
  can record it.

How it's paid:

- **"Cash tonight" becomes "Cash or transfer tonight"**, with both figures under it:
  "€30.00, or ₫897,000 in cash". The app can't see a transfer arrive, so it never says
  that money was sent. It records that both people agreed.
- **The record is in home money**, because the app can't know which way it was paid. Its
  line in the ledger says "Settled up", not "Settled in cash".
- **The rows by currency count from the last time you were square.** Today `balance(in:)`
  adds up every line since day 1, so a debt in baht that is settled in euros leaves the
  baht row showing money nobody owes. "Just forget it" already does this.
- From three people up, "Roll it into the next country" goes. Closing the screen leaves a
  debt running anyway. For two it stays.

### A budget each

Today there is one budget, and pace, forecast and "spent today" all count every line. For
a couple with one pot that is right. In a group it hides what it is for: on the canvas,
the same evening reads "1 day ahead" against one pot, while one of the four is 8 days
behind on their own.

**From three travellers up, each person has their own budget, and every figure judged
against it counts only their share.**

- **It stays on their phone.** `ownBudget` is on the snapshot and on no payload. Nobody
  else sees it, home and the server included, and no notice mentions it. The trip's shared
  `budget` stays in `TripSettings` for one or two.
- **One function says how much of a line counts**: all of it for one or two, the holder's
  share from three. Everything below asks that function, so no screen can mix the two.
- **It is in the trip's home currency.** Settling needs one currency for everybody, and two
  on one screen would be worse.
- **Pace runs over their own days.** Somebody there for a week has a week's budget, not a
  sixty-first of it each day. The forecast stops at the last country they reach.
- **No budget is still no verdict** (§3.4). Somebody who joins isn't asked on the way in.
  Money offers it, as it does now.

| Where | One or two | Three or more |
|---|---|---|
| Money's headline, bar, pace and forecast | The trip's | Yours, with "Everybody together" under it |
| By country, what it went on | Every line | Your share, and the heading says so |
| A line in the ledger | The amount | The amount, and "yours ₫192,000" under it |
| The whole ledger's total | Everybody's | Everybody's |
| Today's spent column | "Spent today" | "Your share today" |
| "Is this cheap?" on a new expense | The whole amount | Your share. Not shown if you aren't in it |
| Setup | "between the two of you" | "Your budget. Only you see it" |
| The ending and the shelf | Spent, all in | Your share, all in |

**When a third person joins a couple**, their shared budget stops being anybody's own. Both
phones say so on Money: "Budgets are your own now. You had €6,000 between you." Half of it
is offered as a button beside the field and never filled in for them (§5.4). Until they
answer there is no verdict.

**It counts everybody who has been on the trip**, not who is there today. Otherwise a friend
leaving on day 30 would turn every figure back overnight. Only removing the third person
brings the shared budget back, and that is possible only while no ledger line names them.

**What it costs:** a family with one purse can't see a shared budget from three people up.
"Everybody together" is the nearest they get. If that turns out to matter, it is a switch in
setup, because the shared budget is still there.

### Names

- `otherName` goes. In its place are one name ("Sam"), a short list ("Sam and Lynn", "Sam,
  Lynn and 2 more") and "everybody", chosen by how many there are. They live in the store,
  where the checks can reach them.
- **Records that change under everybody say who changed them.** The settings and the
  itinerary gain `changedBy`, and a called-off payment gains `cancelledBy`. With three
  phones the merge can't work it out: what arrives from the server is several people's
  work already.
- Only somebody added by name is on the trip. A new trip no longer invents a "Traveller
  two". With nobody added, splitting and settling stay hidden. A saved trip keeps its
  second traveller, named or not, because the ledger may owe them money.

### Letters

**A letter needs to know who it is for.** Today the address is a setting on the writer's
phone. Switching it re-posts every sealed letter to the new person (`writeTo` changes
`role`, and `postLetters` sends the whole set to `role`). Nothing has ever been posted, so
nobody received a letter meant for somebody else, but it can't ship like this.

- `Letter` gains a recipient. It can change while the letter is a draft, and not after
  sealing. Letters already written take the address the phone has now.
- Posting makes one sealed set per recipient. **`SealedLetter` doesn't gain the field**:
  the address is on the outside, as now (§8.3).
- **Numbers count per recipient.** Counted across everybody, Alex would get 01, 02 and 05
  and know that somebody else got two.
- A letter to two people is two letters. Sealing makes a copy for each, and each opens in
  its own time.
- **A box belongs to a writer and a reader.** A set replaces the one before it, so two
  mothers writing to one box would delete each other's letters. `LetterDrop` gains the
  writer.
- What one traveller's phone knows about another's letters is still nothing. With seven
  others that matters more, so the check asks as each of them.

## The steps

Each is one pull request that leaves the app working. **Nobody can add a third person
until step 6**, so the first five change nothing for a trip for two but the name of one
button.

### Step 1 · People instead of slots

- `Traveller` becomes an id and `Participant` reads any word. `TripNames` and
  `LetterKeyring` become lists. All read what is saved today.
- Take `.other` and `allCases` away. The compiler then lists every place that assumed two,
  and each one is answered rather than patched.
- `changedBy` on the settings and the itinerary.

**Done when** a trip saved by today's build opens with the same names, balances and
letters. Save that file into `Tools/fixtures/` before changing anything.

### Step 2 · The ledger

- `payer` and `shares`, read from either form and written only in the new one.
- The expense sheet, as drawn: who paid, as chips that wrap, with "Each paid their own".
  Then who it was for, as a ticked list with each person's amount. Custom makes the amounts
  editable, and Save waits until they add up.
- "Mine only" goes, because unticking everybody else says it. The payer can be unticked too,
  when somebody pays for a trip they didn't go on. The last person can't be.
- For two people it keeps the three tiles and the slider.
- The Save button says who owes: "Sam owes €20", "Sam and Lynn owe €12 each", "3 people
  owe €36".
- The spreadsheet gets a share column per person. Those headings are names somebody typed,
  so they go through `LedgerExport.field` too (§3.6).

**Done when** every balance in the existing checks comes out the same through the new sum.

### Step 3 · A budget each

- `ownBudget` on `TripSnapshot`, with a default. A check reflects over `SyncPayload`,
  `TripSettings` and `HomePayload` once it exists, and fails if a budget of somebody's own
  turns up there.
- The one function for how much of a line counts, and every reader in
  [the table](#a-budget-each) through it. `spentHome` splits in two: what counts for you, and
  what everybody spent.
- `rateNote(for:into:)` is given the same lines as the figure above it (§3.3).
- Setup's field, Money's offer, and the message when a couple becomes three.

**Done when** one ledger gives four phones four verdicts, the four shares add up to
everybody's total, and a trip for two reads as it did.

### Step 4 · Settling up

- `SettleUp.swift` in `Model/`: balances, rounding, suggestions. Plain functions, so the
  random trial above moves into the checks.
- `SettlementProposal` gains `creditor` and `cancelledBy`, and the merge keeps an agreement.
- Settle up lists the payments, yours first, with buttons only on yours. Money's panel says
  where you stand: "You're owed €64". Today's ask is about payments waiting on you.
- "Cash or transfer tonight", recorded in home money, and rows by currency that start from
  the last time you were square.
- The ending screen says how many payments are left instead of naming one person.

**Done when** eight people settle in seven payments or fewer, and three phones that agreed
in a different order show the same ledger.

### Step 5 · Letters

- A recipient on each letter, numbers per recipient, a box per writer and reader.
- Composing asks "To" only when there is more than one traveller. Home's letter list is
  grouped by person.
- `TransportConformance.letters` runs with two writers and three travellers.

**Done when** changing who the next letter is for leaves every sealed one where it was.

### Step 6 · Who's coming

- Onboarding's one field becomes a list: you, then a name at a time. It comes before the
  budget, which is how setup knows whose budget to ask for.
- People, on the Trip screen: add somebody, rename them, set their first or last day.
- A later trip offers the same people again, each one kept or left out.
- Somebody who joined on day 20 hasn't missed nineteen nights: `missedNights`, the offer to
  fill one in and the book's gaps all count from their first day to their last.

**Done when** a third person can join halfway, split one dinner, settle, leave, and still
be named correctly in the ledger.

### Step 7 · Three phones, and the words

- The two-store check becomes three stores on one box, with random edits, in random order,
  with some phones offline. All three must end the same.
- Read every sentence that assumes two. A search for "both", "the other phone" and "two
  people" finds 42 lines, though not all are about people. "Made for two people" is on the
  first screen.
- Photograph Money, Settle up, the expense sheet and People with two, three and eight
  people, at the default and the largest text size. Eight names in a row is where it will
  break.
- `-people N` as a debug flag, beside the other seeds.
- architecture.md §3.1, §3.4, §3.5, §5.3, §5.4 and §8.3, and CLAUDE.md.

**Done when** the screenshots of a trip for two match the ones from before step 1, apart from
the renamed button.

### Screens still to draw

Before step 6: who's coming, People with several people at home, and the message on Money when
a couple becomes three.

## What stays as it is

- **One trail.** When anybody marks an arrival, everybody has arrived, and letters keyed to
  that city can open on all their phones. A group that splits up for a week will notice.
  Giving each person their own arrivals changes the stamps, the book and the letters, so it
  is a project of its own.
- **One meeting point.** Two halves of a group can't each have one.
- **Every line of the ledger is everybody's to read**, as now. Somebody who joins sees what
  came before them, and the joining screen says so.
- **One payer per line.** Two cards for one bill is two lines.
- **Everybody writes their own book.** Nobody's pages reach anybody else.

## Rules to add

For CLAUDE.md as each step lands, with the reasoning in architecture.md.

- A person's id is random and permanent. Never number them. (Step 1)
- Never key a stored dictionary by `Traveller`. (Step 1)
- A notice names who made a change from the record, never "whoever isn't me". (Step 1)
- An expense lists who it was for. Never store "everybody". (Step 2)
- Your own budget is on this phone only: on no payload, in no notice. (Step 3)
- Every figure judged against a budget asks one function how much of a line counts. (Step 3)
- Never say that money was sent. The app records what two people agreed. (Step 4)
- Suggested payments are derived, from balances with waiting payments taken out. Never
  store one. (Step 4)
- Round balances in one place, so that they add up to nothing. (Step 4)
- Only the two people in a payment can ask for it or agree to it, except in person. (Step 4)
- A sealed letter's recipient never changes, and its number counts only theirs. (Step 5)
- Nights are missed only between a person's first day and their last. (Step 6)
