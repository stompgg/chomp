# CPU personas: role orderings and plans over the Hell search

Status: prototype complete in the Rust arena (`strategies-rs`), not yet ported to munch. The work before
the final cut stays on the PR branch `origin/claude/intelligent-turing-uyitwz`: commit 83c4f00 holds the
design log (`notes/persona_styles_plan.md`), the per-round tables (`notes/persona_style_eval.txt`),
`bin/humanlab.rs`, and the dropped candidates (Alchemist, Saboteur, Martyr, Ace, Snowball, the band-only
Ramp, and the parked plans); commit d468e80 holds the Sweeper and Brawler as separate style bots, before
they were folded into the orderings.

## Goal and bar

Hard (`heuristic`) and Hell (`search-shipped`) differ in strength, not in character. A persona is a CPU
that stays competitive with Hell but steers games into boards and lines Hell does not reach: the player
should feel "it was setting up for THIS" or "I haven't seen that combo". A persona ships when
its trajectory metrics (below) find it distinct from Hell at a small win-rate cost; one that is not distinct
is vetoed, and of two personas that are not distinct from each other the weaker leaves.

Every persona plays exactly like Hell wherever its rule does not apply (forced replacements, a team
without its pieces, and the lead pick except where a singles lead rule applies: "Singles leads").

## The band (`persona.rs`)

Every persona wraps the PEEKING shipped Hell search. On a free decision it runs the search once through
`search::decide_styled`, which hands the policy a `RootValues`: every root row after the shipped vetoes,
its guidance value, the beam's full-depth values, the shipped pick, and `deepen(i, floor)` for any other
row's full-depth value on demand. `band_pick(rv, forbid, pref, delta, cat)`:

1. Drop forbidden rows. If Hell's pick is forbidden, the best of up to 2 allowed rows within `cat` of
   Hell's value becomes the reference; if none is, the forbidden rows come back for this turn.
2. Walk the allowed rows in preference order (ties by guidance value): the first row more preferred than
   the reference whose full-depth value is within `delta` of it is played (at most 3 extra deepens).

A pick costs at most `delta` against Hell's value, or `cat + delta` when Hell's pick is forbidden.
Preference is an ordering, not a score blend, so the search cannot absorb it; `delta = 0` plays Hell.
Guidance is exact only within `delta`; outside it rows come back as upper bounds, which the walk gates
and deepens on demand. Rows are read once per decision by `persona::row_bases` (lane / switch / rest,
move name, damage estimate against the mon that will be in front, KO, and for a KO whether it acts
first against the revealed move, asked of the Engine's scheduler via `turn_order::singles_first`).

## Roster

| Persona | Kind | Rule | Band |
|---|---|---|---|
| Sweeper | ordering | its curated setup move (`Role::Setup`) first on a fresh stint, once | 20 / 120 |
| Brawler | ordering | no rest while an attack is affordable; a KO that strikes first, then attacks by damage | 10 / 120 |
| Hexer | ordering | status every opposing mon before damage, then cash it in: a status-conditional move (a mutual one only while it trades up), the free turn a sleeping / zapped target gives, or stalling through burn / frostbite / panic ticks | 40 / 120 |
| Fortress | ordering | guard / heal when hurt, rest when out of stamina, chip with status | 40 / 120 |
| Countdown | ordering | cast delayed payoffs (timers, stored hits, lingering fields) | 40 / 120 |
| Field Lord | ordering | play to its own field (switch-ins under Chain Expansion, the field's user under Storm / Overclock, rests under Hard Reset), then set another | 40 / 120 |
| Trickster | plan | read a repeated move, set Invoke Taboo, keep the move tempting | 200 / 120 |
| Stormcaller | plan | set Overclock / Chain Expansion, cash the window (Mega Star Blast; forced switches and pivots) | 200 / 120 |
| Clockwork | plan | anchor Chronoffense, protect the charge, release at 4+ turns where it lands | 200 / 120 |
| Ramp | plan | every plan family plus set-up sweeps, with a selection budget shrinking from 200 to 0 over 10 turns, then the Brawler's ordering | 200 / 120 |

Band = `delta / cat` in eval units. The six orderings share one bot (`archetypes.rs`, `ArchBot`): each
is a rule over the row read and its move roles; outside a persona's own rule every row ties, so the band
keeps Hell's pick (an ordering never borrows another's). The plan personas use the same band for their
steps, and the Ramp plays the Brawler's ordering (without its no-rest rule) once its opening ends
whenever no plan runs. Past turn 10 its budget is 0, so it still starts a plan whose rollout does not
lose to plain Hell.

Five singles-native prototypes (`solo.rs`: Pivot, Pacer, Anchor, Converter, Wildcard) read what the
orderings do not (bench matchups, turn order, the team's best mon, a random order); see "Singles-native
personas" under Results.

## Plans (`plans.rs`)

A plan (`PlanDef`, the `PLANS` table) is data plus small predicates over a `Board`: `support` (the team
can run it), `enable` (instances bound to pieces), `step` (this turn's preferred / forbidden actions),
`pick` / `check` / `observe` (did the main piece fire, did it pay off), `horizon`, `cooldown`, `reach`
(what a rollout must reach) and `flavour` (selection order).

* **Roles, not mons.** Plans and orderings bind ROLES (`ROLES`: status with chance, cash-in, mutual
  cost, field setter / user, force-switch, self-pivot, trap, charge, set-up, debuff, guard, delayed,
  global), so any team member that fills a role enrolls; a new mon joins by adding rows.
* **Selection** runs at plan boundaries only: each enabled instance (up to 3) is rolled out 4 turns on
  one fresh salt, the persona at depth 2 with the plan forced, against a blind `heuristic`, next to a
  plain-Hell rollout. An instance qualifies if it reaches its payoff and gives up at most `eps = 80`;
  the best by (flavour, gain) starts. The baseline is rolled only once an instance qualifies, and an
  instance stops at its first missed payoff. Selection never sees the reveal.
* **Does the payoff land?** While a plan runs, the board simulates one turn of each of the active's
  damaging and cash-in lanes against the revealed opposing move (`lands`): immunities, Blessed, a cured
  prime and the charger falling first all read as "does not land", and no step prefers such a payoff.
* **Habits** (Trickster) come from the opponent's past actions only (`Bot::observe`).
* A step whose preference is not taken twice in a row aborts the plan.

## Team sets

A persona ships with a team SET, not one team: `draft::persona_team_set` draws a random team of distinct
mons and picks each mon's loadout (any 4 catalog moves) to maximise how many of the persona's plans it
supports, fewest moves off the default loadout on ties. Each mechanic lives on one mon today, so every
set is anchored on it (Xmon for Invoke Taboo, Nirvamma, Volthare or Inutia). The orderings need
no set: they read roles found on most drafted teams. In production a persona ports with the same set
builder, falling back to plain Hell on teams outside every set.

## Measuring

The metrics were computed by `bin/trajlab.rs`, since retired (git history has it, before "Arena:
retire analyze, trace and trajlab"). They are now `scripts/persona_metrics.py` (standard library
only) over `bench --events` logs. The log's turn lines carry everything a family reads: the switch
flag, actives with status and boost, actions with move names (and in doubles the target slots),
per-mon HP loss, KOs and fields, plus each game's teams with max HP. A run is a persona and Hell
playing the same drafts, pilots peeking (`--info cand`), with Hell again on another `--seed-base` as
the floor:

    bench --bot clockwork --vs search-shipped,greedy,heuristic --info cand --team set:clockwork --games 300 --events cand.jsonl
    bench --bot search-shipped --vs search-shipped,greedy,heuristic --info cand --team set:clockwork --games 300 --events base.jsonl
    bench --bot search-shipped --vs search-shipped,greedy,heuristic --info cand --team set:clockwork --games 300 --seed-base 20000 --events floor.jsonl
    python3 scripts/persona_metrics.py cand.jsonl base.jsonl floor.jsonl   # --pair a.jsonl b.jsonl for two personas

`--team set:PERSONA` seats the candidate on the persona's team set (one role-filling team per game,
`draft::persona_team_set`, the same teams for every pilot at a seed) against the drafted opponent;
leave it off for the orderings, which need no set.

Families, each against Hell (a persona's free decisions are its seat's turn lines with turn > 0
and both sides acting):

* **boards**: total-variation distance between the abstract board states at the pilot's free decisions
  (fields up, own / opposing boost, active statuses, statused opposing mons, own active's acquired
  effects), minus the floor's; **board breadth**: distinct signature boards (>= 5x Hell's rate, >= 20
  visits) reached per game;
* **combos** / **combo breadth**: the same over consecutive own free actions;
* **payoff swing**: HP swing in the 5 turns after an own non-damaging move; **payoff hits**: such moves
  followed by a big hit (40% of a mon in one turn, or a KO);
* **arc**: HP advantage vs Hell at turns 3-15 (a ramping CPU trails early, leads late);
* **win**: paired per draft against Hell replaying the candidate's own salts.

Distances get a permutation null, means a paired bootstrap, both with the draft as the unit (a
draft's games against the different opponents share the game seed, so they are not independent;
exchanging single games made two runs of the same doubles pilot read as distinct). The candidate
and Hell share game seeds, so the script measures both from the floor (TVD(candidate, floor) minus
TVD(Hell, floor), candidate and Hell exchanged per draft): measured from Hell directly, a doubles
persona that leaves the opening alone read as LESS distinct than the floor. Pooled distributions
weigh every game equally (a stalled game repeating one pair for 200 turns otherwise dominates).
The board abstraction no longer carries the own active's acquired effects (not in the log), and the
statused opposing mons are those last seen active with a status. A persona is **distinct** when a family is significant AND above its practical minimum
(boards / combos 0.03, breadths 0.25 per game, swing 0.02, hits 0.25 per game). Pairs of personas are
tested the same way; a pair failing both boards and combos is **redundant**. The singles results
below are the script's, over bench (1,000 drafts per run, each played once with the candidate's seat
alternating); the trajlab numbers they replace played every draft from both seats on salted game seeds.
For singles the script also reports the action mix (switch and rest rates, support / Self / Other
moves, repeats, opposing active statused, own active boosted), leads that differ from the base's, game
length and turn caps; none of them is a family.

## Results

### Singles results

Re-measured with `scripts/persona_metrics.py` over `bench --events`, replacing the trajlab table
(150 drafts x 4 opponents, one of them since retired, and an unpaired win measure):
- 1,000 random drafts x 3 opponents (search-shipped, greedy, heuristic), `--info cand`; 3,000 games
  per run. Base: search-shipped. Floor: the base on `--seed-base 20000`.
- *Set* rows: the persona, the base and the floor all on the persona's team set (`--team set:NAME`).
  Trickster, Stormcaller and Clockwork are measured on their sets; the Ramp on random drafts (its own
  set row is for reference).
- *Win*: the paired per-draft score difference against the base, in points, with its 95% interval.
- *Distinct*: families significant and above their minimum, with their values.
- *Early*: boards / combos on turns 1-3 before any KO (the singles high-stakes subset). Every persona
  is significant on both except the Trickster on random drafts (Hell) and on its set (combos only).
- *Other*: the singles action mix against the base (per free decision; support = non-damaging share
  of own moves), significant and at least 1pp.
- *Caps*: games ending on the 300-turn cap out of 3,000 (the base: 6 on random drafts).
- *Cost*: decision Ir against the shipped search's in the same games (callgrind, 8 games vs the base;
  the set personas on their sets), after the idle skip (Cost, below).
- *Payoff swing* is read in trajlab's units here (`payoff swing (mons)`, the family's original
  definition; the script's share-unit row is about 4x stricter under the same 0.02 minimum).

| Persona | Win [95% CI] | vs shipped / greedy / heuristic | Distinct families | Early boards / combos | Other (sig.) | Caps | Cost |
|---|---|---|---|---|---|---|---|
| Brawler | +0.9 [-0.5, +2.4] | +1.9 / +0.7 / +0.3 | boards +0.050, combos +0.170, combo breadth +0.41, payoff swing +0.041 | +0.043 / +0.235 | rest -6.2pp, support -5.9pp, switch -2.6pp, 2.1 turns shorter | 3 | 1.30x |
| Countdown | +0.2 [-0.9, +1.3] | -0.9 / +0.4 / +1.2 | boards +0.087, combos +0.062, board breadth +0.61, combo breadth +0.69, payoff hits +0.32, payoff swing +0.043 | +0.081 / +0.117 | Other moves +1.9pp | 3 | 1.09x |
| Clockwork (random) | -0.6 [-1.4, +0.1] | -0.9 / -0.2 / -0.7 | boards +0.034, combo breadth +0.39 | +0.022 / +0.077 | | 5 | |
| Stormcaller (random) | -1.4 [-2.4, -0.5] | -3.2 / -0.9 / -0.2 | boards +0.078, combos +0.048, board breadth +0.81, combo breadth +0.60 | +0.087 / +0.156 | boosted -3.8pp | 8 | |
| Sweeper | -1.7 [-2.8, -0.6] | -4.7 / -0.4 / -0.1 | boards +0.036, combos +0.052, payoff hits +0.64 | +0.041 / +0.113 | support +5.1pp, boosted +2.3pp | 11 | 1.05x |
| Ramp | -2.1 [-3.5, -0.7] | -3.6 / -2.9 / +0.1 | boards +0.103, combos +0.143, board breadth +0.60, combo breadth +0.99 | +0.140 / +0.372 | support -3.9pp, rest -3.2pp, opp statused -4.1pp | 3 | 1.32x |
| Field Lord | -2.9 [-4.2, -1.8] | -6.3 / -2.1 / -0.4 | boards +0.100, combos +0.074, board breadth +0.52, combo breadth +0.78, payoff hits +0.35 | +0.083 / +0.101 | Other moves +5.2pp, support +3.9pp, switch +1.4pp | 15 | 1.31x |
| Fortress | -3.2 [-4.3, -2.1] | -7.1 / -2.6 / +0.1 | boards +0.042, combos +0.070, payoff hits +0.38 | +0.058 / +0.084 | Other moves +5.4pp, support +4.8pp, opp statused +3.4pp | 5 | 1.17x |
| Hexer | -4.5 [-5.9, -3.1] | -8.0 / -2.7 / -2.8 | boards +0.123, combos +0.168, combo breadth +0.86 | +0.105 / +0.302 | opp statused +7.8pp, Other moves +4.7pp | 10 | 1.31x |
| Trickster (random) | +0.0 | | none (plays Hell exactly) | | | 6 | |
| Trickster (set) | -1.7 [-2.7, -0.7] | -3.6 / -1.2 / -0.3 | combos +0.046, combo breadth +1.14 | +0.000 / +0.019 | support +2.0pp | 2 (base 1) | 1.09x |
| Clockwork (set) | -1.4 [-3.0, +0.3] | +2.6 / -4.2 / -2.6 | boards +0.157, combos +0.134, board breadth +0.49, combo breadth +1.85 | +0.106 / +0.360 | boosted +4.1pp, switch +2.3pp | 3 (base 8) | 1.12x |
| Stormcaller (set) | -3.5 [-4.8, -2.2] | -5.3 / -4.8 / -0.2 | boards +0.166, combos +0.102, board breadth +1.61, combo breadth +1.09 | +0.191 / +0.336 | boosted -8.5pp, Other moves +4.4pp | 6 (base 5) | 1.26x |
| Ramp (set) | -0.9 [-2.4, +0.6] | +1.5 / -1.4 / -2.8 | boards +0.098, combos +0.145, board breadth +0.58, combo breadth +1.23 | +0.147 / +0.396 | rest -2.9pp | 0 (base 2) | 1.39x |

What changed against the trajlab table:
- Every persona still passes boards or combos. Win estimates moved down: Hexer (-4.5), Fortress
  (-3.2) and Stormcaller on its set (-3.5) now sit below the -3.0 bar chosen for doubles, Field Lord
  (-2.9) at it. The costly personas lose most against search-shipped itself (Hexer -8.0, Fortress
  -7.1, Field Lord -6.3). All three ship as exceptions to the bar (owner's call); see the leads
  section for where each stands with its lead rule.
- **Payoff swing: Brawler and Countdown, not Ramp.** In trajlab's units (`payoff swing (mons)`):
  Brawler +0.041 [+0.024, +0.058] and Countdown +0.043 [+0.030, +0.058] are distinct; Ramp +0.002 is
  not significant; Fortress -0.034, Sweeper -0.030, Field Lord -0.028 and Hexer -0.023 are
  significantly negative. The old "Ramp, Countdown and Brawler move the swing" holds for Brawler and
  Countdown and was wrong only for Ramp. (An earlier version of this section read the share-unit row,
  where Brawler +0.017 and Countdown +0.016 sit under the minimum, and wrongly concluded that no
  persona passes.)
- Payoff hits: Sweeper (+0.64), Fortress (+0.38), Field Lord (+0.35), Countdown (+0.32).
- Stormcaller and Clockwork are distinct on random drafts too (their pieces turn up in drafts), and
  far more so on their sets.

**Redundancy.** `--pair A B B_floor`, all 45 pairs on random drafts: none is redundant. The Trickster
on random drafts is Hell, so its column is a second floor check: every persona keeps its distance
there (Brawler +0.06 / +0.18 against +0.050 / +0.170 from the base). Ramp against the specialists on
their sets: Clockwork +0.046 / +0.112, Stormcaller +0.044 / +0.117 (boards / combos), both distinct.

**Uniqueness.** (a) Against Hell, boards + combos, then the number of distinct families:

| Rank | Persona | boards + combos | Distinct families |
|---|---|---|---|
| 1 | Hexer | 0.291 | 3 |
| 2 | Ramp | 0.247 | 4 |
| 3 | Brawler | 0.220 | 3 |
| 4 | Field Lord | 0.173 | 5 |
| 5 | Countdown | 0.148 | 5 |
| 6 | Stormcaller | 0.126 (set: 0.268) | 4 |
| 7 | Fortress | 0.113 | 3 |
| 8 | Sweeper | 0.087 | 3 |
| 9 | Clockwork | 0.058 (set: 0.291) | 2 |
| 10 | Trickster | 0.000 (set: 0.053) | 0 (set: 2) |

(b) Among the personas (A against B from B's floor; the Trickster on random drafts left out as Hell):

| Persona | Nearest (boards / combos) | Mean pairwise boards + combos |
|---|---|---|
| Hexer | Fortress +0.073 / +0.141 | 0.344 |
| Brawler | Ramp +0.116 / +0.130 | 0.314 |
| Ramp | Stormcaller +0.053 / +0.113 | 0.255 |
| Countdown | Clockwork +0.060 / +0.076 | 0.232 |
| Field Lord | Stormcaller +0.062 / +0.075 | 0.230 |
| Fortress | Clockwork +0.065 / +0.086 | 0.229 |
| Stormcaller | Field Lord +0.062 / +0.075 | 0.216 |
| Sweeper | Clockwork +0.023 / +0.071 | 0.203 |
| Clockwork | Sweeper +0.023 / +0.071 | 0.187 |

**Clusters.**
- *Board changers* (boards >= 0.08): Hexer (statuses), Ramp, Field Lord, Countdown, Stormcaller
  (fields and charges); Clockwork and Stormcaller on their sets.
- *Reorderers* (combos well above boards): Brawler (0.050 / 0.170), Fortress, Sweeper, the
  Trickster on its set (0.007 / 0.046).
- Neighbourhoods: set-up and field personas sit close together (Countdown, Field Lord, Stormcaller,
  Clockwork, Sweeper: 0.02-0.09 boards, 0.07-0.11 combos pairwise); Hexer and Fortress share the
  status lines; Brawler and Ramp are the aggressive pair, far from everyone else.

**Gaps.** Families and behaviours no persona moves (or moves only weakly):
- Payoff swing: only Brawler and Countdown (above); every other ordering lowers it.
- Switching: every persona switches less than Hell (-1.5 to -2.6pp) except Field Lord (+1.4pp) and
  the set personas (+1.7 / +2.3pp). Hell switches on 20% of its free decisions.
- Rests: only Field Lord rests more (+1.0pp).
- The lead: every persona leads as Hell does (since addressed: Singles leads, below).
- The arc: no persona ramps. Arc late minus early is at most +0.008 (Brawler); the Ramp trails early
  (-0.048) and late (-0.053) alike.
- Turn order: no rule reads priority or Time Flip.
- Mixing: every persona is deterministic given the position, as Hell is.

Dropped earlier (measured with trajlab): Alchemist (cross-mon prime and cash-in: vetoed), Saboteur
(redundant with Hexer, weaker), Martyr, Ace, Snowball (vetoed), the band-only Ramp (superseded by the
plan Ramp), and the Storm, Hard Reset rest-trap, Rock Pull, Nine Nine Nine, Baselight and Rise plans
(lines Hell already plays, or a cost above the tell).

### Singles-native personas (prototype, `solo.rs`)

Five singles rules, each aimed at a gap above, over the same band as the orderings. They sit in
their own file and config rows (`Policy::Solo`); none changes a shipped persona.

| Persona | Gap | Rule | Band |
|---|---|---|---|
| Pivot | switching | switch (or self-pivot) into a bench mon whose matchup against the mon in front beats the active's by >= 0.25 (best damage share dealt minus taken), largest gain first | 20 / 120 |
| Pacer | turn order | Time Flip when its active is slower (back when faster), then a KO that lands first on priority, then priority attacks by damage (anti-priority under the flip); ships with a team set (Time Flip plus priority moves and Color Launch) | 20 / 120 |
| Anchor | lead, arc | its ace (best summed matchup against the opposing team) never leads and never comes in, voluntarily or as a replacement, while two others stand | 0 / 120 |
| Converter | payoff swing | after any non-damaging move, three turns of attacks (a KO that lands first, then by damage), no rest or switch | 20 / 120 |
| Wildcard | mixing | a uniformly random row among those within 8 of the search's pick, every free decision and the lead | 8 / 120 |

Same setup as the singles results; the Pacer on its set, its base and floor on the same set.
*Verdict*: against the bar (distinct from the base, not redundant with any persona, win >= -3.0);
whether a prototype ships is the owner's call. *Nearest*: the closest persona among all 14 (Pacer: among Countdown, Field Lord and Brawler on its
set, the personas that also play Time Flip or KO first).

| Persona | Win [95% CI] | vs shipped / greedy / heuristic | Distinct families | Early boards / combos | Other (sig.) | Nearest (boards / combos) | Caps | Cost | Verdict |
|---|---|---|---|---|---|---|---|---|---|
| Anchor | -0.1 [-1.5, +1.2] | +1.1 / -1.5 / +0.2 | combos +0.047 (boards +0.027) | +0.05 / +0.11 | lead differs +29pp, switch -3.7pp, rest +1.9pp | Sweeper +0.012 / +0.083 | 7 | 1.08x | passes |
| Pacer (set) | -1.3 [-2.5, +0.1] | -2.5 / -0.9 / -0.5 | boards +0.074, combos +0.087, combo breadth +0.61, payoff hits +0.47 | +0.10 / +0.18 | Other moves +3.2pp, support +2.3pp | Countdown +0.057 / +0.085 | 6 (base 6) | 1.10x | passes (its set) |
| Wildcard | -1.8 [-3.3, -0.4] | -3.6 / -0.8 / -0.9 | combos +0.093, payoff hits +0.43 | +0.02 / +0.13 | lead differs +21pp, repeats -4.2pp, switch +2.6pp | Pivot +0.039 / +0.109 | 0 | 1.23x | passes |
| Pivot | -2.3 [-3.7, -0.9] | -6.1 / -0.1 / -0.7 | boards +0.039, combos +0.106 | +0.03 / +0.12 | switch +11.5pp, rest -3.8pp, boosted -6.0pp, 1.9 turns longer | Wildcard +0.039 / +0.109 | 9 | 1.14x | passes |
| Converter | -2.8 [-4.1, -1.5] | -5.0 / -2.1 / -1.3 | boards +0.053, combos +0.124, combo breadth +0.58, payoff hits +0.43 | +0.01 / +0.13 | switch -5.0pp, rest -4.9pp, payoff swing -0.023 | Brawler +0.053 / +0.169 (Wildcard +0.033 / +0.171) | 3 | 1.22x | passes (misses its target) |

Every pair among the 14 random-draft personas is distinct (91 pairs; leaving out the Trickster, which
is Hell there, every pair has combos >= +0.067, Clockwork against Stormcaller). The
Pacer on its set against Countdown, Field Lord and Brawler on the same set: +0.057 / +0.085,
+0.070 / +0.099, +0.135 / +0.206. Countdown and Field Lord cast Time Flip more often than the Pacer
there (4,301 and 4,390 casts in 3,000 games against 3,606, the base 1,410): the Pacer's identity is
when it flips and what it does under the flip, not how often.

What each gap got:
- Switching: the Pivot switches on 31.8% of its free decisions (Hell 20.3%) and is the first persona
  to raise the rate.
- Turn order: the Pacer, on its set.
- The lead: the Anchor (29% of leads differ from Hell's) and the Wildcard (21%).
- Mixing: the Wildcard. Its random order also breaks every loop: no turn caps in 3,000 games.
- Payoff swing: not reached by a new rule. The Converter follows its investments with attacks, yet its
  swing falls (-0.065 in trajlab's units): staying in after a set-up hands the opponent the next hits
  as often as it lands its own.
  It passes on boards, combos, combo breadth and payoff hits. The Opportunist (below) moved it further
  the wrong way.
- The arc: still open. The Anchor keeps the ace back (+29% of leads) without trailing early or
  leading late (late minus early -0.01).

**Tried and dropped** (all on the same 1,000 drafts x 3 opponents):

| Variant | Win | Distinct families | Why dropped |
|---|---|---|---|
| Pivot, gain 0.25, band 40 | -3.1 | boards, combos | past the bar; switch +14.6pp |
| Pivot, gain 0.40, band 20 | -1.7 | combos | less distinct (boards +0.029); switch +9.0pp |
| Pivot, gain 0.40, band 40 | -2.3 | boards, combos | same cost as the kept variant at twice the band |
| Pacer on random drafts | -2.0 | combos | few teams carry its pieces; ships with its set |
| Wildcard on the lead only (band 30) | -0.9 | none | lead differs +40pp, combos +0.009 |
| Wildcard on the lead and turns 1-3 (band 30) | -2.5 | none | early combos +0.23 only |
| Wildcard everywhere, band 15 | -4.8 | boards, combos, combo breadth, payoff hits | past the bar; band 8 keeps combos and hits at -1.8 |
| Anchor, voluntary switches only (band 40) | -0.0 | combos | forced replacements still brought the ace in |
| Anchor with the replacement veto, band 40 | -0.4 | boards, combos | same picks at 1.41x cost; band 0 (the rule only forbids) costs 1.08x for combos +0.047, boards +0.027 |
| Opportunist: investments only on the turns the revealed move hands over (a switch, rest, non-damaging move, or a target that skips its action), forbidden otherwise | -8.5 | boards, combos, combo breadth, payoff hits | support +13.3pp, payoff swing -0.047 |

**Design notes.**
- *Anchor* (-0.1): the cheapest identity measured. It rarely deviates (the ace is on the bench most of
  the game) but the deviations are structural: a different lead in 29% of games and a team that holds
  its best mon back. Forced replacements go through the search with the ace vetoed (the search's own
  root veto, which never empties the list); the free-turn rule only forbids, so its band is the
  catastrophe margin alone.
- *Pacer* (-1.3, set): the singles Tempo. Ship it with its set, as the Trickster and the doubles
  Tempo ship with theirs.
- *Wildcard* (-1.8): mixes among near-ties only (band 8): the line changes from game to game at a
  small cost, and repeated actions fall 4.2pp.
- *Pivot* (-2.3): the switching persona singles lacked. Most of its cost is against search-shipped
  (-6.1): a switch hands a peeking opponent a free hit on the incoming mon.
- *Converter* (-2.8): reads as "sets up, then commits", distinct from the Brawler (+0.053 / +0.169)
  and the Sweeper (+0.07 / +0.14); it does not raise the payoff swing it was aimed at.
- Cost: the Anchor and the Converter return the shipped search's pick without the band on turns
  their rule cannot apply (no ace held back or the ace in front; outside the three turns after an
  investment): the band's wider guidance pass is what costs, not the rule. Every singles persona now
  does the same (Cost, below).

### Singles leads (`solo_lead.rs`)

Every singles persona used to lead as Hell does (a gap above). A lead rule scores the own mons the
persona wants in front, and the lead pick goes through the band over the search's lead rows (40 /
120, as the orderings): the most preferred lead within 40 of the search's lead value, else the
search's own. A team without the rule's pieces leads as the search does, and every later decision
is unchanged. Same setup as the singles results (1,000 drafts x 3, `--info cand`, so the persona
sees the opposing lead).

| Persona | Lead rule | Kept |
|---|---|---|
| Hexer | its best status spreader (summed status chance over its lanes) | yes |
| Fortress | a mon with a guard / heal, bulkiest first (else the bulkiest mon) | yes |
| Brawler | its best damage share against the revealed opposing lead | yes |
| Sweeper | its set-up mon (a pure boost) | yes |
| Countdown | a delayed-damage mon | yes |
| Trickster | the Invoke Taboo mon | yes |
| Clockwork | the Chronoffense charger | yes |
| Ramp | any plan's opening piece (a boost, a primer, a trap, a field setter, the charge) | yes |
| Field Lord | a field setter | no: win -2.9 -> -3.5 |
| Stormcaller | the Overclock / Chain Expansion setter | no: win -3.5 -> -3.8 on its set, no whole-game change |

Before -> after (the "before" columns are the singles results above). *Lead*: leads that differ
from Hell's on the same draft. *Early*: boards / combos on turns 1-3 before any KO. *Mean pair*:
mean boards + combos distance to the other eight personas (Trickster on random drafts left out).
*Δwin*: the persona with its lead rule against itself without it, paired per draft.

| Persona | Lead | Boards / combos | Early boards / combos | Win [95% CI] | vs shipped / greedy / heuristic | Δwin | Mean pair | Nearest (after) | Cost |
|---|---|---|---|---|---|---|---|---|---|
| Hexer | +46pp | .123/.168 -> .165/.172 | .105/.302 -> .212/.421 | -4.5 -> -3.1 [-4.6, -1.7] | -5.9 / -1.5 / -2.0 | +1.4 [+0.2, +2.5] | .344 -> .383 | Fortress (.116/.140) | 1.27x |
| Brawler | +46pp | .050/.170 -> .065/.179 | .043/.235 -> .099/.319 | +0.9 -> -0.1 [-1.7, +1.3] | +0.5 / -0.9 / +0.0 | -1.1 [-2.2, +0.0] | .314 -> .329 | Ramp (.131/.130) | 1.26x |
| Fortress | +36pp | .042/.070 -> .043/.073 | .058/.084 -> .057/.176 | -3.2 -> -3.0 [-4.4, -1.8] | -5.9 / -3.6 / +0.6 | +0.2 [-0.8, +1.2] | .229 -> .243 | Clockwork (.063/.088) | 1.14x |
| Countdown | +34pp | .087/.062 -> .114/.071 | .081/.117 -> .180/.270 | +0.2 -> +0.6 [-0.7, +1.9] | +0.4 / +0.5 / +0.9 | +0.4 [-0.5, +1.2] | .232 -> .251 | Field Lord (.064/.084) | 1.11x |
| Ramp | +30pp | .103/.143 -> .107/.144 | .140/.372 -> .200/.414 | -2.1 -> -1.7 [-3.2, -0.2] | -3.2 / -2.7 / +0.7 | +0.4 [-0.5, +1.3] | .255 -> .269 | Stormcaller (.065/.119) | 1.34x |
| Sweeper | +22pp | .036/.052 -> .042/.053 | .041/.113 -> .096/.194 | -1.7 -> -1.7 [-3.0, -0.5] | -4.9 / -0.4 / +0.0 | -0.0 [-0.8, +0.7] | .203 -> .226 | Clockwork (.037/.073) | 1.03x |
| Clockwork (random) | +7pp | .034/.025 -> .035/.024 | .022/.077 -> .033/.084 | -0.6 -> -0.1 [-0.9, +0.6] | +0.8 / -0.4 / -0.7 | +0.5 [+0.1, +0.9] | .187 -> .199 | Sweeper (.037/.073) | |
| Trickster (set) | +41pp | .007/.046 -> .025/.051 | .000/.019 -> .149/.248 | -1.7 -> -2.5 [-3.7, -1.2] | -4.7 / -1.9 / -0.8 | -0.7 [-1.8, +0.3] | | | 1.10x |
| Clockwork (set) | +35pp | .157/.134 -> .182/.136 | .106/.360 -> .180/.428 | -1.4 -> -1.4 [-3.0, +0.2] | +2.0 / -3.2 / -3.1 | -0.1 [-1.1, +1.0] | | | 1.13x |
| *Field Lord* | +28pp | .100/.074 -> .118/.081 | .083/.101 -> .158/.226 | -2.9 -> -3.5 [-5.0, -2.1] | -6.6 / -3.5 / -0.5 | -0.6 [-1.5, +0.3] | .230 -> .247 | Countdown (.064/.084) | 1.33x |
| *Stormcaller (set)* | +34pp | .166/.102 -> .175/.101 | .191/.336 -> .274/.406 | -3.5 -> -3.8 [-5.2, -2.3] | -6.4 / -4.3 / -0.5 | -0.3 [-1.3, +0.6] | | | 1.25x |

Variants (all dropped):
- Band 100: more leads differ (Hexer +65pp, Fortress +58pp, Stormcaller on its set +57pp) at a
  higher cost (Hexer -3.7, Fortress -3.2, Stormcaller -3.8): band 40 kept.
- Sweeper leading with a mon *without* a set-up move (the set-up mon later): -1.9, boards falls to
  +0.029 (combos and payoff hits only): the set-up lead kept.

What the leads do:
- **They reshape the opening, not the whole game.** Early boards / combos about double for most
  personas, and whole-game boards rise (Hexer +0.042, Countdown +0.027, Clockwork on its set +0.025,
  Brawler +0.015). Measured against itself without the rule, only the Hexer is distinct over the whole
  game (boards +0.031); the others move -0.001 to +0.021 boards and +0.003 to +0.014 combos.
- **Every persona moves further from the others.** Mean pairwise boards + combos over the nine
  random-draft personas 0.246 -> 0.264 (0.258 -> 0.278 among the seven kept); no pair is redundant,
  and the nearest neighbours hold except that Countdown and Field Lord are now each other's.
- **The metagame.** Before, every persona led Hell's mon. Among the fourteen random-draft personas
  (the ten above, Anchor, Wildcard, Pivot, Converter) two personas led different mons in 7% of
  games, driven only by the Anchor and the Wildcard; with the kept rules, 32%. A draft sees 2.3
  distinct leads on average instead of 1.5, and all fourteen lead the same mon in 18% of drafts
  instead of 54%. On its set the Trickster leads differently from Hell in 41% of games, Clockwork
  in 35%.
- **The below-bar personas.** The Hexer gains (+1.4 paired, -4.5 -> -3.1), just short of the bar
  as a point estimate; Fortress reaches it (-3.2 -> -3.0, Δ +0.2 n.s.); the Stormcaller on its set
  does not (-3.5 -> -3.8, so it keeps the search's lead). All three ship as exceptions to the bar
  (owner's call).
- **Cost.** The lead decision is one band pick per game, about 17-18M Ir (roughly one decision);
  per-decision ratios move within the 8-game sampling noise (±0.04).

## Cost

Decision Ir against the shipped search's in the same games (callgrind, 8 games against
search-shipped, the set personas on their sets).

**The idle skip.** A persona's band asks the search for a wider guidance pass (rows exact within
`delta` of the best), and that pass, not the rule, is most of a persona's extra cost. Every singles
persona now decides before the search whether its rule can move the pick, and on turns it cannot it
plays the plain search: `band_pick` would return the shipped pick there, so the pick is the same for
less work.
- Orderings (`archetypes::can_apply`): the rule is read over a superset of the root rows (each
  equipped lane, a rest, a switch). It can apply when the tools are present and some candidate is
  forbidden or ranks apart from another; the Brawler's ranks attacks by damage, so it applies
  whenever an attack is equipped.
- Singles-native: the Anchor (an ace held back and not in front), the Converter (the three turns
  after an investment), the Pivot (a bench mon gaining >= 0.25 of matchup; the gains are computed
  once, before the search), the Pacer (Time Flip to play, or a damaging lane off the default
  priority on the right side).
- Plan personas already play the plain search outside plan steps; only the Ramp's late Brawler
  phase goes through an ordering.
- Every singles persona's 1,000 x 3 event log (random drafts, the team sets, the Ramp on the
  specialists' sets) is byte-identical before and after, and so are the gate's outputs.

| Persona | Before | After |
|---|---|---|
| Sweeper | 1.25x | 1.05x |
| Countdown | 1.35x | 1.09x |
| Fortress | 1.43x | 1.17x |
| Hexer | 1.48x | 1.31x |
| Field Lord | 1.51x | 1.31x |
| Brawler | 1.30x | 1.30x |
| Pivot | 1.28x | 1.14x |
| Pacer (set) | 1.26x | 1.10x |
| Anchor / Converter / Wildcard | 1.08x / 1.22x / 1.23x | unchanged |
| Trickster / Clockwork / Stormcaller (sets) | 1.09x / 1.12x / 1.26x | unchanged |
| Ramp (random / set) | 1.32x / 1.39x | unchanged |

Doubles: the doubles root has no guidance band (the orderings and duo rules get the search's own
root), so there is no wider pass to skip. On turns a doubles rule leaves alone it only reads its
slots' options: in 10-game profiles that read is 0.2% of a Fortress (doubles) decision and under 1%
of a Bodyguard decision. The doubles personas' extra cost is the rows they add and deepen when the
rule applies (`add_row`, `deepen`), so nothing changed there.
Throughput (300 games against the three opponents, 4 threads, a shared machine, so approximate):
search-shipped about 132 games/s; the personas 100-140 (Pivot the slowest at about 102, Field Lord
about 108).

**The value personas** (`values.rs`). Decision Ir per decision over the same 24 games per
pilot as their own rows (singles against `greedy`, the candidate peeking; doubles against
`doubles-hard`), the shipped search on the same drafts:

| | Before | After |
|---|---|---|
| Shipped search, singles / doubles | 5.13M / 7.40M | 5.13M / 7.40M |
| Maverick (singles) | 7.36M, 1.43x | 6.32M, 1.23x |
| Explorer (singles) | 7.08M, 1.38x | 5.93M, 1.16x |
| Maverick (doubles) | 8.11M, 1.10x | 8.11M, 1.10x |
| Explorer (doubles) | 8.66M, 1.17x | 8.52M, 1.15x |
| Remixer (singles; doubles) | | 5.56M, 1.08x; 8.71M, 1.18x |

Where it went (singles Maverick, per decision): the guidance pass 3.3M (the shipped search's is
3.4M), the deepened rows 3.8M (the shipped search's 1.6M), of which the risk node was 3.7M. That
node valued every one of its rows' replies (16 children, each a depth-1 maximin over 2x2 leaves)
with a full window. The Explorer spent the same plus 0.17M on its rare-state forks. What changed,
all in `search.rs` and `values.rs`, every pick and every exact value the same:

- **The bounded risk node** (`risk_value`, `RiskKid`). Each child is first bounded from above:
  its CPU rows' values against their first reply (the max over rows of one reply bounds the
  maximin). Rows are then valued best bound first, and a row's children are finished only while
  its bound still beats the best row (or the caller's floor): 2.2 leaves per child instead of
  2.9. A finished row sums its replies in candidate order, so its value is bit-for-bit the
  unpruned node's. The node is fail-soft at the caller's floor, which every caller reads as a
  bound (a deepened row at or below its floor). Deepened rows -27% (3.8M to 2.8M).
- **The guidance pass's forks** (`Kept`). At depth 3 a risk node sits where the guidance node of
  the same root row and reply does, and its children are that node's children: the same moves
  forked from the same state. The guidance pass keeps the ones a risk node would ask for (its
  capped candidates) while their row is in the beam; 42% of the risk nodes' children are reused.
  Keeping every guidance fork cost more than it saved: a live fork makes every other fork dearer
  in the runtime's maps.
- **Lean candidate lists** at risk nodes and their children: a cap of 2 keeps one move and rest,
  so the switches are validated only when no move is (`view::valid_moves_within`, the same list).
- **Guidance exact only where the band reads it** (`Reach::of_best`): the value personas'
  `band_pick` has no catastrophe margin, so it reads guidance only within the band of the best row,
  not of the K-th best. The orderings and plans keep the wider pass.
- **The rare-state band's forks** (`band_rows`): only for the rows `band_pick` walks (within the
  band of the best guidance value) and the shipped pick, none when the shipped pick is alone. Their
  share of an Explorer decision fell from 2.4% to under 1%.

The Explorer and Maverick event logs of the round-robins (both modes, 100 drafts per opponent) and
the gate's outputs are byte-identical before and after. The singles Maverick stays above the
Explorer: a pruned row still costs a fork and two leaves per child to bound, and below that the
node would have to value fewer replies, which is a different value system. Reading the Explorer's
next boards off the search's own children cannot be exact (the search forks with salt 0 on both
sides, the band with 1 and 2) and would now save under 1%.

The previous think-time measure (single thread, vs greedy; Hell 0.55-0.67 ms per decision): Sweeper
+5%, Brawler +12%, archetypes +15-24%, Ramp +37% with two rollout salts; plan selections 0.7-1.4 ms
with two salts, at plan boundaries only (one salt, the default since, halves the selection cost).

## Doubles

Doubles personas play `doubles-sparse-shipped` (the doubles Hell) through the same band. Prototype in
the Rust arena only; nothing is ported to munch.

**Root.** `doubles::sparse_styled` hands the persona the search's own root (`JointValues`): the
candidate joints, their d1 guidance values, the deepened beam, the shipped pick, `deepen(i, floor)`
and `add_row(joint, floor)`. The root is exactly the shipped search's work. Rows the guidance pass
abandoned come back as upper bounds, and `deepen` forks a row's missing cells on demand. A turn on
which the rule prefers nothing therefore costs what the shipped search costs. (An earlier guidance
band of `delta` doubled the cost per decision for the same picks.)

**Rows the search does not offer.** The shipped candidate generator never offers opponent-slot status
moves, ally or team targets, second bench switches, or payload moves.
- `doubles::slot_options` lists every legal submission of a slot:
  - affordable lanes, aimed by their `TargetSpec`;
  - a team-index payload for each standing mon, for self-mon / opponent-mon moves;
  - every legal bench switch, and rest.
- A persona orders all of them. It adds its most preferred joints that no candidate plays (at most
  4), valued like guidance rows and abandoned below the band's reach.
- A joint whose search makes the Engine revert is dropped. Before this, a revert rested both slots
  for the turn.

**Rules.**
- *Orderings* (`archetypes::DoublesArchBot`) read each slot as the singles rule reads the active:
  - the slot's own facts, its own stint, and the opposing active in its lane in front;
  - a joint is forbidden when either slot's move is;
  - joints are ordered by the pair of slot preferences, best slot first.
- *Duo rules* (`duo.rs`) rate whole joints.
- Leads and forced switches play the plain search; only the Opener mixes its leads.

**Stall guard.** `doubles-sparse-shipped` reaches the 300-turn cap in 14 of 3,000 games (0.47%).
- In these games both sides submit no-ops forever:
  - in Glob vs Glob endgames under Chosen One's Bless;
  - in heal loops;
  - before #94, also through `first_legal_bench` offering a switch to the slot's own mon.
- Every doubles persona carries the singles search's loop breaker, made joint: a position that recurs
  3 times in 12 decisions vetoes every joint played there in the window. Vetoing only the last joint
  lets two no-ops alternate.
- Personas now cap in 0-4 of 3,000 games. The remaining caps are the opposing shipped search's own
  loops (it heals back whatever the persona deals).

**Team sets.** `--team set:NAME` builds a set for the duo rules that need pieces:
- tempo: Time Flip plus priority moves;
- bodyguard: Sanctify, Gilded Recovery, Big Bellow.

### Doubles roster

Orderings (per slot, the singles rules): Brawler, Sweeper, Hexer, Fortress, Countdown, Field Lord.
The plan personas (Trickster, Stormcaller, Clockwork, the Ramp's plans) are not ported. A
`ramp-doubles` that played the plain search and then the Brawler's ordering from turn 10 was
measured and removed (below).

Duo rules (`duo.rs`):

| Persona | Rule | Band |
|---|---|---|
| Splitter | attacks on different targets, by the smaller HP share hit | 20 / 120 |
| Bodyguard | the slot under 60% HP guards, heals or leaves while its partner hits (or debuffs) the opposing mon threatening it most, or supports it directly (Sanctify, Gilded Recovery) | 40 / 120 |
| Rotation | switches and pivots into mons that improve the lane's matchup by >= 0.25 (best damage share dealt minus taken); both slots at once first | 40 / 120 |
| Tempo | Time Flip when its side is slower (flips back when faster); a KO landing first under priority and the flip; priority (anti-priority under a flip) attacks | 20 / 120 |
| Opener | a lead pair drawn uniformly among those within 30 of the best lead's maximin value, then on turns 1-3 a KO first, then attacks by damage | 20 / 120 |
| Stacker | the slot that can stack a boost stacks two while its partner hits, debuffs or shields that slot's biggest threat, then it sweeps; a team set | 40 / 120 |
| Late Bloomer | until turn 6: guard when hurt, status the unstatused, rest when spent, attacks last; then a boost and a sweep | 40 / 120 |

Pack Hunter (both slots on one target, combined-damage KOs first) and Hex Duo (one slot statuses,
its partner cashes in) were measured and removed (below). The Cycler (each slot plays the lane after
the one it last played) was measured and dropped: too predictable (the owner's call; below). Field Synergy (a setter and its partner as the user) was not built. The field users (Cloud Strike,
Mega Star Blast) belong to the setters themselves, so the rule reduces to Field Lord's.

### Doubles results

Setup:
- 1,000 random drafts x 3 opponents (doubles-sparse-shipped, doubles-search-d1, doubles-hard);
  3,000 games per run. Measured over the base after #94 (no self-switch candidate).
- Base: doubles-sparse-shipped. Floor: the base on `--seed-base 20000`.
- Families as in Measuring: distances from the floor, the draft as the unit.

Column notes:
- *Win*: the paired per-draft score difference against the base, in points, with its 95% interval.
- *High-stakes*: subsets where boards / combos are significant:
  - *open*: turns 1-3 at 4v4;
  - *ffko*: states where an opposing mon falls only to both slots together;
  - *rubi*: Rubikid on the board.
- *Cost*: decision Ir against the shipped search's in the same games (callgrind, 20 games vs the base;
  measured before #94).
- *Set* rows: the persona and both base runs on the persona's team set.

**Win-cost bar** (decided): the point estimate must be >= -3.0 points. The shipped doubles search
beats d1 55.9% head to head, so a -3 persona stays above d1 and far above doubles-hard. Hexer ships
as a deliberate exception (below).

| Persona | Win [95% CI] | vs sparse / d1 / hard | Distinct families | High-stakes (sig.) | Other signatures | Cost | Verdict |
|---|---|---|---|---|---|---|---|
| Sweeper | +1.0 [-0.3, +2.4] | +1.6 / +1.3 / +0.1 | boards, combos, payoff hits | open, ffko, rubi | support +3.1pp | 1.13x | ship |
| Countdown | +0.7 [-0.7, +2.1] | +0.1 / +0.6 / +1.5 | boards, combos, board breadth, payoff hits | open, ffko, rubi | | 1.24x | ship |
| Fortress | -0.4 [-1.8, +1.0] | +0.8 / -0.4 / -1.5 | boards, combos, payoff hits | open, ffko, rubi | support +2.4pp, pivots -1.2pp | 1.27x | ship |
| Opener | +0.0 [-2.4, +2.3] | +0.2 / +0.4 / -0.5 | combos | open, ffko, rubi | lead differs from base in 80% of drafts | 1.12x | ship |
| Rotation | -0.7 [-2.3, +1.0] | +0.4 / -1.9 / -0.5 | combos | open, ffko, rubi (combos) | double switch +2.4pp, pivots +5.7pp | 1.10x | ship |
| Tempo (set) | +1.5 [+0.3, +2.8] | +2.8 / +0.5 / +1.3 | boards, combos, board breadth, payoff hits | open, ffko, rubi | support +2.9pp | 1.09x | ship (its set) |
| Tempo (random) | +0.3 [-0.7, +1.4] | | none (boards 0.014, combos 0.022) | open, ffko, rubi | | | plays near base |
| Brawler | -1.3 [-2.9, +0.2] | -0.7 / -1.8 / -1.3 | combos | open, ffko, rubi (combos) | focus +3.5pp | 1.14x | ship |
| Field Lord | -1.3 [-2.8, +0.1] | -1.3 / -0.9 / -1.8 | boards, combos, board breadth, payoff hits | open, ffko, rubi | support +3.6pp, pivots +1.5pp | 1.23x | ship |
| Splitter | -1.7 [-3.2, -0.2] | -1.5 / -3.4 / -0.1 | combos | open, ffko, rubi (combos) | focus -5.6pp | 1.22x | ship |
| Bodyguard (random) | -2.3 [-3.8, -0.7] | -2.5 / -3.8 / -0.5 | combos | open, ffko, rubi (combos) | pivots +3.6pp | 1.12x | ship |
| Bodyguard (set) | -0.7 [-2.4, +1.0] | -0.9 / -0.1 / -1.3 | combos, payoff hits | open, ffko, rubi | support +5.4pp, ally support +1.1pp, focus -3.9pp | | ship (its set) |
| Hexer | -3.5 [-5.3, -1.8] | -3.5 / -4.3 / -2.6 | boards +0.165, combos, board breadth, payoff hits | open, ffko, rubi | support +3.6pp | 1.28x | ship (exception) |
| Pack Hunter | -3.2 [-4.7, -1.6] | -4.3 / -4.2 / -1.1 | combos | | focus +14.6pp | 1.20x | removed (bar) |
| Hex Duo | -3.3 [-4.8, -1.6] | -2.5 / -3.5 / -3.7 | boards, combos, board breadth, payoff hits | | support +4.1pp | 1.18x | removed (bar) |
| Ramp (doubles) | +0.5 [-0.1, +1.2] | | none (boards and combos 0.000) | | | 0.98x | removed (not distinct) |

Pack Hunter, Hex Duo and Ramp were measured before #94 and removed then; their rows are that run's.
Hexer passed the bar before #94 (-2.4 [-4.0, -0.8]) and missed it after (-3.5); the two intervals
overlap, so it sits at the bar rather than clearly below it. It shipped as an exception: it is the most
distinct doubles persona (boards +0.165, and the largest distances to the other personas). With its
lead rule (Leads, below) it is -2.1 [-4.4, +0.0] and passes the bar on its own.

**Redundancy.** `--pair A B B_floor`: A measured against B exactly as a persona against its base,
from B's floor run. All 55 pairs of the 11 shipped personas, measured after #94, are distinct,
every one on combos (at least +0.046, Tempo vs Countdown). Before #94:
- Hex Duo vs Hexer: boards +0.005 (not distinct), combos +0.074.
- Pack Hunter vs Brawler: boards +0.004, combos +0.062.
- Ramp vs Brawler: combos +0.057, but the Ramp is not distinct from the base (it differs only after
  turn 10, and its late Brawler phase barely shows).
- The pair mode without a floor (TVD(A, B) net of its permutation null) compresses combos several-fold:
  Brawler read as redundant with the base under it. Use the floor form.

**What carries over from singles.**
- The orderings carry over per slot. The candidate extension is what makes Hexer, Fortress and
  Field Lord distinct on boards: Hexer's boards distance went from +0.032 to +0.150 once it could
  status the opposing slot directly.
- The Brawler's identity in doubles is narrower (combos only, focus fire +3.5pp). Most of its
  preferred moves are already among the candidates.
- No doubles persona moves the payoff swing family. Several move payoff hits (Sweeper, Fortress,
  Countdown, Field Lord, Tempo and Bodyguard on their sets).
- Delayed damage is invisible at depth 1, so Countdown's payoffs show as boards and hits, not as a
  win gain.

### Design notes (shipped)

- **Sweeper** (+1.0): its curated set-up first on a fresh stint, per slot. In doubles the partner
  covers the turn spent setting up.
- **Countdown** (+0.7): delayed payoffs per slot. Distinct on four families at no measurable cost.
- **Fortress** (-0.4): guards and heals when hurt, rests out of stamina, chips with status, per
  slot; with ally-team support moves now available.
- **Opener** (+0.0): the one persona that mixes, and only at the lead (the yomi spot: 9.8 points of
  yomi there vs 2.5 on normal turns). 80% of its leads differ from the base's at no measurable cost,
  then it plays aggressively for three turns.
- **Rotation** (-0.7): switches into better lane matchups, two at once when both gain: double
  switches +2.4pp and pivots +5.7pp, the clearest doubles-native identity.
- **Tempo**: plays near the base on random drafts. On its set (+1.5 [+0.3, +2.8]) it is the
  strongest persona measured: Time Flip when slower is a gap in the base search. Ship it with its
  set, as Trickster ships with its set.
- **Brawler / Splitter** (-1.3 / -1.7): opposite target-choice identities (focus fire +3.5pp /
  -5.6pp), both distinct on combos.
- **Field Lord** (-1.3): four families, and more switching than the base (pivots +1.5pp).
- **Hexer** (-3.5 before its lead rule, -2.1 with it): status first, then cash in, per slot; with opposing-slot
  status available it is the most distinct doubles persona on boards and in board breadth.
- **Bodyguard**: -2.3 on random drafts, -0.7 on its set (Aurox / Inutia support moves); pivots
  +3.6pp.

Every persona's decision costs 1.09-1.28x the shipped search's (lazy root, at most 4 added rows and
3 + 2 deepens). Throughput: a 3-opponent run of 3,000 games takes 15-20 s on 4 threads, as the
base does.

### Exploration: the families no shipped persona moved

Four ideas aimed at the families every shipped doubles persona left flat: combo breadth, board
signatures from stat boosts, the arc, and the payoff swing.
- Setup: 1,000 random drafts x 3 opponents per variant, against the same base and floor runs as the
  table above.
- Rules live in `duo.rs`. The exploration commit registers every variant tried, the next one keeps
  three. Since then the Cycler was dropped (too predictable, the owner's call) and the Stacker
  switched to its stronger variant (target 2, band 40).

| Prototype | Win [95% CI] | vs sparse / d1 / hard | Distinct (default definitions) | Other signatures | Nearest shipped neighbour (boards, combos) | Cost | Caps / 3,000 | Bar A |
|---|---|---|---|---|---|---|---|---|
| Stacker | +1.7 [+0.3, +3.1] | +2.0 / +1.8 / +1.3 | combos +0.040 (boards +0.024, not distinct) | payoff hits +0.14, payoff swing +0.012 (share), arc late-early +0.020 | Opener (+0.035, +0.010) | 1.10x | 3 | pass |
| Stacker (its set) | +0.6 [-1.0, +2.1] | +1.5 / +1.0 / -0.6 | combos +0.046 | payoff hits +0.24 | | | 2 | pass |
| Late Bloomer | -0.5 [-2.3, +1.3] | -0.1 / -0.1 / -1.2 | boards +0.063, combos +0.102, payoff hits +0.82 | board breadth +0.091; arc 3-7 -0.024, 11-15 -0.007, late-early +0.017; combo breadth +1.20 under `--combos slot` | Fortress (+0.027, +0.103) | 1.29x | 2 | pass |

Notes on the table:
- Every pair among the two kept prototypes and the 11 shipped personas is distinct. The Stacker's
  nearest, the Opener, is distinct on boards only (+0.035; combos +0.010); the Late Bloomer's,
  Fortress, on combos.
- The Stacker's boards distance (+0.024) misses the minimum because the board abstraction records
  "boosted" as one bit: stacking past the first boost does not show.
- Measured and dropped: the Cycler, -0.4 [-1.8, +0.9] (+1.8 / -1.9 / -1.1), combos +0.085 and
  payoff hits +0.27, nearest the Opener (+0.030, +0.047), 1.11x: too predictable (the owner's call).
- Cost is decision Ir against the shipped search's in the same games.
- The base itself caps 9 times in 3,000 games.

**1. Combo breadth: Improviser, then Cycler (both dropped).**
- *Improviser*: a slot is penalised for repeating any of its last n actions (n = 1, 2, 4; band 30).
  - Distinct on combos (+0.10) at -1.4 to -2.1, but its default combo breadth is 0.
- *Cycler*: each slot prefers the lane after the one it last played, so the sequences it adds repeat
  across games. Band 30 cost -2.5; band 15 costs -0.4 and keeps combos and payoff hits. It passed
  the bar but was dropped as too predictable (the owner's call).
- **The family is out of reach as defined.**
  - A doubles combo is a pair of consecutive *joint* actions. On random drafts hardly any recurs in
    the 20 games a signature needs: even Hexer, distinct everywhere else, scores 0.
  - Its old raw-visit count was carried by stalled games: one game repeating a pair 280 times made a
    "signature", and every persona's stall guard then read as negative breadth.
  - `--breadth games` (signatures by the games visiting them) and `--combos slot` (each slot's
    consecutive actions, the singles unit) are options alongside the old definitions.
- **Under both options combo breadth is reachable.** Hexer +1.42, Countdown +1.31, Late Bloomer
  +1.20, Fortress +0.98, Field Lord +0.97, Cycler +0.42 per game. So it marks the orderings at least
  as much as the anti-habit rules: the Cycler's distinct signature is its sequences (combos), not
  breadth.

**2. Stacker (boards via stat boosts).**
- The rule: the slot that can stack (Triple Think, Deadlift, Get Slippery, Loop, Initialize; the
  healthier one if both can) boosts while its partner hits, debuffs or shields the opposing slot
  threatening it most; at its target, or under 50% HP, it sweeps (KO first, then by damage).
- A team set (`--team set:stacker`) guarantees a stacking mon plus guards and debuffs.
- Variants:

| Variant | Win | Distinct |
|---|---|---|
| **target 2, band 40 (ships)** | +1.7 [+0.3, +3.1] (the best win of any doubles persona) | combos only (+0.040); boards +0.024 |
| target 3, band 40 | +1.5 | combos only |
| sweep joined by the partner | +1.4 | combos only |
| target 3, band 70 | +0.1 | boards +0.033 and combos |

- The board abstraction records "boosted" as one bit, so stacking beyond the first boost does not
  show. The band-70 variant reaches boards because it boosts in more positions; the two variants are
  not distinct from each other (boards +0.003, combos +0.016).
- The exploration kept the band-70 variant for its boards distance; the owner chose the stronger
  target-2 variant, distinct on combos only.
- On its set the target-2 Stacker reads +0.6 [-1.0, +2.1], combos +0.046 (the band-70 variant: +1.0,
  combos and payoff hits).

**3. Late Bloomer (arc).**
- The rule: attrition until turn 6 (guard when hurt, status the unstatused opposing slot, rest when
  spent; attacks last), then a boost while unboosted, then KOs and damage.
- Phase turn 4, 6 and 9, and a cash-out that finishes the weakest opponent first: all distinct on
  boards, combos and payoff hits, at -0.5 to -1.3.
- Turn 6 has the best cost and the clearest ramp: it trails early (-0.024 at turns 3-7) and closes
  the gap by turns 11-15 (-0.007, late-early +0.017 [+0.007, +0.028]).
- **No variant leads late.** Within a band of the base's values, the arc's late half moves with the
  win rate: the only positive late arcs measured are the Stacker's (+0.008) and Tempo's (+0.004),
  the two personas that win more. "Trails early, catches up" is reachable. "Leads late" needs a
  stronger persona, not a different one.

**4. Payoff swing: a metric artifact in units, and a real wash-out in doubles.**
- **The script's definition is not trajlab's** (retired; git history, `bin/trajlab.rs`).
  - Trajlab summed each mon's HP fraction clipped to [0, 1], so a 4-mon team spans 0..4: about 4x
    the script's team-HP share.
  - Its window starts at the investment turn (that turn through 4 more); the script's starts the
    turn after.
  - It clips HP at 0, where the script counts overkill (capped at the mon's max HP).
  - Both kept 0.02 as the minimum, so the script's minimum is about 4x stricter.
- **In singles the old results reproduce under trajlab's units.** The added family is
  `payoff swing (mons)`. On 300 drafts x 3: Brawler +0.049 [+0.019, +0.080] and Countdown +0.040,
  both distinct (Ramp +0.016, n.s.). On the singles re-measure (1,000 drafts x 3): Brawler +0.041 and
  Countdown +0.043, distinct; Ramp +0.002, n.s. (Singles results). The same runs under the script's units read +0.012 to +0.019,
  under its minimum. The earlier `persona_metrics.py` singles validation that passed them (+0.049 /
  +0.035) counted overkill: the log's per-turn HP loss runs past 0 (a hit can take 1,177 HP off a
  mon; about 800 entries per singles run exceed the mon's max HP). The script now caps each loss at
  the mon's max HP; the mons family clips each mon at 0 as trajlab did.
- **Noise:** about 3-5 investments per game, per-investment SD 0.17-0.20 team share. At 3,000
  games the 95% interval is about +-0.008 (share) or +-0.02 (mons), so the family can resolve
  effects of the minimum's size.
- **In doubles no persona raises it under either definition.** In mons units the shipped personas
  read -0.009 to -0.054 (Hexer). A doubles investment costs its slot's attack while both opposing
  slots keep hitting, and trajlab's window counts that turn. The personas read better without it
  (share units: -0.013 to +0.006), so the setup turn itself is the cost.
- **The Stacker is the only doubles rule with a positive swing:** +0.012 [+0.004, +0.020] share for
  the target-2 variant (+0.013 in mons, n.s.), still under the minimum. It converts its setups into
  hits (+0.14 to +0.30 payoff hits) but not into a lasting HP lead.
- **Conclusion:** keep the family, but measure it in trajlab's units (the added row) when comparing
  with the old singles results. In doubles, a setup's lasting HP payoff has not been reached by any
  rule tried.

### Leads (`duo_lead.rs`)

Before this, every doubles persona except the Opener led with the shipped search's maximin pair
(`doubles::lead_values`), so a persona's game began exactly as the base's did.

**Rule.** A persona with a lead rule ranks each own pair by what its two mons carry, then plays its
most preferred pair among those whose maximin value is within `LEAD_BAND` (3 eval units) of the
best. Ties go by value, then by the search's order.
- The rank asks whether the pair carries the rule's pieces. A tie-break inside a rank uses the
  pair's threat (each mon's best share of an opposing mon's HP in one hit) or its bulk.
- A team on which every pair has the same rank lacks the pieces, and the persona keeps the shipped
  lead.
- Brawler (hitters) and Fortress (tanks) are pure orderings and always apply.
- **The lead search is nearly blind.** A team's lead pairs usually sit within a few eval points of
  each other (for example `-6.0, -6.0, -6.2, ... -6.2`, or `0.0` x 9 then `-0.3` x 3). So bands of
  3, 10 and 30 choose almost alike: bands 10 and 30 gave byte-identical runs, and band 3 still
  changes 38-72% of leads. The narrowest band was kept.

| Persona | Lead rule |
|---|---|
| Brawler | the pair with the most threat |
| Hexer | status spreaders (a status move at >= 50%), two if it can |
| Fortress | the bulkiest pair (base HP x (Def + SpDef)) |
| Countdown | delayed payoffs (Q5, Grand Respite, Somniphobia, Old Vengeance, Hard Reset, Time Flip) |
| Field Lord | a field setter |
| Splitter | two attackers whose best targets differ |
| Tempo | Time Flip beside a priority move, else Time Flip |
| Stacker | the stacking mon beside a shield (a guard, debuff or attacker), else the stacking mon |
| Late Bloomer | the team's ace (the hardest hitter) held back, status / guard pieces in front |

**Measured** (1,000 drafts x 3 opponents; *after* = with its lead rule, *before* = the shipped
lead; distances from the base's floor, as elsewhere). In the *early boards* column, the figure in
brackets is the Anchor control (below).

| Persona | Leads differing from base | Win before -> after [95% CI] | after vs sparse / d1 / hard | Distinct, before -> after | Boards | Combos | Early boards (Anchor) | Kept |
|---|---|---|---|---|---|---|---|---|
| Brawler | 0.68 | -1.3 -> -0.5 [-2.7, +1.5] | +1.1 / -0.1 / -2.5 | combos -> boards, combos | 0.004 -> 0.037 | 0.043 -> 0.092 | 0.014 -> 0.093 (0.079) | yes |
| Hexer | 0.56 | -3.5 -> -2.1 [-4.4, +0.0] | -1.8 / -1.8 / -2.9 | 4 -> 4 families | 0.165 -> 0.201 | 0.118 -> 0.141 | 0.155 -> 0.267 (0.225) | yes |
| Fortress | 0.72 | -0.4 -> -0.0 [-2.2, +2.1] | +0.9 / -0.7 / -0.3 | 3 -> 3 | 0.074 -> 0.086 | 0.054 -> 0.118 | 0.058 -> 0.117 (0.109) | yes |
| Countdown | 0.66 | +0.7 -> +3.2 [+1.2, +5.3] | +4.0 / +3.9 / +1.8 | 4 -> 4 | 0.116 -> 0.169 | 0.077 -> 0.129 | 0.051 -> 0.164 (0.117) | yes |
| Field Lord | 0.52 | -1.3 -> -0.3 [-2.2, +1.7] | +0.1 / +1.0 / -2.0 | 4 -> 4 | 0.132 -> 0.144 | 0.073 -> 0.110 | 0.095 -> 0.135 (0.145) | yes |
| Splitter | 0.54 | -1.7 -> -1.1 [-2.9, +1.0] | -0.4 / -3.1 / +0.1 | combos -> combos | 0.012 -> 0.029 | 0.039 -> 0.076 | 0.015 -> 0.061 (0.080) | yes |
| Tempo (random) | 0.19 | +0.3 -> +1.2 [-0.0, +2.6] | +2.1 / +0.5 / +1.1 | none -> combos | 0.014 -> 0.020 | 0.022 -> 0.039 | 0.016 -> 0.032 (0.072) | yes |
| Tempo (its set) | 0.77 | +1.5 -> +3.1 [+0.9, +5.5] | +3.9 / +2.1 / +3.5 | 4 -> 4 | 0.088 -> 0.095 | 0.058 -> 0.128 | 0.032 -> 0.091 | yes |
| Stacker | 0.53 | +1.7 -> +1.8 [-0.3, +3.8] | +2.3 / +2.1 / +0.9 | combos -> boards, combos | 0.024 -> 0.031 | 0.040 -> 0.077 | 0.037 -> 0.059 (0.077) | yes |
| Stacker (its set) | 0.67 | +0.6 -> +0.8 [-1.4, +2.8] | +1.2 / +1.9 / -0.9 | combos -> boards, combos | 0.024 -> 0.034 | 0.046 -> 0.091 | 0.044 -> 0.065 | yes |
| Late Bloomer | 0.76 | -0.5 -> -0.9 [-3.1, +1.3] | +0.8 / -2.6 / -0.7 | 3 -> 3 | 0.063 -> 0.106 | 0.102 -> 0.135 | 0.071 -> 0.181 (0.122) | yes |
| Sweeper (setup mon up front) | 0.49 | +1.0 -> +0.5 [-1.3, +2.3] | | 3 -> 3 | 0.032 -> 0.034 | 0.051 -> 0.089 | 0.020 -> 0.050 (0.070) | no |
| Bodyguard (support + hitter) | 0.53 | -2.3 -> -2.6 [-4.7, -0.7] | | combos -> combos | 0.000 -> 0.009 | 0.042 -> 0.087 | 0.001 -> 0.046 (0.070) | no |
| Rotation (pivots up front) | 0.38 | -0.7 -> -1.0 [-2.9, +0.9] | | combos -> combos | 0.003 -> 0.013 | 0.062 -> 0.078 | 0.027 -> 0.055 (0.071) | no |

**Anchor control.** Any different lead moves a persona's combos (which mons are on the board early
changes which moves are played). So every persona was also run with one generic rule, "hold the ace
back" (the singles Anchor's idea): the same lead for all of them, different from the base's in 74%
of drafts.
- The Anchor moves combos about as much as the style rules, and so does the Opener's random lead
  (combos +0.10). Combo gains alone do not show style.
- Where a style rule beats the Anchor, it adds something of its own: early boards (Hexer, Countdown,
  Late Bloomer, Fortress, Brawler), or win (Hexer -2.1 vs -5.3 under the Anchor, Countdown +3.2 vs
  +0.8, Field Lord, Tempo, Brawler, Splitter, Rotation, Bodyguard).
- The Anchor also erases the metagame spread: every persona leads the same pair.

**Kept.**
- A rule is kept where it adds identity (a new distinct family, or early boards above the Anchor)
  or win at no identity cost: Brawler, Hexer, Fortress, Countdown, Field Lord, Splitter, Tempo,
  Stacker and Late Bloomer.
- Three rules are dropped; their personas keep the shipped lead:
  - Sweeper: its setup lead adds nothing over the Anchor and costs 0.5;
  - Bodyguard: no new family, -0.3;
  - Rotation: pivot moves are rare (38% of leads change), no new family, -0.3.
- Hexer now passes the bar (-2.1 [-4.4, +0.0], from -3.5): its status spreaders up front are worth
  more than the shipped lead.
- Countdown gains (+3.2 [+1.2, +5.3]): delayed payoffs started on turn 1 pay off before depth 1
  sees them.

**Metagame.**
- *Lead spread:* the share of drafts on which two personas field different lead pairs, averaged over
  all 78 pairs of the 13 doubles personas. It was 0.123 before (only the Opener's pairs differed),
  0.656 with every rule, and 0.622 with the kept nine.
- *Distances:* the mean pairwise distance (`--pair` from B's floor) rises from boards 0.070 /
  combos 0.092 to 0.096 / 0.120 with the kept rules. Every persona's mean distance to the others
  rises, the three without a lead rule included (their neighbours moved away).
- All 78 pairs stay distinct.
- Nearest neighbours that changed:
  - Countdown: Tempo -> Field Lord (0.082, 0.102), and Field Lord: Tempo -> Countdown;
  - Fortress: Tempo -> Opener;
  - Sweeper: Stacker -> Bodyguard;
  - Tempo: Splitter -> Bodyguard.
- The closest pairs are still Brawler / Splitter (0.009, 0.081), Bodyguard / Rotation (0.007, 0.062)
  and Opener / Stacker (0.042, 0.011).

**Cost.**
- One lead decision costs about 4.9M Ir, once per game: about half a normal decision. The lead
  values plus the rule's reads of each mon's moves and threats.
- Decision Ir relative to the shipped search moves by at most +-0.04x, from the changed games, not
  the lead itself.
- Shipped outputs are unchanged: gate3 is identical, and no gate run uses a doubles persona.

## Value personas (`values.rs`)

Every persona above bands the shipped search: it plays the shipped pick unless its rule prefers a
row within a tolerance of it, so its moves stay close to the shipped search's. In singles every such
persona's nearest other pilot is 0.13-0.19 apart in move-name Jensen-Shannon distance; the heuristic
CPU is 0.31 from its nearest, at about -31 points. A value persona changes the decision core
instead:

1. **Its own value system.** The search scores leaves with the persona's evaluator:
   - singles: `evaluator::ValueSpec`, the twelve lanes re-weighted plus ten extra proxies
     (`X_*`: concave and convex HP, active HP, healthy bench, afflicted mons, boosts split by
     side, favourable switch-ins, opposing stamina) and a risk attitude;
   - doubles: `evaluator::DoublesSpec`, the shipped doubles lanes re-weighted plus six (`DX_*`).
   - `search::Leaf` and `doubles::DEv` carry the evaluator through the searches. The shipped bots
     pass the linear evaluator / `None`, so their paths are unchanged
     (`values::tests::shipped_values_play_the_shipped_search`; gate3 identical).
   - **Risk** (`ValueSpec::risk` = λ): in the deepened rows, the opponent's first interior reply
     is weighed (1-λ)·worst + λ·mean instead of the worst alone. That node is searched unpruned;
     the plies below it stay pruned maximin.
2. **Its own loadouts.** A drafted mon whose catalog has moves past the default four equips them in
   place of the default moves the shipped search plays least with it (`Policy::loadout`, applied
   to either seat by `Study::basket` through `draft::equip_pilot_loadouts`). The drafted mons never
   change, so every pilot still plays the same drafts.
3. **The rare line.** Within a band of its own search's best row, it plays the move the shipped
   search plays least with that mon (`SHIPPED_SHARE`, `DOUBLES_SHIPPED_SHARE`: shares from the
   shipped round-robins), through `persona::band_pick`. A switch or rest the search picked is
   never traded. In doubles it first adds the rarest legal joints the candidate generator does not
   offer (at most 4, as the duo rules do), and carries the doubles stall guard.

### Maverick

| | `maverick` (singles) | `maverick-doubles` |
|---|---|---|
| Value system | HP worth Σ 100·(4√h − 1.5h) per mon (a mon's last HP far above its first: keep every mon standing, finish the hurt ones); no saturating stamina lane; risk λ = 0.6 | the shipped doubles lanes with a KO worth 60 (not 150) and 20 per healthy benched mon (at or above half HP) |
| Loadouts | Big Bellow, Equilibrium, All In, Invoke Taboo, Foul Language, Grave Affliction, Sanctify, Quickstorm in place of the least-played default | the same moves, against the doubles shares |
| Rare band | 10 | 10 |

Measured on the round-robin of notes above (every pilot of the mode, 100 drafts per opponent, the
candidate peeking in singles), base the shipped search's own round-robin, floor the shipped search
on `--seed-base 20000`; held-out: a second draft set (`--seed 4242`, 200 drafts per opponent)
against the shipped search's round-robin there.

| | Maverick (singles) | Maverick (doubles) |
|---|---|---|
| Win vs the shipped search's round-robin | +2.9 [-2.1, +8.1] | +4.8 [+0.3, +9.4] |
| Held-out drafts | +2.5 [-1.2, +6.2] | +4.6 [+1.6, +8.0] |
| Head-to-head vs the shipped search | 75% (the shipped mirror 65%) | 49% (mirror 51%) |
| Win rate across the field | 74.7% (shipped 71.8%) | 59.0% (shipped 54.2%) |
| Move-name JS distance: shipped / nearest pilot | 0.363 / Wildcard 0.353 | 0.424 / Late Bloomer 0.395 (25-draft field logs) |
| Action-mix distance: shipped / nearest | 0.144 / Fortress 0.121 | 0.223 / Hexer (doubles) 0.163 |
| Distinct families | combos +0.190, combo breadth +3.32/game, payoff hits +1.23/game | boards +0.048, combos +0.151, payoff hits +1.05/game |
| Other | leads differ +32pp, rest -4.8pp, support moves +12pp, games 3.6 turns longer, 6 turn caps of 1,800 (base 0) | support moves +10pp, pivots -2.1pp, focus fire -3.1pp |
| Cost (decision Ir vs the shipped search; "Cost") | 1.23x (was 1.43x) | 1.10x |

- Its lines: Aurox's Big Bellow (6.3 per game it is drafted, often twice running), Xmon's Invoke
  Taboo (4.0) and Contagious Slumber, Sofabbi's All In, Iblivion's Loop and Renormalize; in doubles
  All In (3.7 per game), Big Bellow, Eternal Grudge, Honey Bribe, Chill Out and Equilibrium, none
  of which the shipped doubles search plays.
- Cost was measured as decision Ir per decision against `greedy` (singles) / `doubles-hard`
  (doubles), 24 games each, on the same drafts as the shipped search. The singles risk node is
  most of it: without risk the Maverick costs 0.98x, and risk at every deepened node 1.57x. The
  bounded risk node ("Cost") brought the singles Maverick from 1.43x to 1.23x, same moves.

### What did not work

- **Re-weighting alone barely moves play.** On the training drafts (`--seed 777`, 300 drafts against
  8 pilots), every re-weighting or extra proxy kept the move-name distance to the shipped search
  at 0.04-0.14 (two shipped runs: 0.04). Anything above about 0.09 cost 3-21 points (status
  pressure x3: -4; own boosts: -10; speed and threat x3: -8; race and threat x5: -21; healthy bench
  x3: -9). HP and KOs decide most moves; the search absorbs the rest. Doubles is the same (all
  within 2 points, distance at most 0.07).
- **Risk alone and the value system alone** did not validate: risk 0.6 on the shipped weights
  +0.0, the Maverick's value system without the loadouts and the rare line +0.6, both near the
  shipped search's moves (0.07, 0.11). Inside the Maverick, the risk node is worth about 2 points
  on both held-out sets (without it +0.5 and +0.7).
- **The rare line alone** reaches the shipped search's distance but not the field's: the Wildcard
  already plays near-tied rows at random, so it is the nearest pilot (band 20: 0.16; band 40:
  0.24, no gain in strength).
- **Disruptor** (the Maverick's value system plus afflicted mons 15, opposing boosts 20 and
  opposing stamina 8, with loadouts that drop each mon's most-played set-up move instead): -2.0 and
  -1.2 on the two sets, 0.33 from its nearest pilot (Pivot) and 0.34 from the Maverick. In doubles,
  dropping set-up moves cost 7-10 points on the training drafts.
- Loadouts on the shipped search play some unlocked moves rarely (Grave Affliction 1-2% of
  Ghouliath's moves, Sanctify 2-4% of Inutia's); Big Bellow is the exception.

## State novelty (`texture.rs`, `scripts/state_novelty.py`)

Every family above compares a persona with the shipped search. `scripts/state_novelty.py` asks a
different question: how rarely does the rest of the FIELD (every shipped CPU and persona of the mode)
reach the boards a pilot reaches, and play the move combinations it plays?

- **Board.** At each free decision: phase (turns 1-3 / 4-8 / 9-15 / 16+), live mons per side, team HP
  share in thirds, hurt mons (under a third of their HP), afflicted mons (last seen burn..zap), any
  field up, actives net boosted, active stamina band. Scored on a projection (late phases merged, a
  KO lead) and on four views: tempo, health, status, effects.
- **Combinations.** A mon's two-turn line (its action at the previous own free decision and this one)
  and, in doubles, the two slots' joint. `pairing` keeps only combinations whose two parts the field
  plays often (each >= 0.1% of its combinations) and scores -ln p(pair) + ln p(first) + ln p(second):
  familiar moves put together in an unfamiliar way. A single rare move is not a novel combination.
- **Field and scoring.** One equal share per reference pilot, one per game (a stalled game weighs no
  more than a short one), the pilot itself left out. A game is scored against the field's games on
  the other draft folds (draft % 5): the field's personas replay many of the shipped search's games
  exactly, and scored in-sample the shipped search read as the least novel pilot of all and its own
  floor as novel. Paired differences against the shipped search on the same games, bootstrap over
  drafts. `tail`: share of decisions in the rarest states holding 10% of the field's mass. Board
  distance: Jensen-Shannon divergence summed over the views.
- **Calibration.** The floor (the shipped search on `--seed-base 20000`) reads as noise on every axis:
  singles board surprise +0.03 [-0.07, +0.13] nats, tail +0.002, board distance 0.014; doubles
  -0.03 [-0.10, +0.04]. Turn-capped games carry no measurable share of any pilot's tail visits.
- `texture.rs` reads the same board from the Engine; its rarity tables are `state_novelty.py --tables`
  (cross-checked against the logs on 451 singles and 55 doubles decisions: they differ only where a
  benched mon's status changed out of sight).

Where today's pilots land (round-robin logs, 100 drafts per opponent; doubles personas 25):

| Singles | board surprise vs shipped | tail | lines surprise | pairing |
|---|---|---|---|---|
| Greedy | +0.56 [+0.44, +0.68] | +0.100 | +0.07 | +0.02 |
| Heuristic | +0.45 [+0.35, +0.56] | +0.082 | +0.09 | -0.05 |
| Hexer | +0.40 [+0.29, +0.50] | +0.060 | +0.18 | -0.00 |
| Converter / Brawler | +0.27 / +0.24 | +0.052 / +0.048 | +0.05 / -0.01 | |
| Ramp, Anchor, Sweeper, Countdown, Fieldlord, Fortress, Pacer | +0.09 to +0.14 | | | |
| Wildcard | +0.04 | +0.007 | +0.16 | +0.03 |
| Maverick | +0.07 [-0.03, +0.18] | +0.006 | +0.91 | +0.00 |
| **Explorer** | **+0.25 [+0.16, +0.35]** | **+0.029** | +0.48 | -0.07 |
| Floor | +0.03 [-0.07, +0.13] | +0.002 | +0.01 | -0.01 |

| Doubles | board surprise | joints surprise | lines surprise | pairing (lines) |
|---|---|---|---|---|
| Hexer | +0.38 [+0.25, +0.52] | -0.02 | +0.25 | +0.04 |
| Late Bloomer / Fortress / Countdown | +0.20 / +0.20 / +0.18 | | +0.33 / +0.13 / +0.19 | / +0.08 / +0.07 |
| Maverick | +0.07 [+0.02, +0.13] | +0.53 | +1.26 | +0.01 |
| **Explorer** | **+0.18 [+0.12, +0.25]** | -0.02 | +0.19 | +0.02 |
| Floor | -0.03 [-0.10, +0.04] | -0.01 | -0.01 | +0.02 |

No pilot before the Remixer (below) pairs familiar moves in unfamiliar ways (pairing within +-0.1
everywhere): the Mavericks' combination novelty is their rare moves.

### Explorer

`explorer` / `explorer-doubles` (`values.rs`): the Maverick's value system and loadouts plus a
**rare-state band**. Each row's next board is simulated one turn ahead on a fork (singles: against the
revealed move; doubles: the opposing slots resting) and scored by `texture::rarity` on the status and
effects views; within the band of its own search's best row it plays the rarest. Singles band 20
(ties by the Maverick's move rarity); doubles band 100, scoring only what its own play makes
(`Texture::agency`: opposing afflictions, fields, own boosts, opposing stamina drain).

| | Explorer (singles) | Explorer (doubles) |
|---|---|---|
| Win vs the shipped search: round-robin | +1.1 [-4.2, +7.0] | -0.2 [-4.9, +4.8] |
| Second training set (`--seed 777`, 200 drafts) | +1.3 [-2.6, +5.1] | -2.8 [-6.0, +0.1] |
| Held-out (`--seed 4242`, 200 drafts) | +0.7 [-3.2, +4.4] | -0.1 [-3.2, +3.0] |
| Head-to-head vs the shipped search | 71% (mirror 65%) | 45% (mirror 51%) |
| Win rate across the field | 72.8% (shipped 71.8%) | 54.0% (shipped 54.2%) |
| Board surprise vs shipped (round-robin / seed 777 / held-out) | +0.25 / +0.24 / +0.20 | +0.18 / +0.14 / +0.17 |
| Board surprise vs the Maverick (paired) | +0.20 [+0.13, +0.28] | |
| Board distance: shipped / nearest pilot (floor 0.014) | 0.060 / Maverick 0.015 | 0.063 / Maverick 0.049 |
| persona_metrics families | boards +0.040, combos +0.200, combo breadth +3.4/game, payoff hits +1.3/game | boards +0.153, combos +0.120, board breadth +0.49/game, payoff hits +0.39/game |
| Turn caps | 2 of 1,800 (shipped 0); held-out 14 of 3,600 | 0 |
| Other | games +3.2 turns; rest -4.7pp, support moves +10pp | double-KO turns +1.9pp, pivots -2.2pp |
| Cost (decision Ir vs the shipped search; the Mavericks 1.23x / 1.10x; "Cost") | 1.16x (was 1.38x) | 1.15x (was 1.17x) |

- Singles boards: late wins played out slowly, four live mons against one to three past turn 15
  (23% of its decisions, shipped 14%), two own mons under a third of their HP while still four up, stamina run down to 0-1,
  more afflicted boards late. Lines: Aurox's Big Bellow (twice running), Sofabbi's All In, Xmon's
  Contagious Slumber twice and Invoke Taboo, Nirvamma's Equilibrium, Volthare's Round Trip.
- Doubles boards: a field up with both sides' stamina drained (4.0% of its decisions, shipped 1.7%),
  two opposing mons afflicted by turns 4-8. Lines: Rubikid's Time Flip › Color Launch, Embursa's
  Q5 › Set Ablaze, Volthare's Dual Shock twice, Sofabbi's Snack Break › All In.
- Its distribution of boards stays close to the Maverick's (board distance 0.015 in singles), but its
  boards are significantly rarer: it is the Maverick pushed into the field's tail.

What did not work:
- **Curiosity in the value system** (the views' rarity as leaf lanes): singles +0.10 at -1 point,
  doubles +0.00-0.03. The search absorbs a small bonus; a large one loses.
- **Wider singles bands**: status + effects at 30 / 40: +0.31 / +0.44 but -2.6 / -4.6 points over
  the training sets; all four views (tempo and health too) at 20 / 40: less novelty per point;
  status alone or effects alone: no better. Agency in singles: -3 to -5 points.
- **Shipped values under the band** (no Maverick value system): -4.9 and -9.8 on the two training sets.
- **Doubles**: status lanes (afflicted mons worth 20-40) and bands of 10-60: within noise of the
  doubles Maverick's boards (+0.00-0.10). Band 150: +0.22 at -5.4. Double-KO set-ups, mirrored /
  split lines and slot sacrifice were not tried.
- **Pairing**: no lever here raises it; it takes a pair-rarity band (the Remixer, below).

### Remixer (pair rarity, `pairing.rs`)

`remixer` / `remixer-doubles` (`values.rs`): the shipped search itself (its evaluator, the drafted
loadouts, no risk node) plus a **pair-rarity band** (`PairBand`). The persona remembers what its
active did at its previous free decision; within a band of the search's best row it plays the row
that completes the rarest *familiar* pair under a frozen field table, if that pair beats the
shipped pick's by at least the band's gain:

- **Table** (`pairing.rs`, `scripts/state_novelty.py s|d --field=... --pair-tables`): per action
  *category* (a move's class: Physical / Special / Self / Other; rest; switch), a 6x6 table of lines
  per mode over the state-novelty field
  (every shipped CPU and persona of the mode except the Remixer on the round-robin drafts, one share
  per pilot and per game). A combination counts only when both categories are familiar (at least
  0.1% of the field's combinations in that position) and scores -ln p(pair) + ln p(first) +
  ln p(second); a pair the field never plays scores at the probability floor. Move classes come
  from `drool/moves.csv`, so the tables do not go stale when a move is renamed or added.
- **Singles** (`REMIXER`): band 35, gain 0.1 nat, only a move is traded for (never a rest or a
  switch). A decision with no line to complete (the first free turn of a stint), or whose actions
  cannot pair the gain apart, plays the plain search without the band's wider guidance pass.
- **Doubles** (`REMIXER_DOUBLES`): band 30 (a KO is worth 150 there), gain 0.25 nat summed over both
  slots' lines (no joint term), and the 4 highest-gain joints the candidate generator does not offer
  join the root first (`JointValues::add_row`); the doubles stall guard as every doubles persona.

**Abstraction (2026-12-18).** The tables were at the move-name level (4,150 table lines) until they
were cut to categories. Measured on a fresh round-robin field (100 drafts per opponent in singles,
25 in doubles), 1,000 blind drafts, pairing scored at the move-name level as above, paired against
the shipped search's mirror (singles 50.0%; doubles 50.0% vs shipped, 77.0% vs Hard):

| | Names, band 30 / gain 1 | Categories, shipped band / gain |
|---|---|---|
| Singles: pairing (lines) / win | +0.087 / 51.7% | +0.082 (94%) / 50.0% (band 35 / 0.1) |
| Doubles: pairing lines / joints | +0.211 / +0.265 | +0.145 (69%) / -0.076 (band 30 / 0.25, lines only) |
| Doubles: win vs shipped / Hard | 49.8% / 76.4% | 50.5% / 77.4% |

At category level a 1-nat gain rarely fires (singles +0.031, doubles lines +0.108 at band 30 / gain
1); lowering the gain recovers it. Singles settings tried (pairing / win): 30 / 0.5 +0.058 / 52.4%;
30 / 0.25 +0.065 / 51.3%; 30 / 0.1 +0.070 / 51.1%; 20 / 0.25 +0.045 / 50.5%; 40 / 0.25 +0.086 /
48.9%. Doubles with a category joint term kept +0.121 lines / -0.028 joints at band 30 / 0.25, and joint
pairing stayed near zero at every setting (gain 0.1: -0.021; band 45: -0.046 at 46.8% / 73.2%), so
the joint term was dropped: lines only, gain 0.25 (gain 0.1: +0.139 / -0.090, 50.2% / 76.7%). The
doubles Remixer keeps about two thirds of its line novelty and plays joints slightly more common
than the shipped search's. The results table below was measured with the move-name tables.

Strength is measured blind (no reveal), paired per draft against the shipped search's own mirror on
the same drafts (1,000 drafts; doubles against `doubles-hard` and `doubles-sparse-shipped`),
floor the shipped search on `--seed-base 20000`. Novelty on the same blind runs is
`state_novelty.py` against the round-robin field (held-out sets `--oos`); the round-robin rows are
the 100-draft round-robins (the candidate peeking in singles).

| | Remixer (singles) | Remixer (doubles) |
|---|---|---|
| Blind win vs the shipped search's mirror (train) | +0.5 [-1.9, +3.0] (raw 50.5%, mirror 50.0%) | -0.1 [-2.1, +1.9]; vs shipped +0.7 [-2.1, +3.7], vs Hard -0.9 [-3.7, +1.6] |
| Held-out `--seed 4242` | -3.1 [-5.5, -0.6] (raw 50.4%; the mirror read 53.5%, its floor -3.7) | -0.5 [-2.6, +1.5]; vs shipped -0.6, vs Hard -0.4 |
| Held-out `--seed 777` | +0.3 [-2.2, +2.6] (raw 49.7%, mirror 49.4%, floor +1.3) | |
| Head-to-head, blind | 50.5% / 50.4% / 49.7% vs the shipped search | 49.6% vs shipped (mirror 48.9%), 76.0% vs Hard (shipped 77.0%) |
| Round-robin: vs the shipped search / across the field | 62% (mirror 65%) / 69.7% (shipped 71.8%) | 49% / 54.3% (shipped 54.2%) |
| Pairing, lines (blind train / held-out; floor) | +0.116 [+0.106, +0.127] / +0.119, +0.115; floors +0.005, +0.008, +0.001 | +0.240 [+0.228, +0.254] / +0.249; floor +0.005 |
| Pairing, joints | | +0.135 [+0.104, +0.165] / +0.190; floor -0.032 (a pilot playing the shipped search's moves under a new name reads -0.165: the shipped search is left out of its own field) |
| Pairing, round-robin (floor; Explorer; Maverick) | +0.113 [+0.095, +0.130] (-0.012; -0.066; +0.004) | lines +0.261 (+0.034; +0.018; +0.012); joints +0.077 [+0.001, +0.151] (-0.049; -0.174; -0.096) |
| Board surprise (blind train / held-out; round-robin) | +0.038 / +0.047, +0.070 (floors +0.003, +0.040, +0.077); +0.057 [+0.002, +0.111] (floor +0.029) | +0.031 / +0.037 (floors -0.031, +0.020); +0.074 [+0.003, +0.138] (floor -0.063) |
| Move-name JS distance, round-robin: shipped / nearest pilot | 0.064 / Trickster 0.064 (two shipped runs: 0.04) | 0.181 / Late Bloomer 0.219 (25-draft field: 0.241 / 0.152) |
| Turn caps | 2 of 1,000 (base 0, floor 2); held-out 2 and 2 (floors 3 and 1); round-robin 1 of 1,800 | 1 of 2,000 (base 4); held-out 1 (base 2); round-robin 0 |
| Other (blind train) | rest -0.9pp, support moves +1.9pp, repeats -2.5pp; games +0.9 turns | support moves +2.2pp; games -0.1 turns |
| Cost (decision Ir vs the shipped search; "Cost") | 5.56M, 1.08x | 8.71M, 1.18x |

The pairing is not stalling: turn caps sit at the floor's, games are within a turn of the shipped
search's, and the singles Remixer rests less than it.

- Singles lines it plays that the field does not (per 100 games, Remixer / shipped search): Embursa
  rest › Heat Beacon 34.0 / 3.9; Ghouliath Infernal Flame › Osteoporosis 17.0 / 0.9; Iblivion
  Loop › Loop 12.0 / 1.9; Volthare Dual Shock › Round Trip 8.1 / 0.3; Ekineki Sneak Attack › Sneak
  Attack 6.5 / 0.2; Sofabbi Guest Feature › Gachachacha 5.8 / 0.3 and back 6.7 / 0.7; Aurox Iron
  Wall › Iron Wall 4.1 / 0.5 and Iron Wall › Volatile Punch 4.8 / 0.5; Glob Water Claw › Get
  Slippery 10.0 / 4.2.
- Doubles lines: Embursa Set Ablaze › Honey Bribe 10.2 / 0.0 and back 7.7 / 0.0, rest › Heat Beacon
  6.7 / 0.0; Sofabbi rest › Snack Break 10.7 / 2.4; Inutia Initialize › rest 7.5 / 0.7. Joints:
  Glob rest beside Embursa Set Ablaze 9.8 / 2.5; Inutia Big Bite beside Gorillax Blow 3.1 / 1.1;
  Glob Water Claw beside Volthare Mega Star Blast 2.4 / 0.8; Nirvamma Scary Numbers beside Rubikid
  Preordain 1.6 / 0.1; Iblivion Unbounded Strike beside Embursa Honey Bribe 1.8 / 0.0.
- persona_metrics against the shipped search (blind): singles combos and combo breadth distinct;
  doubles boards, combos and payoff hits distinct.

What each lever costs (singles: band / gain / moves only, blind train, 1,000 drafts):

| Variant | Win | Pairing | Board |
|---|---|---|---|
| band 10 / gain 0.25 | -1.9 | +0.115 | +0.063 |
| band 20 / 0.25 | -2.6 | +0.191 | +0.088 |
| band 20 / 0 | -4.1 | +0.210 | +0.102 |
| band 20 / 1 | +2.3 | +0.096 | +0.017 |
| band 30 / 0.5 | -4.1 | +0.239 | +0.115 |
| band 40 / 0.25 | -11.1 | +0.360 | +0.189 |
| band 40 / 1 | -2.0 | +0.187 | +0.042 |
| band 60 / 1 | -6.6 | +0.263 | +0.073 |
| **band 30 / 1 / moves only (shipped)** | **+0.5 (held-out -3.1, +0.3)** | **+0.116** | **+0.038** |
| band 40 / 1 / moves only | -0.3 (held-out -4.4, -1.8) | +0.156 | +0.054 |
| band 40 / 0.75 / moves only | -2.3 (held-out -5.7) | +0.204 | +0.102 |
| band 40 / 0.5 / moves only | -3.0 (held-out -10.8) | +0.258 | +0.169 |
| band 50 / 1 / moves only | -2.5 | +0.183 | +0.072 |
| the shipped one with the Maverick's loadouts | -1.8 | +0.064 | +0.028 |
| the shipped one under the Maverick's values (no risk) | -1.6 | +0.105 | +0.045 |
| the Maverick's values (no risk), no band | -1.3 | +0.008 | +0.031 |

Doubles (blind train, against Hard and the shipped search; pairing lines / joints):

| Variant | Win (Hard / shipped) | Pairing | Board |
|---|---|---|---|
| band 10 / gain 0.25 | -1.5 / -0.5 | +0.149 / -0.033 | -0.022 |
| band 30 / 0.25 | -6.7 / -4.9 | +0.237 / +0.125 | -0.021 |
| band 100 / 0.25 | -22.9 / -19.6 | +0.380 / +0.356 | -0.005 |
| band 30 / 1 | -3.2 / -2.9 | +0.187 / +0.068 | -0.024 |
| band 30 / 1, joint weighed 2 | -5.4 / -4.2 | +0.164 / +0.150 | -0.018 |
| band 10 / 0.25 / 4 extra joints | +2.1 / +3.3 | +0.192 / +0.015 | +0.025 |
| band 20 / 0.25 / 4 extra | -0.4 / +0.8 (held-out -0.2 / +1.8) | +0.243 / +0.099 | +0.030 |
| band 30 / 0.25 / 4 extra | -2.1 / -1.8 | +0.296 / +0.171 | +0.052 |
| **band 30 / 1 / 4 extra (shipped)** | **-0.9 / +0.7** | **+0.240 / +0.135** | **+0.031** |
| band 30 / 1 / 8 extra | -2.1 / +0.9 | +0.248 / +0.137 | +0.045 |
| band 40 / 1 / 4 extra | -3.4 / -1.5 | +0.283 / +0.177 | +0.047 |
| the shipped one under the doubles Maverick's values | +0.4 / +1.1 | +0.246 / +0.149 | -0.003 |
| the shipped one with the Maverick's loadouts | -1.8 / -0.6 | +0.249 / +0.158 | +0.020 |
| no band (the stall guard alone) | -0.1 / +0.0 | +0.008 / -0.165 | -0.018 |

What did not work:
- **Wide bands, low gains.** Pairing grows with the band, strength falls faster: singles band 40 at
  gain 0.25 cost 11 points; doubles band 100 cost 21. The one-nat gain is the efficient lever: it
  keeps only trades worth making.
- **A priced walk** (a row's tolerance = 5-20 eval units per nat of gain, capped by the band):
  +0.081 at -0.3, +0.117 at -1.7, +0.214 at -4.0; below the flat band with a one-nat gain.
- **Coarser tables** (move class, attack / support): less pairing at equal strength (above).
- **Trading toward rests and switches** (singles): band 40 / gain 1 with every row +0.187 at -2.0,
  moves only +0.156 at -0.3; the rests it trades for are expensive. Band 40 moves only is the more
  novel option (one constant away), at about -2.2 points over the three draft sets against -0.8
  for band 30.
- **The Maverick's value system or loadouts** under the band: in singles less pairing (+0.105, and
  +0.064 with loadouts: they bring moves the field does not play, which pair with nothing) for no
  gain in strength; in doubles the same pairing within noise, the loadouts 1.2 points weaker.
- **Doubles without extra joints**, or the joint weighed double: the candidate generator's own
  joints hold few rarely-paired ones, so the band reaches for worse joints; the 4 extra joints
  (deepened like any row) made the band stronger at every width.

## No dead moves (`fizzle.rs`)

Every persona of both modes avoids actions that do nothing; the shipped bots are unchanged.

**Dead.** A move is dead when playing it changes nothing a player cares about compared with
resting, the opponent's action held fixed: the two forked turns end identical except for the
acting mon's own stamina, and that is no higher than after the rest (spending stamina is not a
change). "Identical" is the whole outcome (`audit::signature`: actives, KOs, every mon's deltas and
skip flag, every effect and its data, the battlefield, globalKV), read first as a cheap digest.
- **Own bookkeeping is not a change** (`audit::Own`): the data (not the presence) of the move's own
  contract's effects on the mover, and the globalKV entries keyed by (the mover, the move's
  contract). Snack Break at full HP only bumps its halving counter (globalKV, keyed
  `keccak(player, mon, SnackBreak)`), so it is dead; hurt, it heals. Iron Wall's and Loop's first
  casts add their effect, so they stay live. In the survey the rule decides Snack Break almost
  entirely (558 of 583 verdicts), then Modal Bolt (17, a spent mode) and Chronoffense (8).
- **A rest** is live below the stamina cap (it restores stamina). At the cap it is compared with
  the slot making no submission at all (a lane past the mon's four, which the Engine skips: no
  move, no rest trigger) and is dead when that changes nothing; a rest that triggers something
  (Hard Reset) stays live. Against Xmon the comparison reverts (Old Vengeance reads the submitted
  lane) and the rest reads live. **A switch** is never dead.
- **No live option.** A dead rest outranks a dead move: when nothing live is within the margin the
  pick is the best row whose only dead part is a rest (in doubles the other slot keeps its best
  live move), else the dead slots rest (`persona::settle`, `fizzle::Dead`).
- **Randomness**: the Engine's rng is a hash of the salts, so fixed salts roll the same accuracy
  every turn; the salt pairs are drawn from the turn id and the first reply is compared on 6 of
  them, dead only if none changes anything (a 60% move reads dead 0.4% of the time when it would
  only miss).
- **The opponent's action**: the revealed move when the persona peeks; blind, rest and then each of
  its moves (dead only against all of them; switches left out); doubles per slot, the opposing slots
  resting, then the 2 most threatening staying joints.

Tests against the Engine (`fizzle::tests`, `persona::tests`): Loop again this stint, a second Iron
Wall, Chill Out on a frostbitten target, Chain Expansion already up, Gilded Recovery with nothing to
cure, Snack Break at full HP (dead) and hurt (live), Iron Wall's and Loop's first casts (live), a rest
at and below the cap (singles and doubles), Invoke Taboo against a rest, a switch, a move and blind,
the doubles slots, the no-live-option fallback, and every persona config playing under 1% (doubles
3%) seen-dead moves where the shipped searches play 2-9%.

**Where.** `persona::band_pick` forbids a dead pick and picks again under the same preference (the
catastrophe margin then at least `FIZZLE_CAT` = 120); `persona::settle` replaces a dead final pick
with the best live row; every persona's final pick goes through it (`band_decide`, `persona::plain`
for the singles turns a rule leaves alone, `values.rs`'s policies and `live_leaf`, the doubles
stall guard's `avoid`). Only the final pick is checked: one fork pair per free decision that plays
a move (doubles: one joint fork plus one per slot), more only when it is dead.

**Cost** (callgrind, 24 games, decision Ir): the checks are 1.0-1.7% of a singles decision
(Maverick 0.97%, Explorer 1.09%, Fortress 1.33%, Pivot 1.44%, Remixer 1.70%, Brawler 1.71%) and
1.9-2.4% in doubles (Splitter 1.85%, Remixer 1.92%, Hexer 2.11%, Maverick 2.28%, Explorer 2.39%).
Re-picking after a dead pick adds deepened rows: totals +1.1% to +3.6% in singles, +3% to +7% in
doubles (game mix included). Lever if needed: one probe instead of two on a dead re-pick.

**Capped rests and bookkeeping (on top of 009e68a).** Before = 009e68a's rules, after = with
capped rests and own bookkeeping dead, per 1,000 free decisions (doubles survey, 300 drafts blind
against the shipped search; "seen" is dead with the persona's own information, P a capped rest, B
bookkeeping): Bodyguard 13.5 -> 5.0, Fieldlord 17.5 -> 5.4, Late Bloomer 21.1 -> 5.8, Splitter 15.0
-> 4.5, Stacker 16.7 -> 7.2, Sweeper 18.2 -> 5.5, Rotation 25.2 -> 17.7 (mostly the audit's blind
replies disagreeing with the persona's), the doubles Maverick / Explorer 5.9 / 10.7 -> 2.4 / 5.5; the shipped doubles searches 34
(sparse) and 75 (Hard). The doubles Remixer reads 38.6 -> 82.9, all but a few of it one
300-turn game in which both sides' last Iblivions can only rest (every move dead, no bench): a
dead position, played to the cap. Singles (009e68a, peeking, 300 drafts): capped rests were most of
what was left, 3-41 per 1,000 (Anchor 41, Clockwork 38, Countdown 27; Hell 24 blind, plus B 0.8);
blind after (1,000 drafts): Fortress, Hexer, Maverick, Explorer, Remixer seen-dead 2.2, 2.2, 2.8,
2.4, 2.1. Strength, after minus 009e68a paired per draft (blind, 1,000 drafts): Fortress +1.6
[+0.1, +3.0], Hexer +1.3 [+0.1, +2.5], Maverick +0.7 [-0.4, +1.9], Explorer +0.4 [-0.4, +1.2], Remixer
+0.1 [-1.4, +1.7]; doubles (against Hard and the shipped search) Remixer +1.5 [+0.5, +2.5], Field
Lord +0.7 [+0.0, +1.4], Late Bloomer +0.3 [-0.7, +1.1]. The singles after-survey and the cost of
the rest checks were not re-measured.

The measurements below are the first version's (moves only, before capped rests and bookkeeping).

**Rates** (`bench --fizzle`, `scripts/fizzle_rates.py`; per 1,000 free decisions, against the
shipped search of the mode, 300 drafts; singles peeking as munch ships, doubles blind). "Seen" is
dead with the persona's own information; "dead" counts every move that changed nothing against the
opponent's actual action, most of it a mon knocked out or put to sleep first by a move it could not
see.

| Pilot | seen before -> after | dead before -> after |
|---|---|---|
| search-shipped (peek seat; blind 12.8) | 19.3 | 39.6 (both seats) |
| greedy / heuristic | 55.7 / 50.4 | 55.7 / 50.4 |
| Brawler, Sweeper, Countdown, Field Lord | 27-34 -> 0.3-0.8 | same |
| Hexer, Fortress | 38.6, 41.4 -> 0.7, 0.2 | same |
| Trickster, Stormcaller, Clockwork, Ramp | 27-44 -> 0.3-0.9 | same |
| Pivot, Pacer, Anchor, Converter, Wildcard | 28-38 -> 0.2-0.6 | same |
| Maverick, Explorer, Remixer | 56.1, 35.1, 45.4 -> 1.9, 2.0, 0.6 | same |
| Blind (1,000 drafts): Maverick, Explorer, Remixer | 21.1, 21.5, 16.7 -> 2.2, 1.2, 0.6 | 56.0, 59.6, 53.4 -> 34.8, 39.3, 36.1 |
| doubles-sparse-shipped / doubles-hard / doubles-search-d1 | 29.4 / 74.3 / 25.9 | 107.5 / 189.2 / 184.0 |
| Doubles orderings and duo rules | 25-52 -> 1.3-4.6 (Rotation 13.0, audit artefact) | 104-130 -> 81-90 |
| Maverick, Explorer, Remixer (doubles) | 62.1, 27.3, 32.0 -> 2.7, 0.7, 3.2 | 133.6, 125.2, 100.4 -> 81.9, 101.9, 74.7 |

In peeking singles most of what is removed is moves that would never run (the mon falls or sleeps
first), replaced by an equal-valued rest: idle rests rise 5-20 per 1,000. The rest were real
fizzles: Maverick's Renormalize at Baselight 3 (10.6) and Invoke Taboo against a rest (7.2), Chill
Out on an afflicted target (Fortress 5.5, Hexer 3.9, Explorer 3.3; greedy 35), Loop again this stint
(Remixer 2.0, Explorer 1.6), Iron Wall twice (Remixer 3.1 per 100 games blind, now 0), Sneak Attack
(Pacer 2.7); in doubles the second attack on a target the ally knocks out first, Rubikid's Preordain
(doubles-hard 16), Glob's Holy Molt (doubles Maverick 28.8). The doubles audit's blind replies are
the opponent's first joints, not the persona's most threatening ones, so a few of its "seen"
verdicts (Rotation's Snack Break) disagree with the persona's own check.

**Strength** (blind, 1,000 drafts against the shipped search, after minus before paired per draft):
Remixer +1.2 [-0.2, +2.7], Explorer +1.4 [+0.0, +2.9], Maverick +0.4 [-0.7, +1.5], Hexer +1.2
[-0.2, +2.5]; doubles (against Hard and the shipped search) -0.5 to +0.9, none significantly
negative. The persona_metrics boards / combos families move by at most 0.013.

**Novelty** (partial; the full comparison is deferred): Remixer pairing +0.116 -> +0.095 in singles
(Loop › Loop and Iron Wall › Iron Wall were rare because they are pointless), +0.240 -> +0.236 lines
and +0.135 -> +0.118 joints in doubles; Explorer board surprise +0.267 -> +0.244 singles, +0.150 ->
+0.154 doubles.

## Porting to munch

munch registers persona CPUs next to `maximin` (Hell) in `src/app/services/cpu/registry.ts`. A persona
ports as another key:

1. `MaximinSearchCpu` exposes the `RootValues` seam (root rows, guidance, beam values, shipped pick,
   `deepen`); with no policy it picks exactly what it picks today.
2. `band_pick`, the row read and the orderings port as pure functions over that seam.
3. Plan personas keep per-battle state (running plan, cooldowns, habit log, status sources) in the
   caller-owned `StrategyState`; selection needs a fork, the `HardCpu` heuristic as the blind player
   model and a depth-2 search; `lands` is one forked turn per damaging lane.
