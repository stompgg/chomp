# CPU personas: play styles and plans over the Hell search

Status: prototype complete in the Rust arena (`strategies-rs`). Not yet ported to munch. The design log
and Owen's decisions are in `notes/persona_styles_plan.md`; this file is the current spec and results.

## Goal and bar

Hard (`heuristic`, munch `HardCpu`) and Hell (`search-shipped`, munch `maximin`) differ in strength, not
in character: a player cannot tell what kind of opponent they face. A persona is a CPU with a visible,
learnable habit that differs from Hell's play, at about Hell's strength.

A persona ships if, on the team it ships with:

1. **Distinct**: its signature tell happens at least about 2x as often as Hell's on the same team and games.
2. **Cheap**: it gives up at most a few win-rate points against Hell's own record across the opponent panel
   (search-shipped, nopeek-wc, greedy, heuristic), averaged.
3. **Robust**: it stays within the same budget on an alternate team that fills the same roles.

Each persona plays exactly like Hell wherever its tools are missing (forced replacements, the lead pick,
a team without its pieces), so it can never be worse than Hell there.

## Architecture: the tolerance band

Every persona wraps the PEEKING shipped Hell search (`SearchBot` with `HELL_WEIGHTS`,
`MUNCH_SINGLES_DEPTH`, `MUNCH_SINGLES` beam). On a free decision it runs the search once through
`search::decide_styled`, which hands the policy a `RootValues`: every root row after the shipped vetoes,
its depth-1 guidance value, full-depth values for the rows the shipped beam deepened, the shipped pick
(`hell`), and `deepen(i, floor)` to get any other row's full-depth value on demand.

`persona::band_pick(rv, forbid, hard, pref, delta, cat)`:

1. Drop forbidden rows. If Hell's pick is forbidden, deepen up to 2 allowed rows (best guidance first)
   and use the best one that is within `cat` of Hell's value as the reference. If none is, the
   catastrophe margin brings every soft-forbidden row back for this turn. `hard` forbids never return.
2. Walk the allowed rows in preference order (ties by guidance value). The first row more preferred
   than the reference whose full-depth value is within `delta` of the reference's is played. At most
   3 extra rows are deepened per decision, and only rows whose guidance is within `max(delta, cat)` of
   the best guidance value are considered.

Preference is an ordering, not a score blend, so the search cannot absorb it. `delta = 0` plays Hell.
The cost of a persona is bounded per turn by `delta` (preference) and `cat` (forbids), in eval units.

## Play styles (`persona.rs`, `StyleBot`)

Both classify each root row for the active (attack with estimated damage against the mon that will be in
front, using the peeked switch target; the mon's curated setup move from `better_cpu_config`; other
status; switch; rest).

### Sweeper: sets up on entry

* Rule 1 (on): on a fresh stint, its curated setup move is the most preferred row until used once. Setup
  moves are a `Setup` role in `plans::ROLES` (the heuristic's curated list, by name), so a pinned loadout
  can put them in any lane.
* `delta = 20`, `cat = 120`, rules mask `1`.
* Off by default: rule 2, no switch while boosted (about -2.5 points on the showcase team), and rule 4,
  attack-first ordering (about -3 on drafted teams).

### Brawler: never rests, swings big, finishes with priority

* Rule 1 (on): rest is forbidden while an attack is affordable.
* Rule 4 (on): preference = priority attack that KOs, then attacks by estimated damage, then status,
  then rest/switch.
* `delta = 10`, `cat = 120`, rules mask `5`.
* Off by default: rule 2, never switch voluntarily. It was the original identity and cost about 15
  points on the showcase team.

## Plan personas (`plans.rs`, `PlanBot`)

A plan (`PlanDef`) is data plus small predicates over a `Board` (the CPU's view of the pieces):
`support` (the team can run it), `enable` (instances bound to pieces on the board), `step` (this turn's
preferred / forbidden actions), `pick` / `check` / `observe` (did the main piece fire, did it pay off,
abort causes), `horizon`, `cooldown`, `reach` (what a rollout must reach) and `flavour` (selection order).

**Roles, not mons.** Plans bind ROLES (`ROLES`: status source with chance, cash-in, mutual cost, field
setter / user, force-switch, self-pivot, trap per habit, charge / release / spend), so any team member
that fills a role enrolls. A new mon joins by adding rows. Mon-specific mechanics (Chronoffense,
Baselight) are name-keyed roles. Field and charge state come from existing Engine getters (global
effects, globalKV, mon effects).

**Selection** runs at plan boundaries only. Each enabled instance (up to 3) is rolled out 4 turns on 1
fresh salt (2 doubled the selection cost for the same strength), the persona at depth 2 with the plan forced, against a blind `heuristic` player model, next
to a plain-Hell rollout of the same turns. An instance qualifies if it reaches its payoff in every
rollout and gives up at most `eps = 80` against plain Hell. The best by (flavour, gain) starts.
Selection never sees the reveal.

**Steps** go through the band with `delta = 200`, `cat = 120`. A step whose preference is not taken
twice in a row aborts the plan (`blocked`).

**Does the payoff land?** On a free decision with a plan running, the board simulates one turn of each
of the active's damaging and cash-in lanes against the revealed opposing move on a scratch fork
(`lands`). A lane lands if the opposing side loses HP. Immunities (Math into Cosmic), Blessed (including
Glob's Chosen One on switch-in), a cured prime and the charger falling first all read as "does not land",
and a step never prefers a payoff that does not land. Benched mons, which cannot be simulated from the
front, use type effectiveness against the mon in front. Without this, about a fifth of Clockwork's plans
ended in a release that took no HP (into an immunity, a Blessed target, or a KO before acting).

**Habits** (for traps) come from the opponent's past actions only (`Bot::observe`), never from the
reveal. A trap that the reveal would make free (Rock Pull) is `reserved`: forbidden outside its own
step, and inside the step committed from BLIND root values.

### Alchemist: prime with one mon, cash in with another

* Plans: `prime1` (a specific-status cash-in, e.g. Deep Freeze on frostbite) and `prime*` (any status,
  Grave Affliction). Cross-mon only (`min_flavour = 1`): Pengym's own Chill Out into Deep Freeze is a
  line Hell already plays. A primer must land its status at least 100% of the time (summed over classes).
* Grave Affliction halves both mons' current HP, so it is `Mutual`: the plan only cashes in while the
  target has more HP left than Ghouliath.
* The cash-in is never preferred into the target's revealed switch-out, nor when it would not land.
* Tell: cash-ins per 100 free turns, and the share primed by another mon.

### Trickster: punish a repeated move with Invoke Taboo

(Diverges from the plan log, which kept Hard Reset as a Trickster trap: measured, the persona set it as
often as Hell does, 14.3 vs 14.9 per 100 free turns, for a slightly higher cost. It is parked, not deleted;
`PLAN_UNPARK=1` brings it back.)

* Plan: `taboo`. When the player has used the same move at least 2 of its last 3 times, set Invoke Taboo,
  then keep the matchup (no voluntary switch) so the tabooed move stays tempting.
* Parked: `rest` (Hard Reset as a rest trap; Hell sets it as often already) and `pull` (Rock Pull as a
  switch trap; waits for human switch-rate data).
* Tell: Taboo set per 100 free turns.

### Stormcaller: set a field, then play to it

* Plans: `overclock` (Dual Shock, then Mega Star Blast inside the 2-turn window; no switching out of the
  window) and `chain` (Chain Expansion, then cash the charges with forced switches and self-pivots).
* Parked: `storm` (Summon Storm into Cloud Strike: storm turns netted negative HP).
* Tells: overclocked Mega Star Blasts and Chain Expansion charges used per 100 free turns.

### Clockwork: charge Chronoffense, release it late

* Plan: `chrono`. Anchor Chronoffense, protect the charge (no early release, no voluntary switch: letting
  the search switch out while charging cost about 3 points in tempo), and release once 4 turns have passed
  (BP 20·t² = 320). If the release would not land (immune or Blessed target in front, or Nirvamma falls
  first), keep the charge and allow switching. A benched charged Nirvamma is called back when ripe,
  unless the mon in front is immune.
* Parked: `rise` (Eternal Grudge sacrifice into Rise From The Grave: cost 3-4 points on an alternate team
  for a tell under 2x), `nines` and `baselight` (lines Hell already plays).
* Tell: Chronoffense releases after 4+ turns of charge per 100 free turns.

## Teams

A persona works on any team that fills its roles, and ships with a team SET, not one team (see "Team
sets" below). The showcase teams are hand-built examples where the persona's plans fire often; on-chain
CPU teams pin any loadout (`moveSelections`). Loadouts list moves in catalog order so lanes match the
default loadout wherever the catalog prefix is kept. The showcase and alternate teams are
`arena::NAMED_TEAMS`.

| Persona | Showcase team |
|---|---|
| Sweeper | Malalien (Triple Think / Federal Investigation / Negative Thoughts / Infinite Love), Iblivion (Unbounded Strike / Loop / Brightback / Renormalize), Pengym (Chill Out / Deadlift / Deep Freeze / Pistol Squat), Inutia (Chain Expansion / Initialize / Big Bite / Hit And Dip) |
| Brawler | Gorillax (Rock Pull / Pound Ground / Blow / Throw Pebble), Aurox (Volatile Punch / Gilded Recovery / Iron Wall / Bull Rush), Sofabbi (Gachachacha / Guest Feature / Unexpected Carrot / Snack Break), Volthare (Electrocute / Quickstorm / Mega Star Blast / Dual Shock) |
| Alchemist | Pengym (Chill Out / Deadlift / Deep Freeze / Pistol Squat), Ghouliath (Infernal Flame / Wither Away / Osteoporosis / Grave Affliction), Aurox (Volatile Punch / Gilded Recovery / Iron Wall / Bull Rush), Malalien (Triple Think / Federal Investigation / Negative Thoughts / Infinite Love) |
| Trickster | Xmon (Contagious Slumber / Vital Siphon / Somniphobia / Invoke Taboo), Nirvamma (Hard Reset / Scary Numbers / Chronoffense / Modal Bolt), Gorillax (Rock Pull / Pound Ground / Blow / Throw Pebble), Malalien (Triple Think / Federal Investigation / Negative Thoughts / Infinite Love) |
| Stormcaller | Mulong (Summon Storm / Grand Respite / Thunderclap / Cloud Strike), Volthare (Electrocute / Round Trip / Mega Star Blast / Dual Shock), Inutia (Chain Expansion / Initialize / Big Bite / Hit And Dip), Pengym (Chill Out / Deadlift / Deep Freeze / Pistol Squat) |
| Clockwork | Nirvamma (Hard Reset / Scary Numbers / Chronoffense / Modal Bolt), Ekineki (Bubble Bop / Sneak Attack / Nine Nine Nine / Overflow), Iblivion (Unbounded Strike / Loop / Brightback / Renormalize), Ghouliath (Eternal Grudge / Infernal Flame / Wither Away / Grave Affliction) |

On random drafts with default loadouts, Alchemist and Trickster almost never have their pieces (Grave
Affliction and Invoke Taboo are 5th moves, and the only 100% frostbite primer is Pengym's own Chill
Out), so they play Hell there. Stormcaller finds its pieces on 49% of drafted teams, Clockwork on 27%
(`humanlab --coverage`, 4000 teams). On the three authored CPU teams (`script/cpu-teams.json`, default
loadouts): Mulong/Nirvamma/Ekineki/Inutia supports Stormcaller's chain and Clockwork's chrono;
Ghouliath/Sofabbi/Volthare/Aurox supports Stormcaller's overclock; Malalien/Pengym/Xmon/Glob supports no
plan. Sweeper and Brawler need no pieces beyond a curated setup move (98% of drafted teams have one).

## Team sets

A persona's team set is every team that fills its roles. `arena::role_team` draws a uniform random team
of distinct mons and chooses each mon's loadout (any 4 of its catalog moves, 5th moves included) to
maximise how many of the persona's plans the team supports, ties going to the fewest moves off the
default loadout; a draw that supports no plan is rejected. It reads nothing but `Persona::support`, so a
new mon or role row joins the sets automatically. `humanlab --team set:PERSONA` seats a different set team
in every draft (500 drafts gave 466-494 distinct teams per persona).

Because each mechanic lives on one mon in the current roster, every set is anchored on that mon (Ghouliath
with Grave Affliction, Xmon with Invoke Taboo, Nirvamma, Volthare or Inutia); the other slots vary freely.
Same harness as the Results below, 500 set teams per row; "Hell vs search-shipped on the set" checks that
the set's teams are of normal strength (63.9% on random drafts):

| Persona | Set (most common mons) | vs search-shipped | vs nopeek-wc | vs greedy | vs heuristic | Mean | Hell vs search-shipped on the set | Signature tell (persona vs Hell) |
|---|---|---|---|---|---|---|---|---|
| Alchemist | Ghouliath 100%, Nirvamma 40% | -0.4 | -0.1 | +0.7 | -0.4 | **-0.1** | 58.9% | cross-mon cash-ins 0.54 vs 0.11 |
| Trickster | Xmon 100%, Ghouliath 24% | -2.9 | +0.2 | -0.6 | -0.7 | **-1.0** | 66.0% | taboo set 1.93 vs 0.04 |
| Stormcaller | Volthare 56%, Inutia 54% | -3.0 | -0.9 | -0.7 | +0.9 | **-0.9** | 72.2% | msb-overclocked 1.38 vs 0.35; chain-charges-used 13.15 vs 1.60 |
| Clockwork | Nirvamma 100%, Malalien 23% | +2.2 | -1.3 | -2.1 | +0.2 | **-0.2** | 62.5% | chrono-release-4+ 2.87 vs 0.37 |

All four stay cheap across their sets (mean -0.1 to -1.0) with their tells at 5x to 48x Hell's rate. The
weak one is Alchemist: its cross-mon cash-ins are 5x Hell's but fire about once every four games, because
Grave Affliction is the only cross-mon cash-in in the roster. Neither lower primer bars (50%, 30%: more
teams qualify, each with fewer primers) nor longer rollouts or a looser `eps` moved that rate past 1.1 per
100 free turns, so its defaults stay; it is most visible on status-rich teams like its showcase team (2.5).

In production the CPU's teams come from `CPU_TEAMS` and munch's `buildCpuOpponentTeam` (random, counter,
mirror, stacked; default loadouts). A persona ports with a set builder: draw a random team, choose its
loadouts with `role_team`'s rule, and fall back to plain Hell (or a style bot) on teams outside every set.

## Results

Final measurements: `humanlab`, 500 drafts per row, every draft played twice with seats swapped, pilots
peek (as the production Hard/Hell CPUs do), opponents blind. Each cell is the persona's win rate minus
Hell's (`search-shipped`) on the same games and team, in points; per-cell 95% CI is about ±1.5-3 against
the weaker opponents and ±3-3.5 against search-shipped. "Mean" averages the four opponents. Tells are per
100 free turns unless given as a share; "drafted" plays random drafts, "drafted (supporting)" only
drafts whose team fills the persona's roles. Raw tables: `notes/persona_style_eval.txt`.

| Persona | Team | vs search-shipped | vs nopeek-wc | vs greedy | vs heuristic | Mean | Signature tell (persona vs Hell) |
|---|---|---|---|---|---|---|---|
| Sweeper | showcase | -5.5 | -2.9 | -1.1 | -1.0 | **-2.6** | setup on entry 52.3% vs 29.8% |
| Sweeper | sweeper-b | -0.2 | +0.5 | -2.6 | -0.3 | **-0.7** | setup on entry 36.8% vs 18.1% |
| Sweeper | sweeper-eki | -6.0 | -3.6 | -0.1 | -1.9 | **-2.9** | setup on entry 51.1% vs 25.2% |
| Sweeper | drafted | +0.4 | +0.4 | -1.4 | -0.5 | **-0.3** | setup on entry 42.5% vs 21.8% |
| Brawler | showcase | +0.8 | -2.0 | -1.9 | -2.8 | **-1.5** | rest while able 0.9% vs 9.2%; max-damage 70% vs 46% |
| Brawler | brawler-b | -1.9 | -4.1 | -1.4 | -1.4 | **-2.2** | rest while able 0.8% vs 8.3%; max-damage 69% vs 52% |
| Brawler | brawler-eki | -8.7 | -1.4 | -0.8 | -1.3 | **-3.0** | rest while able 0.8% vs 10.1%; max-damage 66% vs 39% |
| Brawler | drafted | +8.1 | +2.3 | +0.1 | -0.5 | **+2.5** | rest while able 0.6% vs 9.2%; max-damage 74% vs 56% |
| Alchemist | showcase | -3.8 | -0.9 | +0.3 | -0.8 | **-1.3** | cross-mon cash-ins 1.27 vs 0.32 (all cash-ins 2.49 vs 1.53) |
| Alchemist | alchemist-b | -6.3 | -1.6 | -0.3 | -1.1 | **-2.3** | cross-mon cash-ins 1.05 vs 0.13 (all cash-ins 1.09 vs 0.17) |
| Alchemist | alchemist-c | -0.7 | +0.3 | +0.0 | +0.0 | **-0.1** | cross-mon cash-ins 0.11 vs 0.02 (all cash-ins 0.13 vs 0.04) |
| Alchemist | drafted | +0.0 | +0.0 | +0.0 | +0.0 | **+0.0** | cross-mon cash-ins 0.01 vs 0.01 (all cash-ins 0.19 vs 0.19) |
| Trickster | showcase | -2.5 | -1.4 | -0.2 | -1.2 | **-1.3** | taboo set 2.62 vs 0.34 |
| Trickster | trickster-b | -1.8 | -1.0 | -0.7 | -0.8 | **-1.1** | taboo set 3.19 vs 1.05 |
| Trickster | drafted | +0.0 | +0.0 | +0.0 | +0.0 | **+0.0** | taboo set 0.00 vs 0.00 |
| Stormcaller | showcase | -3.1 | -1.4 | -1.0 | -0.2 | **-1.4** | msb-overclocked 2.99 vs 0.72; chain-charges-used 21.05 vs 1.61 |
| Stormcaller | stormcaller-b | -3.8 | -0.7 | -0.5 | +0.2 | **-1.2** | msb-overclocked 2.79 vs 0.84; chain-charges-used 21.66 vs 2.80 |
| Stormcaller | stormcaller-c | +0.1 | +0.1 | -1.1 | -0.2 | **-0.3** | chain-charges-used 25.92 vs 2.00 |
| Stormcaller | drafted (supporting) | +0.1 | -1.2 | +0.1 | -0.5 | **-0.4** | msb-overclocked 1.46 vs 0.37; chain-charges-used 14.64 vs 1.50 |
| Clockwork | showcase | -1.5 | -1.4 | +1.1 | +0.1 | **-0.4** | chrono-release-4+ 2.88 vs 0.38 |
| Clockwork | clockwork-b | -0.5 | -3.7 | -2.6 | -0.2 | **-1.8** | chrono-release-4+ 2.99 vs 0.56 |
| Clockwork | clockwork-c | -2.5 | -0.4 | -0.1 | -1.0 | **-1.0** | chrono-release-4+ 2.53 vs 0.33 |
| Clockwork | drafted (supporting) | -0.9 | +0.9 | +0.1 | -0.4 | **-0.1** | chrono-release-4+ 2.67 vs 0.30 |

Every persona clears the bar on its showcase team: mean cost between -0.4 and -2.6 points, signature tell
1.75x Hell's (Sweeper's setup on entry, about 2x on the other teams) to 13x (Chain Expansion charges).
The largest single cells are against Hell itself on the alternate Ekineki teams (Brawler -8.7, Sweeper
-6.0) and Alchemist's alternate team (-6.3).

Changes from the first prototype tables, same harness: Sweeper and Brawler on their showcase teams went
from -13.4 and -16.3 to -2.6 and -1.5 (the default rule masks); Clockwork from -1.6 to -0.4 on its
showcase team and from -4.2 to -1.8 on `clockwork-b` (the `lands` probe, parking `rise`); Alchemist from
-3.7 to -2.3 on `alchemist-b` (the `lands` probe and the Mutual gate).

Worth a look outside the personas: Brawler's damage/priority ordering beats Hell head-to-head on random
drafts (+8.1 here, +4.1 on another seed in the earlier tables). As a tie-break inside a 10-unit band it
may be a strength change for Hell itself.

## Porting to munch

munch already registers non-difficulty persona CPUs (`stall`, `mirror`) next to `maximin` (Hell) in
`src/app/services/cpu/registry.ts`, reached through `getCpuStrategy`. A persona ports as another key:

1. `MaximinSearchCpu` needs the `RootValues` seam: after the shipped root vetoes and guidance pass,
   expose every root row with its guidance value, the beam's full-depth values, the shipped pick, and a
   `deepen(row, floor)` that runs the same deep search on one more row. With no policy, it must pick
   exactly what it picks today.
2. `band_pick` and the style classifiers port as pure functions over that seam.
3. Plan personas also need per-battle state (running plan, cooldowns, habit log, prime sources): it lives
   in the caller-owned `StrategyState`, like every other munch strategy state. Selection rollouts need a
   fork, the `HardCpu` heuristic as the blind player model, and depth-2 search. The `lands` probe is one
   forked turn per damaging lane.
4. Think time (arena, against non-searching opponents): Hell about 0.7-1.6 ms per decision; the styles
   add about 0.4 ms and the plan personas about 0.3-0.8 ms (each selection costs about 2 ms and runs only
   at plan boundaries; the `lands` probe is a few forked turns).

The Rust arena stays the place to measure changes: `bin/humanlab.rs` (strength and tells, seat-swapped
twin drafts, `--team NAME|drafted:PERSONA`, `--coverage`, `--narrate N`), with raw tables in
`notes/persona_style_eval.txt`.

## Archetype round (trajectory metrics)

`bin/trajlab.rs` measures what a persona does to the game rather than how often it plays one
hand-picked move. Each candidate, Hell, and Hell on other game salts (the floor) play the same
drafts in both seats, every run on its own salts; games are cached per (pilot, team set, opponent,
drafts, seed, overrides), so Hell's runs are played once per team set (about 3x faster per
candidate). Families, each a distance or a mean against Hell:

* **boards**: total-variation distance between the board states at the pilot's free decisions and
  Hell's (fields up, own / opposing boost, active statuses, statused opposing mons, own active's
  acquired effects), minus the floor's; **board breadth**: distinct signature boards (>= 5x Hell's
  rate, >= 20 visits) reached per game.
* **combos** / **combo breadth**: the same over consecutive own free actions (move sequences).
* **payoff swing**: HP swing in the 5 turns after an own non-damaging move, vs Hell's; **payoff
  hits**: such investments followed by a big hit (40% of a mon in one turn, or a KO).
* context: game arc (HP advantage vs Hell at turns 3-15), lead changes, turns, distinct moves.

Distances are tested with a permutation null (candidate and floor games exchanged per unit), means
with a paired bootstrap. A persona is **distinct** when a family is significant AND above its
practical minimum (boards / combos 0.03, breadths 0.25 per game, swing 0.02, hits 0.25 per game);
otherwise it is vetoed as similar to Hell. Calibration: Hell scored as its own candidate is vetoed;
Hell with 15% random moves passes boards and combos at -32 points, so novelty is always read next
to cost. `--matrix a,b,c` gives pairwise distances with the same test; a pair failing both
boards and combos is **redundant** and the weaker persona leaves the set.

Archetype prototypes (`archetypes.rs`): role-tag orderings through the band at delta 40, no mon
named; outside its own rule every row ties, so the band keeps Hell's pick.

Results, random drafts unless noted, 150 drafts x 4 opponents (win diff is noisy, about +-3:
humanlab is the strength measure):

| Persona | Win diff | Families passed | Decision |
|---|---|---|---|
| Ramp | +1.5 | boards, board breadth, combos, combo breadth, payoff swing | keep (the only one strong on boards AND payoffs) |
| Countdown | +2.0 | boards, board breadth, combos, combo breadth, payoff swing | keep |
| Field Lord | +0.0 | boards, board breadth, combos, combo breadth | keep |
| Stormcaller (its set) | -1.3 | boards, board breadth, combos, combo breadth | keep |
| Clockwork (its set) | +1.8 | boards, board breadth, combos, combo breadth | keep |
| Brawler | +2.1 | boards, combos, combo breadth, payoff swing | keep |
| Hexer | -0.2 | boards, combos, combo breadth | keep |
| Sweeper | +0.6 | boards, combos, payoff hits | keep (weak boards) |
| Fortress | -2.4 | boards, combos | marginal |
| Trickster (its set) | -0.3 | combo breadth | sequences only (Invoke Taboo lines) |
| Martyr | -0.9 | combos | drop: boards identical to Hell, combos barely above the minimum |
| Saboteur | -2.4 | boards, combos, combo breadth | drop: redundant with Hexer (boards +0.029, combos +0.007), weaker |
| Ace, Snowball | ~0 | none | vetoed at delta 40 and 150 |
| Alchemist (its set) | +1.0 | none | vetoed |

Redundancy (`--matrix`): on random drafts every pair of live personas is distinct except Hexer and
Saboteur. On Clockwork's and Stormcaller's sets, Ramp reaches nearly the same boards as the
specialist (+0.022 and +0.030) but plays different sequences: it runs their plans inside its union.
Clockwork vs Countdown and Stormcaller vs Field Lord are distinct on the specialists' own sets.

Gaps: only Ramp, Countdown and Brawler improve the payoff swing; the other new archetypes create new
boards and sequences without converting them. Wider bands raise novelty and cost together (delta 150:
Saboteur -19, Hexer -9.5, Field Lord -4).

## Speed and cash-ins (round 3)

**Persona think time** (single thread, vs greedy, 60 drafts; Hell is 0.55-0.67 ms per decision):

| Persona | Before | After |
|---|---|---|
| Sweeper | +23% | +5% |
| Brawler | +34% | +12% |
| Hexer / Field Lord / Countdown | +27-42% | +15-24% |
| Ramp | +56% | +37% (before one salt) |
| Clockwork / Stormcaller / Trickster | +27-79% | selections 1.6-1.9 ms -> 0.7-1.4 ms (one salt: about half again) |

* Band bots asked the search for exact guidance within `max(delta, cat)` (120) even when their
  preference band is 10-40; outside the band, guidance comes back as an upper bound that
  `band_pick` gates safely and deepens on demand, so the band is now `delta`. Decisions were
  bit-identical for Sweeper, Countdown, Fortress and Ramp, and moved 0.04 points for Brawler.
* Plan selection rolls the plain-Hell baseline only once an instance qualifies, stops an
  instance at its first missed payoff, and skips instances whose flavour can no longer win:
  bit-identical decisions (checked on Clockwork, Stormcaller, Trickster), 20-40% cheaper.
* One rollout salt instead of two: selection cost halves; Clockwork +0.5/+0.2 vs +1.0/-0.2 and
  Stormcaller -4.0/+1.3 vs -3.3/+1.3 (vs search-shipped / heuristic, 300 drafts), within noise.
* Board building and the `lands` probe are negligible (0.002 / 0.003 ms per decision).

**Search** (beyond PR #88's changes): the runtime's keccak memo skipped inputs of 192 bytes or
more, and the six-word tagged encodings (`abi.encode(rng, player, mon, "CARROT_HARVEST")` is exactly
192 bytes; Preemptive Shock's likewise) always missed: Carrot Harvest's round-end roll was 7.4% of
Hell's search. The memo now holds inputs up to 256 bytes: 8.4% fewer instructions for the same games
(callgrind, 3 drafts), bit-identical by construction, runtime tests pass.

**Cash-ins.** Hexer now cashes a status in: a status-conditional move (mutual only while it trades
up), the free turn a sleeping or zapped target hands over (any investment), or stalling for the
ticks of burn / frostbite / panic (guard when hurt, rest when out of stamina). Field Lord plays to
its own field: switch-ins under Chain Expansion, Cloud Strike in its storm, Mega Star Blast in its
overclock, rests under its Hard Reset. Measured against the same persona with `ARCH_CASH=0`:

* Field Lord: Chain Expansion charges used 5.5 vs 4.7 per 100 free turns (Hell 0.7), overclocked
  Mega Star Blast 0.78 vs 0.28, Cloud Strike in its storm 0.13 vs 0.05; combo breadth 0.51 vs 0.25.
* Hexer: cash-ins are on offer in about 4% of decisions (the roster has few status payoffs on
  default loadouts); combo breadth 0.68 vs 0.39, payoff swing -0.014 vs -0.027.
* Strength within noise for both. The generic HP-swing metric barely moves: field payoffs (heals,
  chip, rests) are small in HP terms.
