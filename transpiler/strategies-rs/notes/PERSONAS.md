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

Every persona plays exactly like Hell wherever its rule does not apply (forced replacements, the lead
pick, a team without its pieces).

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
tested the same way; a pair failing both boards and combos is **redundant**. The results below were
measured with trajlab, which played every draft from both seats on salted game seeds; bench plays each
draft once, alternating the candidate's seat, so its numbers are comparable but not identical.

Script validation (300 drafts x 3 opponents: search-shipped, greedy, heuristic): Ramp passes exactly
the families below, Brawler too; Countdown passes its five plus payoff hits (+0.28 / game); Trickster
on its set passes combo breadth and also combos (+0.047, p = 0.002), which trajlab had below its
minimum; on random drafts it plays Hell exactly.

## Results

Random drafts unless noted, 150 drafts x 4 opponents (search-shipped, nopeek-wc (since retired), greedy, heuristic);
win diffs from the previous unpaired measure (about ±3):

| Persona | Win diff | Families passed |
|---|---|---|
| Ramp | +1.5 | boards, board breadth, combos, combo breadth, payoff swing |
| Countdown | +2.0 | boards, board breadth, combos, combo breadth, payoff swing |
| Field Lord | +0.0 | boards, board breadth, combos, combo breadth |
| Stormcaller (its set) | -1.3 | boards, board breadth, combos, combo breadth |
| Clockwork (its set) | +1.8 | boards, board breadth, combos, combo breadth |
| Brawler | +2.1 | boards, combos, combo breadth, payoff swing |
| Hexer | -0.2 | boards, combos, combo breadth |
| Sweeper | +0.6 | boards, combos, payoff hits |
| Fortress | -2.4 | boards, combos (marginal) |
| Trickster (its set) | -0.3 | combo breadth (Invoke Taboo lines) |

Dropped: Alchemist (cross-mon prime and cash-in: vetoed), Saboteur (redundant with Hexer, weaker),
Martyr, Ace, Snowball (vetoed), the band-only Ramp (superseded by the plan Ramp), and the Storm, Hard
Reset rest-trap, Rock Pull, Nine Nine Nine, Baselight and Rise plans (lines Hell already plays, or a
cost above the tell).

Redundancy: every pair of kept personas is distinct on random drafts. On Clockwork's and Stormcaller's
sets, Ramp reaches nearly the same boards as the specialist but plays different sequences (it runs their
plans inside its union). Only Ramp, Countdown and Brawler improve the payoff swing; the others create
new boards and sequences without converting them in HP terms (field payoffs are heals, chip and rests).

## Cost

Think time (single thread, vs greedy; Hell 0.55-0.67 ms per decision): Sweeper +5%, Brawler +12%,
archetypes +15-24%, Ramp +37% with two rollout salts; plan selections 0.7-1.4 ms with two salts, at plan
boundaries only (one salt, the default since, halves the selection cost).

## Porting to munch

munch registers persona CPUs next to `maximin` (Hell) in `src/app/services/cpu/registry.ts`. A persona
ports as another key:

1. `MaximinSearchCpu` exposes the `RootValues` seam (root rows, guidance, beam values, shipped pick,
   `deepen`); with no policy it picks exactly what it picks today.
2. `band_pick`, the row read and the orderings port as pure functions over that seam.
3. Plan personas keep per-battle state (running plan, cooldowns, habit log, status sources) in the
   caller-owned `StrategyState`; selection needs a fork, the `HardCpu` heuristic as the blind player
   model and a depth-2 search; `lands` is one forked turn per damaging lane.
