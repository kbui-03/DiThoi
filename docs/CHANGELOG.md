# Changelog

What the app does, and what is known to be wrong with it. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

The project went into git on 12 October 2026 with everything below already
built. Nothing before that was versioned, so the first entry describes the
current state as a whole rather than a list of commits.

**v1** is the first iteration: the 1.0 build that went into git, plus every
fix from the October review, closed on 7 November 2026. **v1.1** is the to-do
list from the November review that followed it. When an item lands, tick it
and move its line into Added / Changed / Fixed under a v1.1 release heading.

## [v1.1] — unreleased

### Added

- **"Before you go" on Today, in the last week.** Under the itinerary, one
  line each for Papers ("6 · passports not scanned"), the show-this cards,
  the money (the budget and how many currencies) and the second phone, each
  worked out from the trip and each the way to it: Papers and Money switch
  tab, the second phone opens the Trip screen. Nothing is ticked by hand
  (`departureLines`).
- **"Same place as last night?" in the meeting point picker.** While
  yesterday's point is still this stop's, it is one tap at the top ("keep
  it", the same write as Today's "still here"). Remembered places are listed
  by stop: "Here in Chiang Mai" first, then "Earlier on the trip", each with
  its city. In a new stop the fields open empty instead of on the last
  city's gate.
- **Forgetting a meeting place.** Hold a remembered place and "Forget" it:
  off the picker and the book's meeting pages on both phones, until somebody
  agrees it again. A synced tombstone (`forgottenMeetingPlaces`), because the
  history unions. Tonight's point can't be forgotten.
- **"We didn't go" on the trail.** Under "I'm standing in it" ("We're not
  going" while its days are still to come), after a question that names the
  letters sealed to that stop. The stamp stays, unearned and struck through,
  the trail moves on, and tapping it arrives after all or puts it back. A
  letter sealed to the last stamp opens once every stop that wasn't skipped is
  stamped; if skipping the final one would open it, the question says so. The
  book's stamps page says "You didn't go to Huế." (`Stamp.skippedOn`).
- **Placing a stop the city list doesn't know** (carried over from v1). "Not
  on the map yet · place it", on the trail and in the itinerary sheets, opens a
  full map under a fixed cross, with the nearest town said from the bundled
  list so it works offline. The stop then has a distance, a mark ahead and the
  arrival nudge before anybody stands in it (`PlaceStopView`).
- **A moment you can read.** Tapping one opens its photo, line, day, place and
  a small map, with "edit" in the corner (`MomentReadView`); hold still edits or
  deletes. An unfinished one still opens the editor.
- **Tonight's page keeps itself.** A draft per night, in the trip's own file,
  written half a second after the last change and whenever the app goes quiet
  (`PageDraft`, `keepDraft`). A dead battery or a killed app costs nothing.
  Closing or swiping no longer asks "Throw it away?": the draft waits, Today and
  the Book tab say "not finished", and "throw this page away" is in the
  composer. Changes to a page already in the book wait the same way, and the
  book keeps the saved one until Done. The print file and the finishing sheet
  name the nights a draft leaves out. This phone's only, like the journal.

- **Any currency on an expense.** The sheet uses the setup pickers' chips: the
  itinerary's currencies, home, any other already spent in, and "another…" for
  the rest of the forty. A layover in Singapore or dollars in Cambodia can be
  written down, and once one has been, its chip stays (`expenseCurrencies`).
  The chips wrap instead of squeezing.
- **The other phone is told a settlement is waiting.** The next time it syncs,
  a banner says "Lynn wants to settle ฿1,240", Today has a panel for it until
  it's answered, and Money says whose answer it is waiting on, with "Answer" on
  the button. The one who asked hears "agreed" or "called off". Never the
  observer. It needs sync, so it has only run between two stores in the checks,
  and a phone with the app closed still hears nothing until it's opened.
- **From "Spent today" to the day's lines.** "see today" under the figure, once
  something has been spent, opens the ledger at today. "All" and the countries
  are a chip away.
- **The next country's card before the border.** In the last two days of a
  country Papers has a second row, "Vietnam · tomorrow", with the plugs, the
  two sentences and the emergency numbers (`nextCountryCard`). Its numbers are
  printed but don't dial until they've crossed, and the card says from which
  day they apply. Today's "Thailand is done" panel has a row to the card of the
  country they're now in.
- **The Trip screen says the other phone isn't connected.** Onboarding leaves
  its invite step out where nobody can be invited, and did it silently. The
  screen now says "Lynn's phone isn't connected", that a trip set up on theirs
  is a separate one, and that letters from home can't arrive on this one
  (`secondPhoneNote`). It goes once there is somebody to invite, and leaves the
  letters out on a trip without them.

### Changed

- **"How many nights" is only on a stay,** guessed or chosen, and is a stepper,
  so five and six can be said. Turning the stay into something else hides it
  and writes one line, whatever it was left on (`SpendCategory.nights`).

- **After the trip the Book tab says "The whole trip",** with its days above,
  and "Export · check the print file" is the first thing under it. It said
  "Sixty-one days in" for as long as the trip stayed open.

### Fixed

- **A shelved trip with printed books off offered a book it couldn't open.**
  The row led to "Nothing in it yet. Write one tonight", about a trip that was
  over, and the pages couldn't be read from there. It is "Your pages" now, and
  opens every night to read, front to back and by country (`PagesView`), with
  no preview and no print file. "The book" is offered only where there is one,
  and its line above says "none this trip" instead of "0 pp".
- **"They're in Hanoi" was sometimes the plan.** The observer's home says
  "They're in" only from a pin, with its age ("Since Tuesday"). With no pin it
  says "Due in Hanoi", and that this is the plan. When the plan has moved on
  from the last pin, the line adds "The plan has them in Hanoi by now"
  (`whereabouts`). A stop they skipped is never where they're due.
- **"Their phone last reached wifi 3 hours ago" was this phone's own sync.**
  The letter composer says "This phone last synced 3 hours ago"
  (`letterTravelNote`). Their last contact stays off the payload: it would be
  one more thing home is told about them.
- **The separated panel on Papers looked tappable and wasn't.** The place is a
  button now, marked "change" ("pick one" with nothing agreed), and opens the
  picker Today opens. The copy no longer sends anybody to Today.
- **"We got separated" worked on a closed trip.** `canStartSeparated` and
  `startSeparated()` both ask `isLive`, and Papers leaves the whole panel out.
- **"Go to the Second floor"** (carried over from v1). "the" goes only before a
  spot written in lower case, so it reads "Go to Second floor", and "the north
  end" no longer gets a second "the". "By the ticket windows" isn't somewhere
  to go, so the headline is the place instead. "Which bit of it" stopped
  capitalising every word.
- **The copy argued with the book.** The Book tab said "the book skips them",
  the backfill offer "the book closes the gap" and the preview "the book closes
  over them", about nights the book marks with a line. All three say so now
  (`missedNightsLine`, `backfillReassurance`), and none of them promise it with
  books switched off, or for nights missed at the very end, which have no page
  after them to carry a line.
- **"Your pages" implied the two books meet.** It says "Yours alone. Each of you
  has your own book."
- **The last night was never missed.** `nightDay` stops at the last day, so a
  finished trip with no last page could read "Not one night missed".
- **What day 3 cost changed on day 40.** Every converted figure was worked out
  at today's rate. A line keeps the rate it was written down at now
  (`Expense.rate`), through edits, merges and settling, so the totals, "by
  country", the book's footers and the CSV stop moving, and a settled tab stays
  settled when the baht moves. Lines already in the ledger take the first live
  rate this version sees. The CSV has "Rate per 1 EUR" and "Rate from" columns,
  because a backdated or older line's rate is from a later day than its own.
- **A trip that wouldn't open lost its photos and scans.** The app refused to
  write over the file, and then the tidy-up on the next foreground deleted
  everything the file pointed at. The tidy-up waits until every trip on the
  phone has opened, and the app says "Your trip wouldn't open" instead of
  looking like a first launch.
- **A shelf that wouldn't open was treated as an empty one.** Its books' photos
  were deleted, and the next trip put away was written over it. The file is read
  again, then kept to one side, and the new trip is shelved beside it.
- **Flying west moved the trip by a day.** The start was midnight in the city it
  was picked in, so in New York a trip from Amsterdam was on day 6 when it was on
  day 5, and the book's pages were dated the day before. The start is a day on
  the calendar now (`TripDay`). Trips already saved open on the right day. An app
  left running through a flight picks up the new zone as well.
- **The forecast compared with the wrong thing.** It said "above the trip
  average" about what the budget allows. It says "€278/day, more than the
  budget's €131 a day", "less than", or "right on" when the two print the same.
- **The Save button counted one night of a stay.** Five nights at €900 said
  "owes €450.00" and wrote €2,250 of debt. It says what saving writes now
  (`Expense.owed(nights:)`); the ledger was always right.
- **Empty Money said nothing.** "By country" with no plan says "Nowhere in the
  plan yet. Add a stop →" and opens the plan, and "Recent" says the newest
  lines will be there. A closed trip says so in the past tense, with no link.
- **A switched-off feature showed on Today.** With the shared ledger off the
  spent column is gone and the meeting point takes the row; with nightly pages
  off there is no page row.
- **Old positions were written down for good.** The moment composer and
  `arrive(at:)` take only a fix under 15 minutes old
  (`LocationService.freshFix(at:)`), like every other reader.
- **The meeting point never went stale.** From an earlier night it reads
  "set yesterday · still right?" with a one-tap "still here"; from another
  stop it is not offered on Today, Papers or Separated, and Separated measures
  nothing to it.
- **Pre-trip spending ruined the pace.** Bookings count against the budget but
  not the pace (`pacePerDay`); before departure Money says "Not yet · N days to
  go" and judges nothing, and the forecast waits until something is spent on
  the trip.
- **A page written after midnight was filed under the next day.** Before 05:00
  tonight's page is last night's (`nightDay`), and the composer fixes its night
  when it opens.
- **Papers' "never uploaded" line covered too much.** It sits under Documents
  now, the only part of Papers it is true of.
- **Switching tabs threw each tab away.** The five tabs (and home mode's
  three) are built on first visit and kept, so a pushed screen, the scroll
  position and Money's undo survive a tab change. What happens per visit (the
  budget nudge's count, "you are here") reads `isActiveTab`. Today's "not yet"
  on the arrival nudge is the store's, for the day.
- **Nothing happened at midnight or on resume.** The store republishes on
  `.active` and on `significantTimeChangeNotification` (`dayMayHaveTurned()`),
  and the ending and Separated are re-checked when they change, so a phone
  resumed on the last day gets the ending without a cold launch.
- **Location errors were swallowed.** `LocationService` counts failures. The
  meeting point picker gives up after a failure or 20 seconds ("Couldn't find
  you · try again"), and Separated says "Can't find you" instead of "Finding
  you…" for ever.
- **Helper copy never went away.** "Tap a line to edit it; hold it to delete"
  and its siblings on the trail, Papers and the show-this cards show until the
  gesture is used once, on this phone (`hintsLearned`), and not again on the
  next trip. The trail's says "edit", not "open".
- **Rule drift in `Features/`.** "The whole ledger · N lines" goes through
  `spelledCount`, `budgetComparison` through `Formatting.decimal`, Money's
  forecast is the store's (`moneyForecast`) with its clauses checked, and the
  letter composer reads `store.now`.
- **The docs had drifted.** CLAUDE.md's `Root/` lists the files that exist,
  README's decisions say about forty currencies, and the 1.0 entry's count is
  marked as the first commit's.
- **PR #11 stripped `DiThoi-Info.plist`.** Its comments are back,
  `LSApplicationCategoryType` stays, and the status bar is dark content again,
  on purpose: the app is locked to light paper, and Separated and the crop
  screen flip it themselves.
- **"Today together" named the first hour, not the next.** At 6pm it still
  said the 8am breakfast. It names the hour under way ("now", for an hour
  after it starts), the next one ("next · 19:00"), or the evening's last
  ("last tonight"), redrawn every minute (`todayTogether`).
- **The letter card never left.** "A letter opened itself today" shows the
  newest letter on the night it opened, small hours included
  (`letterOfTheNight`), then only in the letters row.
- **The header named the holder instead of the place.** Both phones say the
  city; the name is left only where no stop covers today.
- **The meeting point opened for editing on a read-only trip.** The column is
  a door only where the trip is live, not read-only and not the observer's,
  and `setMeetingPoint` refuses a closed trip and says so, so the picker's
  success haptic plays only when the point was kept.
- **A skipped stop blocked the rest of the trail.** `nextStamp` was the first
  unearned one whatever happened; it steps over a skipped stop now.
- **An archived trip's trail hid its moments.** They are listed and can be
  read; only the ways to make, edit or delete one are gone. A trip with none
  draws no heading.
- **An arrival could be taken back by the other phone.** Stamps merged by the
  later edit alone, so a phone that renumbered or skipped a stop minutes after
  the other stood in it un-earned the stamp, with its letter still open. An
  earned stamp now outranks any later copy that isn't
  (`mergedKeepingArrivals`); a removal still wins.
- **A letter could say it opened in a stop they skipped.** One that opens on
  a skipped stop's planned days names no place.

### Checks

- **A check that couldn't start ended the whole run, and the run still said it
  had passed.** Seventeen guards left with `return`, which skipped everything
  after them and exited 0. They leave their own section now, the rest still
  runs, and any failure exits 1. A bare `return` there no longer compiles.
- **A dozen checks passed whatever the code did.** They compared a value with
  itself, or used a fixture that already agreed. Each was rewritten, then seen
  failing with its rule broken on purpose. Two were testing copies of rules
  that lived in views, so Separated's headline (`separatedHeadline`) and
  whether a shelved trip offers its book (`hasBookToReopen`) are the store's
  now. Neither changed on screen.
- **Letters, moments and documents are checked for any read-shaped field,** as
  well as `updatedAt` and `deletedAt`, by part of the name.
- **1,799 assertions, from 1,972.** Nothing stopped being covered: the exchange
  rate checks ran four times for each of 42 currencies and are three now, each
  naming the currencies that fail, and the exact repeats are gone. How to write
  one that can fail is in [architecture.md](architecture.md) §6.1.
- **1,841 with the Money fixes.** Six of the new rules were broken on purpose.
  Two breaks got through, so the rate kept through a real sync round and through a slow
  answer to a settlement have their own checks.
- **1,872 with the Book fixes.** Eleven of the new rules were broken on purpose,
  and every one was caught.
- **1,901 with the Papers and Separated fixes.** Eleven of the new rules were
  broken on purpose, and every one was caught.
- **1,936 with the Home mode and Onboarding fixes.**

## [v1.1] — to-do

From a page-by-page review on 7 November 2026, read against the code rather
than the screenshots (several screenshots are months older than the code).
**Must** means it breaks something a screen promises or files something in
the wrong place; **should** means it is wrong or rough, but nothing is lost;
**nice** is a missing feature or a missing link between two parts of the app,
judged against "does it survive week five?" and against the privacy posture.
Items carried over from the v1 known issues say so.

### Everywhere

- [ ] **Must · CloudKit has never run, so the letters from home cannot reach
  the travellers.** The observer's half of the product, and the pairing that
  makes two phones one trip, work only on one phone. Everything else on this
  list is smaller than this. (expansion §2.0; needs the paid membership.)
- [ ] **Should · The screenshots have gaps.** The sample-trip era shots (Lynn
  and Emmie, the phase-1 set, the print order and handoff) were deleted on
  7 November 2026, and `10-trail.png` re-shot; Today is the `v11-` set. Nothing
  current shows onboarding (who, names, writing to, first stop, the trip),
  the print file, the book reader at AX size or the ending at AX size, and the
  October shots still read "synced just now". Re-shoot every route
  (CLAUDE.md, §6.3). The Everywhere fixes added screens no shot has: the pin
  row's "Couldn't find you", Separated's "Can't find you", and Money, the
  trail and Papers with their helper lines gone. The Today fixes are shot at
  the default size only (`v11-today-*`, `v11-meetingpoint-*`): the countdown
  and the picker's two lists still want an AX pass.

### Score

**6.5 / 10** on 7 November 2026. As a one-phone travel journal, ledger and
papers wallet it is close to an 8: the model layer is unusually careful (1,745
checks, privacy enforced by types rather than by promises), the copy is honest
about almost everything, and the October review's fixes are real. It loses the
rest because the thing that makes it *this* app — two phones as one trip, and
letters from home that open when they arrive — has never run, and because the
two nightly rituals it is built around (the page and the meeting point) both
break on the clock: the page after midnight, the meeting point after the first
day.

## [v1] — 2026-11-07 — the first iteration

Everything in **[v1 · base]** below, plus the October review's fixes.

### Added
- Tapping the day widget during the trip opens tonight's page, or tonight's
  written page to edit. Before departure, after the trip, on the observer's
  phone or with pages switched off, it opens the app as before. The link,
  `dithoi://tonight`, carries no trip data.
- The whole ledger. "The whole ledger · N lines" under Money's recent lines
  opens every line, grouped by day with each day's total, filterable by
  country and settlements. Older lines can be edited and deleted from there.
- A decimal key. Currencies with cents get "." where "000" was, so €3.50 can
  be typed; baht, đồng and won keep "000". Lines with cents can be edited.
- "When" on the expense sheet: today, yesterday, any earlier day of the trip,
  or before you left. A backdated line is filed under where you were that
  day.
- Settling up on one phone. While the build has no sync, "We're both here ·
  clear it" proposes and agrees in one step, after asking whether the other
  traveller is there. The settlement is marked as agreed together.
- "Export as a spreadsheet" at the bottom of the ledger: a CSV of every line,
  home money at today's rates, shared and then deleted from the phone like
  the book.
- Renaming a stop and editing a country. "rename" on each stop row keeps the
  stamps on it and the cities their letters are sealed to. "edit" on each
  country opens one sheet for its name, its currency and removing the whole
  country. Renaming a country re-stamps the lines spent on that visit, and a
  new currency leaves every line already spent in its own.
- Typed stops get a position from a city list bundled with the app (GeoNames,
  cities over 15,000 people, CC BY 4.0, credited in Settings). The list is
  searched only inside the stop's own country. The arrival nudge, the distance
  to the next stop and the map ahead now work on a trip nobody packed. The
  stop sheets say whether a stop is on the map.
- "Pin where I'm standing" in the meeting point picker. The pin goes with the
  place to both phones, and Separated measures to it: "700 m north-east of
  you". A remembered place keeps its own pin.
- "We got separated" on Papers with no meeting point, wherever the app knows
  the country's emergency numbers. Separated then shows those numbers and the
  two phrases.
- The day screen links to that night's page and that day's moments.
- "Stamps with no stop" at the top of the plan editor, for a stamp whose stop
  was removed on the other phone. Each one can be put on a stop or let go.

### Changed
- The observer's home screen draws the travellers' trail, the same drawing
  as the shelf and the book, once there are two pins. It used to show a
  hatched placeholder. "Pins only · never a live position" stays under it.
- New letters are signed with the observer's name, or left unsigned if no
  name was given. A draft still signed "— me, obviously" takes the name when
  it's opened; sealed letters keep what they say.
- The ending's last line says how long the trip was ("ten days", "three
  weeks", "two months") instead of always "two months".
- Papers has one "Trip" row where setup, sharing and the shelf were three. It
  opens a Trip screen holding the three.
- Separated only follows the phone while the meeting point is pinned. An
  unpinned point says to use the written directions.
- Tapping a ledger line opens it to edit, with "Counts as" chips for its
  category; holding it deletes. Tapping used to cycle the category in place.
  New expenses show the chips too, with the guess from the note selected.
- "Nudge" on Settle up is "Check for X's answer", with when it last checked.
  It only ever re-ran sync.
- Today says where the next sealed letter opens, under the letters row.
- The trail's closing line ("X is the last one, and it's just a stamp") is
  gone.
- Day plans are filed by stop and day-of-stop, not by day number, so dragging
  a stop takes its plans with it. A stop shortened past a written day sets the
  plan aside, and lengthening the stop brings it back. If two phones write the
  same day, the newest is shown.
- Hours sort by their time, with untimed ones last. The drag handles are gone.
- The trail lists earned stamps first, in the order they were earned, then
  the rest in plan order.

### Fixed
- The ending screen came back on every launch from the last day until the
  trip was closed. It now comes up once, and once more only if the dates
  change and the trip has a new last day.
- "It stops asking for a page today" is kept. Leaving the app used to
  re-arm the evening prompt the ending had just cancelled.
- On a blank trip the observer's home screen read "They're in —". It now
  reads "They're away".
- Setup's feature list said books were "8 × 8 in" and stamps "GPS only". It
  now says "8.5 × 8.5 in" and "confirmed on arrival".
- Spending with "orapin", "khao" or "soi" in it was filed by the sample
  trip's guesthouse and dinner, and Money shortened "South Korea" to "Korea".
  Both are gone.
- A page written on a trip with nowhere planned stored "—" as its city, and
  the book printed "Day 3 · 4 Aug · —". Pages now store nothing, and a page
  with no city, including one an older build stamped "—", takes the city
  from the itinerary once a stop covers that day.
- Before departure the Book tab said "One day in" and let you write day 1. It
  now says "No pages yet" and when the first one is written, and the store
  refuses a page for any night that hasn't begun.
- The "Yesterday has no page" offer promised the photos "sorted by hour",
  which the app can't do: its access to Photos is add-only.
- Separated's direction read backwards: "north-east of the meeting point"
  when the meeting point was north-east of you.
- Separated said "Finding you…" for ever, because no meeting point had a
  position to measure to.
- Show-this cards keep the screen awake while they're held out.
- An emergency number that doesn't parse is printed and dials nothing. It
  used to dial 112.
- The sharing screen's headline said "Invite" when the build can't invite.
- A trip with no budget reads "€810 spent" and "€67 a day so far" instead of
  "€810 of €0" and "exactly on the burn". The bar, the forecast and the empty
  "Is this cheap?" panel are gone, and Money offers to set a budget for the
  first three visits.
- "By country" counts card payments made in the home currency, converted and
  marked "≈", with a line saying why. Settle up lists every currency a shared
  line was paid in, so its rows add up to the net, and counts them instead of
  saying "three currencies". "1 shared items" is "1 shared item".
- Arriving opens the letters written from home. Letters sealed to a stamp, a
  place or the last stamp opened on the next wake, off screen; the stamp
  screen now shows every letter that opened, one row each. "Arriving here
  opens a letter" asks the letters, and never counts one whose condition was
  withheld.
- The empty trail map frames the itinerary instead of Bangkok, and with no
  stop it can place it shows a frame saying what fills it.
- The last stamp no longer says "0 km" when no stamp has a position.
- The dashed rule between sealed letters is a line, not a zigzag.
- Removing a stop takes its unearned stamps with it. They used to stay "next"
  on the trail, reachable from no editor, and blocked every letter sealed to
  the last stamp. The confirmation names the stamps, the sealed letters and
  the day plans that go. A removal that would complete the trail is refused,
  as removing the last stamp is.
- Before departure the first stop no longer says "you're here"; it says when
  it starts.
- The "clear this day" note sits on the paper, not on a white band.
- The location copy on the sharing screen and Separated said only Separated
  reads where you are. It now names moments, pins and the trail, and says a
  pin's spot is the one that leaves the phone.
- Turning a feature on or off no longer re-stamps the shared settings, so it
  can't carry this phone's budget over the other phone's newer one.
- "1 nights", "1 days", "1 places" and the like: every count that can reach one
  goes through `Formatting.spelledCount`, including the hand-written
  `== 1 ? "" : "s"` ternaries in `Features/`. The widget, which can't see
  `Formatting`, keeps a ternary.
- The sync line no longer says "synced just now" when nothing has left the
  phone. With CloudKit off, sync and letters use CloudKit's switched-off
  transports instead of the loopback, so screens read "on this phone",
  Settings gives the reason, and "Sync now" is gone until there is something
  to sync with.
- No plaintext copies outside the protected store. The app stopped writing
  `loopback-shared.json` and `letters-*.json`; every launch deletes copies an
  older build left in the container root. The loopbacks the checks use now
  write to `Loopback/`, protected and excluded from backups.
- Moving the start date reaches the other phone. The merge moves the losing
  side's dates into the winning start's frame instead of leaving one ledger
  N days off, and the receiving phone moves its own journal, moments and
  letters. Concurrent edits and deletes keep their usual last-writer-wins.
- About forty currencies instead of six: every country the country card knows
  (Japan, Laos, Cambodia, most of Europe outside the euro, and more), each
  with a built-in rate. Pickers show the likely and home currencies, with the
  rest by name behind "another…"; the home currency can be any of them. A
  fetched table missing one minor currency still updates the rest.
- A new country suggests its likely currency instead of baht.
- No composer throws work away on a swipe or Close. New work asks "Throw it
  away?" first; the day plan keeps its occasion and lodging; a letter saves
  itself as a draft, and an empty one leaves nothing behind. The meeting
  point's "Done" keeps what was typed.
- A photograph picked into tonight's page or a moment survives an app switch
  before saving. The foreground prune used to delete it.
- A document being edited no longer reverts to the saved one after the vault
  re-locks and unlocks.

## [v1 · base: 1.0 (build 1)] — 2026-10-12 — first commit

The version Xcode carries (`MARKETING_VERSION 1.0`, build 1). Never submitted
to the App Store; run on the simulator and on a device through a free personal
team.

### Built

**Setting out**
- Onboarding that asks who is holding the phone first — either traveller, or the
  observer who stays home and writes — and what everyone is called, then the
  trip's name, dates, budget, currency and itinerary. The app ships with no trip
  inside it.
- A returning traveller is asked "where next" first, with a suggested trip name
  and what came along from last time (money, switches, show-this cards), each
  of which can be declined.
- Onboarding ends by offering to pair the second phone with a link that carries
  the trip and the other traveller's slot.

**Today**
- The day, the trip mark as a progress rule, the day's plan, tonight's meeting
  point, what was spent today (tap to add), and tonight's page with the book's
  spine beside it.
- A countdown before departure, "home again" with a way to finish the trip
  after it, a nudge when a country has just ended, "a year ago today" from the
  shelf, and an arrival nudge near the next stop.
- "Today together" is on every phone, with tonight's lodging in it. A phone
  holding letters gets the newest open one above it and an "All 3 · 3 sealed"
  row into the letters whether or not one has opened.
- The meeting sentence drops the possessive when there is no detail, and the
  pace line gives no verdict on a trip with no budget. Its "≈" shows only when
  a rate was used.

**The plan**
- An itinerary of countries and stops stored as day offsets, so moving the
  dates never scatters it. Add, remove, reorder and resize; the days re-flow
  with no gaps or overlaps.
- Per-day plans: a sentence, an occasion, hours and lodging.
- Waypoints (stamps) made on the stop they belong to, with suggested codes and
  repeat-visit handling.

**The trail**
- Earning a stamp, with the stamp screen and any letter it opens.
- Moments: a photo, a line and the phone's position, marked from the trail,
  from Siri, Spotlight, the Action button or an iOS 18 control; "just keep the
  spot" for later; undo on delete; a full list grouped by stop.
- An inline map that opens a full-screen explorable one, "you are here", and a
  replay of the trail drawn in the book's own style.

**Money**
- A shared ledger in six currencies with live rates (and their age on every
  converted figure), splits including custom, categories inferred from the
  note, spend by category, per-country daily rates, a final-country forecast
  and a multi-night shortcut.
- Settling up as propose-then-confirm, written as a transfer that never touches
  the budget.

**The book**
- One photo and one line a night, a few more lines if wanted, up to three
  photos, tags, a question about the day in the empty line, and moments to
  borrow from.
- An evening prompt at an hour learned from when pages get written. No badge,
  no streak.
- A preview with a page bar that scrubs by day, a landscape full-size reader in
  which a page can be changed, a weekly postcard saved to Photos, and the
  interior and cover PDFs at Lulu's 8.5 × 8.5 in hardcover spec, in volumes for
  a long trip.

**Papers**
- Documents with typed fields and scans from the scanner, the photo library or
  a PDF, AES-GCM encrypted, behind Face ID or the passcode, excluded from backup.
- Show-this cards at full brightness, a country card with emergency numbers,
  sockets and two phrases, and a Separated screen for when the two of you lose
  each other.

**Home mode (the observer)**
- Writing letters, sealing them to a place, a day, a stamp or "next time
  they're online", a board of when each should land, and the one that never
  did.

**Many trips**
- Finishing a trip from one sheet — shelve it or throw it away — and a shelf of
  spines between trips. Shelved trips reopen read-only. The next trip can be
  sketched ahead as a plan.

**Outside the app**
- A widget in four families, built from the icon set, and app icons rendered
  from the same arithmetic.

### Privacy, made structural
- The trip is a protected file (`.completeFileProtection`), not a
  `UserDefaults` key.
- Journals, moments, letters and documents are not fields on the sync payload.
- Letters travel on their own one-way channel whose type cannot carry a read
  receipt, sealed to the recipient's key.
- The widget gets one scalar-only value, not the trip.
- Closing a trip deletes its scans and clears its document numbers before it is
  shelved.

### Removed
- **The print handoff.** It reported both books ordered without reaching a
  printer. The app now exports the files and says it doesn't order prints.
- **`NewTripFlow`.** It was a second setup flow, duplicating onboarding. Every
  trip is now set up the same way.
- **The prototype's packed trip.** `SampleTrip.swift` is commented out.
- **Chrome transcribed from the prototype**, such as the signal bar, map sizes
  and pin counts. Every number on screen is computed.

### Not yet run
- **CloudKit sync, pairing and letter delivery** are written and compile, but
  have never executed. They need a paid Apple Developer membership. The merge
  they feed is checked; the App Group does run on the simulator.
- **The camera, the App Shortcut and the iOS 18 control** have never run on a
  device. The simulator has no camera, and `-screen markmoment` drives the same
  route inside the app. A free-team device build is enough to try all three.
- **The widget** has never been added to a real Home Screen, and the Dark and
  Tinted icons have never been seen in the *Customize* sheet. Their renditions
  are confirmed in the compiled `Assets.car`.
- **Nothing has been physically printed.**
- **File protection classes** have not been verified on a locked device. They
  are a no-op on the simulator. That the trip is a file, that a migration lands
  before the old copy goes, and that a refused write is retried are all checked.
- **PDF import has no automated coverage.** Rasterising is `UIImage` work,
  which the macOS checks can't build. What it hands the vault is checked.

### Not built from the designs
- **Per-trip hue on the shelf.** The icon set rotates each archived trip's hue
  at the same lightness and chroma. It needs an exact `oklch → sRGB` conversion
  in Swift.
- **The icon's long-press menu.** It needs a scene delegate, and naming one
  blanks every screen. "Mark a moment" goes through App Intents instead.

### Checks
- `./Tools/run-checks.sh`: 1,304 model assertions at the first commit, all
  passing on macOS without a simulator. The count today is in
  [README.md](README.md#checking-it).

## Known issues

Moved into **[v1.1] — to-do** at the top of this file. The October review's
three open items are there, marked "carried over"; the rest of that review was
fixed in v1.
