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
| Cycler (exploration) | each slot plays the lane after the one it last played; any fresh action next; a repeat last | 15 / 120 |
| Stacker (exploration) | the slot that can stack a boost stacks three while its partner hits, debuffs or shields that slot's biggest threat, then it sweeps; a team set | 70 / 120 |
| Late Bloomer (exploration) | until turn 6: guard when hurt, status the unstatused, rest when spent, attacks last; then a boost and a sweep | 40 / 120 |

Pack Hunter (both slots on one target, combined-damage KOs first) and Hex Duo (one slot statuses,
its partner cashes in) were measured and removed (below). Field Synergy (a setter and its partner as the user) was not built. The field users (Cloud Strike,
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
overlap, so it sits at the bar rather than clearly below it. It ships as an exception: it is the most
distinct doubles persona (boards +0.165, and the largest distances to the other personas).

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
- **Hexer** (-3.5, shipped as an exception): status first, then cash in, per slot; with opposing-slot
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
  the chosen three.

| Prototype | Win [95% CI] | vs sparse / d1 / hard | Distinct (default definitions) | Other signatures | Nearest shipped neighbour (boards, combos) | Cost | Caps / 3,000 | Bar A |
|---|---|---|---|---|---|---|---|---|
| Cycler | -0.4 [-1.8, +0.9] | +1.8 / -1.9 / -1.1 | combos +0.085, payoff hits +0.27 | combo breadth +0.42 under `--combos slot` | Opener (+0.030, +0.047) | 1.11x | 1 | pass |
| Stacker | +0.1 [-1.4, +1.7] | +1.0 / +0.8 / -1.4 | boards +0.033, combos +0.050 | payoff hits +0.19, arc late-early +0.017 | Sweeper (+0.028, +0.065) | 1.09x | 3 | pass |
| Stacker (its set) | +1.0 [-0.5, +2.6] | +2.5 / +1.2 / -0.7 | combos +0.056, payoff hits +0.30 | | | | 4 | pass |
| Late Bloomer | -0.5 [-2.3, +1.3] | -0.1 / -0.1 / -1.2 | boards +0.063, combos +0.102, payoff hits +0.82 | board breadth +0.091; arc 3-7 -0.024, 11-15 -0.007, late-early +0.017; combo breadth +1.20 under `--combos slot` | Fortress (+0.027, +0.103) | 1.29x | 2 | pass |

Notes on the table:
- Every pair among the three prototypes and the 11 shipped personas is distinct.
- Each prototype's nearest shipped neighbour is distinct on combos, and the Cycler's and Stacker's on
  boards as well.
- Cost is decision Ir against the shipped search's in the same games.
- The base itself caps 9 times in 3,000 games.

**1. Combo breadth: Improviser, then Cycler.**
- *Improviser*: a slot is penalised for repeating any of its last n actions (n = 1, 2, 4; band 30).
  - Distinct on combos (+0.10) at -1.4 to -2.1, but its default combo breadth is 0.
- *Cycler*: each slot prefers the lane after the one it last played, so the sequences it adds repeat
  across games. Band 30 cost -2.5; band 15 costs -0.4 and keeps combos and payoff hits.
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
| target 2, band 40 | +1.7 [+0.3, +3.1] (the best win of any doubles persona) | combos only (+0.040); boards +0.024 |
| target 3, band 40 | +1.5 | combos only |
| sweep joined by the partner | +1.4 | combos only |
| **target 3, band 70 (kept)** | +0.1 | boards +0.033 and combos |

- The board abstraction records "boosted" as one bit, so stacking beyond the first boost does not
  show. The kept variant is distinct because it boosts in more positions.
- On its set it gains (+1.0) but drops back to combos and payoff hits.
- The stronger target-2 variant is not distinct from it (boards +0.003, combos +0.016).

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
  both distinct (Ramp +0.016, n.s.). The same runs under the script's units read +0.012 to +0.019,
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

## Porting to munch

munch registers persona CPUs next to `maximin` (Hell) in `src/app/services/cpu/registry.ts`. A persona
ports as another key:

1. `MaximinSearchCpu` exposes the `RootValues` seam (root rows, guidance, beam values, shipped pick,
   `deepen`); with no policy it picks exactly what it picks today.
2. `band_pick`, the row read and the orderings port as pure functions over that seam.
3. Plan personas keep per-battle state (running plan, cooldowns, habit log, status sources) in the
   caller-owned `StrategyState`; selection needs a fork, the `HardCpu` heuristic as the blind player
   model and a depth-2 search; `lands` is one forked turn per damaging lane.
