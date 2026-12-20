# CPU personas

Status: complete in the Rust arena (`strategies-rs`), not yet ported to munch. `config::PROMOTED`
names the personas that ship.

Hard (`heuristic`) and Hell (`search-shipped`) differ in strength, not in character. A persona is a
CPU that stays competitive with Hell but steers games into boards and lines Hell does not reach: the
player should feel "it was setting up for THIS" or "I haven't seen that combo". Every persona plays
exactly like Hell wherever its rule does not apply (forced replacements, a team without its pieces,
the lead pick unless it has a lead rule), and never plays a move it can see is dead.

## The roster

Five singles personas and four doubles personas, chosen for strength against Hell and Hard first,
then novelty and distinctness from each other. A promoted persona carries its loadout pool in its
policy (`Policy::pool`): a pool lists per mon the moves a loadout must hold, and each draft draws a
loadout from it on a stream keyed by (seed, draft) alone, so `bench --bot countdown` plays the pool
with no flags.

### Singles

| Persona | What it does | Pool | Signature lines vs Hell (% of games with the mon: persona / Hell) |
|---|---|---|---|
| Countdown | Casts delayed payoffs first: timers, stored hits, lingering fields, then lets them land. | Xmon holds Somniphobia + Old Vengeance, Nirvamma Hard Reset; others default | Xmon Somniphobia > Old Vengeance 64 / 9; Embursa Q5 > rest 38 / 1, Q5 > Honey Bribe 30 / 1; Rubikid Time Flip > Color Launch 47 / 20 |
| Ramp | Weak early, strong late: picks multi-turn plans (set-up sweeps, status primers and cash-ins, Invoke Taboo traps, fields, Chronoffense) whose rollouts lose little to Hell, with a budget shrinking to zero over 10 turns, then plays the Brawler's ordering. | none (drafted) | Inutia Chain Expansion > Hit And Dip 91 / 5, Big Bite > Chain Expansion 32 / 4; Nirvamma Chronoffense > switch 41 / 13, Chronoffense > Modal Bolt 36 / 8 |
| Remixer | Hell, but within 35 of its best row plays the move that completes the rarest familiar two-turn line (familiar moves in unfamiliar orders). | none (drafted) | Ghouliath Infernal Flame > Osteoporosis 49 / 4; Ekineki Sneak Attack > Nine Nine Nine 42 / 5; Inutia Initialize > Chain Expansion 43 / 8 |
| Brawler | Never rests while an attack is affordable; a KO that strikes first, then the biggest hit. | Sofabbi holds All In; others default | Sofabbi All In > All In 71 / 0, Snack Break > All In 43 / 0, All In > switch 42 / 0; Rubikid Color Launch > Color Launch 77 / 52 |
| Explorer | Values HP so that a mon's last hit points count most (the reply weighs mean as well as worst case) and, within 20 of its best row, plays toward the rarest next board (status and effects). | none (drafted) | boards rather than lines: Embursa Honey Bribe > Honey Bribe 45 / 22, Aurox Iron Wall > Bull Rush 46 / 26, Volthare Mega Star Blast > Round Trip 40 / 20 |

| Persona | vs Hell, train | vs Hell, held out | vs 2 Hells (train / held out) | vs Hard, train | board (train / held out) | lines | pairing (field) | caps | cost |
|---|---|---|---|---|---|---|---|---|---|
| Countdown | +3.9 [+0.5, +7.4] | -0.8 [-4.5, +2.7] | +3.1 / +1.1 | +3.9 [+1.0, +6.6] | +0.117 / +0.090 | +0.268 / +0.301 | +0.009 / +0.002 | 0 / 1 | 1.03x |
| Ramp | +3.2 [-0.2, +6.5] | -1.7 [-5.1, +1.8] | +2.5 / +0.2 | -0.2 [-3.5, +2.8] | +0.122 / +0.156 | +0.064 / +0.078 | -0.014 / -0.011 | 0 / 0 | 1.45x |
| Remixer | +0.1 [-2.7, +3.8] | -3.5 [-6.6, -0.3] | -0.6 / -1.7 | +1.1 [-1.9, +4.1] | +0.137 / +0.161 | +0.242 / +0.244 | **+0.088 / +0.080** | 1 / 1 | 1.01x |
| Brawler | -2.0 [-5.6, +1.7] | -2.7 [-6.1, +1.0] | -2.8 / -0.8 | **-5.0 [-8.7, -1.6]** | +0.336 / +0.298 | +0.354 / +0.378 | -0.105 / -0.099 | 0 / 0 | 1.10x |
| Explorer | -2.1 [-5.8, +1.2] | -3.1 [-7.1, +0.9] | -2.9 / -1.2 | +2.8 [-0.7, +6.5] | +0.313 / +0.343 | +0.239 / +0.237 | +0.025 / +0.022 | 2 / 0 | 1.20x |
| floor (Hell) | +1.5 [-2.4, +5.5] | -3.8 [-7.8, -0.1] | +0.8 / -1.9 | +0.5 [-2.8, +3.8] | -0.015 / +0.031 | -0.025 / +0.001 | +0.005 / +0.009 | 2 / 3 | 1.00x (5.13M Ir) |

The Ramp was measured last, on the final build, with `state_novelty.py --mirror` against the same
mirror and floor logs (its CIs bootstrap 1,000 times over drafts, the others' 400 times; the means
are computed the same way). Its lines novelty is a quarter of the Countdown's, but its boards are as
rare, it is the second strongest against Hell, and its plans are the one multi-turn style on the
roster.

"vs 2 Hells" pairs against the mean of the mirror and the floor (half the mirror's own noise); the
held-out mirror and floor sit 3.8 apart, so the held-out column is the noisier one. Hell on a
persona's pool alone (`bench --bot search-shipped --pool FILE --drafted-loadouts`) is +0.7 / +0.3
on Countdown's pool and -0.8 / -0.8 on All In: the pools move Hell by under a point. The Brawler is
the one singles persona significantly behind a reference (Hard, -5.0; Hell itself beats Hard 73.2%,
the Brawler 68.2%); it stays for its boards and lines, and against Hell it is within noise.

### Doubles

These tables predate two Engine fixes: replacements for knocked-out mons enter together and act by speed,
and `Temp` boosts end on switch-out. Re-measure before relying on the exact numbers.

| Persona | What it does | Pool | Signature lines and joints vs Hell (% of games with the mon(s): persona / Hell) |
|---|---|---|---|
| Maverick | Its own values (a KO worth 60, not 150; 20 per healthy benched mon), its unlocked moves, and within 10 of its best joint the move Hell plays least with that mon, plus the rarest joints Hell never offers. | over its pins: Inutia Sanctify; Volthare Round Trip + Quickstorm; Aurox Bull Rush + Big Bellow; Xmon Contagious Slumber + Somniphobia; Nirvamma Hard Reset + Equilibrium | Sofabbi All In > All In 52 / 0; Embursa Honey Bribe > rest 29 / 0; joint Sofabbi All In + Xmon Contagious Slumber 38 / 0, Aurox Big Bellow + Embursa Honey Bribe 33 / 0 |
| Countdown | The singles Countdown's ordering, per slot. | Countdown's (as singles) | Embursa Q5 > Set Ablaze 53 / 1; Rubikid Time Flip > Color Launch 46 / 0; joint Embursa Q5 + Xmon Somniphobia 45 / 0, Inutia Initialize + Nirvamma Hard Reset 37 / 0 |
| Remixer | Within 30 of Hell's best joint, a joint whose two lines pair at least 0.25 nat rarer, after adding the 4 rarest-pairing joints Hell does not offer. | Inutia Sanctify; Aurox Bull Rush + Big Bellow; Xmon Contagious Slumber + Somniphobia; Nirvamma Hard Reset + Equilibrium | Aurox Bull Rush > Big Bellow 45 / 0; Ghouliath Infernal Flame > Osteoporosis 68 / 26; joint Aurox Big Bellow + Embursa Honey Bribe 29 / 0 |
| Late Bloomer | Until turn 6 grinds (guard when hurt, status the unstatused, rest when spent, attack last), then boosts and sweeps; leads its status pieces and holds its ace back. | none (drafted) | Embursa Heat Beacon > Set Ablaze 39 / 0; Xmon Contagious Slumber > Contagious Slumber 31 / 0; joint Inutia Initialize + Xmon Contagious Slumber 39 / 0 |

| Persona | vs mirror, train (Hard / Hell) | held out (Hard / Hell) | board (train / held out) | lines | joints | pairing (lines) | caps | cost |
|---|---|---|---|---|---|---|---|---|
| Maverick | +3.2 [+0.9, +5.8] (+3.0 / +3.5) | +3.8 [+1.4, +6.1] (+4.2 / +3.5) | +0.152 / +0.147 | +1.584 / +1.519 | +0.987 / +0.938 | -0.007 / -0.004 | 1 / 1 | 1.12x / 1.19x \* |
| Countdown | +1.7 [-0.6, +4.1] (+1.1 / +2.4) | +3.2 [+0.9, +5.5] (+1.9 / +4.5) | +0.183 / +0.171 | +0.419 / +0.392 | +0.410 / +0.378 | +0.038 / +0.019 | 1 / 2 | 1.43x |
| Remixer | +1.1 [-1.0, +3.3] (-0.5 / +2.8) | +3.2 [+1.1, +5.3] (+1.4 / +5.0) | +0.129 / +0.096 | +1.278 / +1.246 | +0.676 / +0.624 | **+0.112 / +0.115** | 3 / 0 | 1.27x |
| Late Bloomer | +1.6 [-0.8, +4.0] (+0.7 / +2.5) | +1.1 [-1.4, +3.6] (+2.0 / +0.1) | +0.152 / +0.195 | +0.559 / +0.589 | +0.436 / +0.430 | +0.013 / +0.011 | 0 / 0 | 1.55x |
| *Hexer (alternate)* | -2.8 [-5.2, -0.4] (-4.8 / -0.8) | -1.4 [-3.8, +0.9] (-1.9 / -1.1) | +0.436 / +0.396 | +0.632 / +0.712 | +0.548 / +0.588 | -0.009 / -0.018 | 1 / 0 | 1.32x |
| floor (Hell) | -0.4 [-2.7, +1.9] | +2.0 [-0.5, +4.3] | -0.006 / -0.011 | +0.011 / +0.010 | +0.011 / -0.003 | -0.001 / -0.002 | 4 / 3 | 1.00x (7.35M Ir) |

\* The Maverick's 24 cost games at the default seed include one stalled to the 300-turn cap (cheap
decisions); at `--seed 4242` it is 1.19x (7.95M Ir vs Hell's 6.69M).

Hell on each pool alone costs Hell 0 to 2 points (Maverick's pool -2.3 / -1.6, Remixer's -1.2 /
-1.0, Countdown's +0.1 / +0.4): the doubles Maverick and Remixer win in spite of their pools, which
are there for their lines (with them, lines +1.58 vs +1.45 and +1.28 vs +0.94 on default loadouts).

**The fourth doubles pick: Late Bloomer over Hexer.** Novelty of each measured with each other pick
as the field (floor = the field persona replayed at `--seed-base 20000`; training seed):

| Field | floor board / lines / joints | Late Bloomer board / lines / joints | Hexer board / lines / joints |
|---|---|---|---|
| Maverick | -0.022 / +0.001 / -0.003 | +0.051 [+0.008, +0.098] / +0.124 / +0.306 | +0.325 / +0.238 / +0.413 |
| Countdown | +0.008 / -0.001 / +0.003 | +0.217 [+0.172, +0.263] / +0.454 / +0.372 | +0.520 / +0.570 / +0.548 |
| Remixer | -0.015 / -0.019 / -0.023 | +0.061 [+0.017, +0.109] / +0.197 / +0.074 | +0.360 / +0.360 / +0.257 |

The Late Bloomer is above floor on every axis under every field, so it is promoted. `hexer-doubles`
stays in `CONFIGS` as the more novel but weaker alternate (two to six times the Late Bloomer's board
distance from each pick, -2.8 / -1.4 against the mirror, -4.8 / -1.9 against Hard). It statuses
every opposing mon before damage, then cashes the status in.

## Evaluating a persona

Every number above is reproducible with `bench` and `scripts/state_novelty.py` (standard library
only). Each run is 1,000 random drafts, blind, the candidate's seat alternating, at the training
seed (`0xbeefcafe`, the default) and held out (`--seed 4242`):

    bench --bot countdown              --vs search-shipped --games 1000 --events cand.jsonl
    bench --bot search-shipped         --vs search-shipped --games 1000 --events base.jsonl
    bench --bot search-shipped         --vs search-shipped --games 1000 --seed-base 20000 --events floor.jsonl
    state_novelty.py s --mirror=base.jsonl floor.jsonl cand.jsonl                 # win, board
    state_novelty.py s --mirror=base.jsonl --axis=lines floor.jsonl cand.jsonl    # lines, pairing

- **Win** is points (draws 1/2) paired per draft against the shipped mirror on the same drafts and
  loadouts, 95% bootstrap CI over drafts. The floor is the mirror replayed on new battle rng
  (`--seed-base 20000`): its win and novelty are the noise. "vs Hard" replaces `--vs search-shipped`
  with `--vs heuristic` in the candidate and mirror runs.
- **Novelty** is surprise in nats under the mirror's own distribution, cross-fitted over draft folds
  (a game on draft d is scored against the mirror's games on the other folds), paired against the
  mirror scored the same way: `board` (state_novelty's board projection: phase, material, HP,
  hurt and afflicted mons, field, boosts, stamina), two-turn `lines` (a mon's action at its previous
  free decision and this one), and in doubles `--axis=joints` (both slots' actions together).
  `pairing` is the PMI excess of the lines: familiar parts in unfamiliar pairs, the Remixers' own
  axis. The singles "pairing (field)" column scores against the round-robin field of every pilot
  instead: `state_novelty.py s --field=FILE --base=base.jsonl --axis=lines cand.jsonl`, FILE listing
  one reference log per line (the shipped bots and personas on round-robin drafts).
- **Doubles** adds `--mode doubles`, opponents `doubles-hard,doubles-sparse-shipped` and the
  `d` mode of the script.
- **Cost** is callgrind Ir per decision over 24 games (singles against `greedy` with the
  candidate peeking, `--info cand`; doubles against `doubles-hard`), against the shipped search's on
  the same drafts: inclusive Ir of the candidate's `Bot::decide` over its decision count.
- **Pools**: a pool file (`Xmon: Somniphobia + Old Vengeance | default`, see `draft::Pool`) re-equips
  the candidate's seat with `--pool FILE`; `--drafted-loadouts` turns every pilot's own loadouts off.

## How they work

### The band (`persona.rs`)

Every persona wraps the PEEKING shipped Hell search. On a free decision it runs the search once
through `search::decide_styled`, which hands the policy a `RootValues`: every root row after the
shipped vetoes, its guidance value, the beam's full-depth values, the shipped pick, and
`deepen(i, floor)` for any other row's full-depth value on demand. `band_pick(rv, forbid, pref,
delta, cat)`:

1. Drop forbidden rows. If Hell's pick is forbidden, the best of up to 2 allowed rows within `cat`
   of Hell's value becomes the reference; if none is, the forbidden rows come back for this turn.
2. Walk the allowed rows in preference order (ties by guidance value): the first row more preferred
   than the reference whose full-depth value is within `delta` of it is played (at most 3 extra
   deepens).

A pick costs at most `delta` against Hell's value, or `cat + delta` when Hell's pick is forbidden.
Preference is an ordering, not a score blend, so the search cannot absorb it; `delta = 0` plays
Hell. Rows are read once per decision by `persona::row_bases` (lane / switch / rest, move name,
damage estimate against the mon that will be in front, KO, and for a KO whether it acts first
against the revealed move, asked of the Engine's scheduler via `turn_order::singles_first`).

**The idle skip.** A band asks the search for a wider guidance pass (rows exact within `delta` of
the best), most of a persona's extra cost. An ordering first decides, over every action the active
could submit, whether its rule can move the pick (`archetypes::can_apply`); on turns it cannot, it
plays the plain search, which is the same pick for less work. The Remixer skips the same way when no
line can pair `gain` apart.

### Orderings (`archetypes.rs`)

A rule over the row read and its move roles (`plans::ROLES`): outside the rule every row ties, so the
band keeps Hell's pick. Brawler band 10 / 120, Countdown and Hexer 40 / 120 (`delta / cat`, eval
units). In doubles (`DoublesArchBot`) each slot gets its own facts (its mon, the opposing active in
its lane in front) and stint; a joint is forbidden when a slot's move is, and joints are ordered by
their slots' preferences, best slot first.

### The Ramp (`plans.rs`)

A plan (`PlanDef`, the `PLANS` table) is data plus small predicates over a `Board`: `support` (the
team can run it), `enable` (instances bound to pieces), `step` (this turn's preferred / forbidden
actions), `pick` / `check` / `observe` (did the main piece fire, did it pay off), `horizon`,
`cooldown`, `reach` and `flavour` (selection order). Plans bind roles, not mons, so any team member
that fills a role enrolls.

- **Selection** runs at plan boundaries only: each enabled instance (up to 3) is rolled out 4 turns
  on one fresh salt, the persona at depth 2 with the plan forced, against a blind `heuristic`, next
  to a plain-Hell rollout (`game::rollout`). An instance qualifies if it reaches its payoff and gives
  up at most the budget (200, shrinking to 0 over the first 10 turns); the best by (flavour, gain)
  starts. Selection never sees the reveal.
- **Does the payoff land?** While a plan runs, one forked turn per damaging and cash-in lane against
  the revealed move (`probe_lands`): immunities, Blessed, a cured prime and the charger falling first
  all read as "does not land", and no step prefers such a payoff.
- Steps go through the band (200 / 120). A step whose preference is not taken twice in a row aborts
  the plan. With no plan running past turn 10 the Ramp plays the Brawler's ordering without its
  no-rest rule (`Arch::BrawlerOrder`); before that, the plain search.

### Value personas (`values.rs`)

They change the decision core instead of banding a rule over the shipped pick:

- **Explorer.** Its own value system (`evaluator::ValueSpec`: HP worth Σ 100·(4√h − 1.5h) per mon, so
  a mon's last hit points are worth far more than its first; no saturating stamina lane; the
  opponent's first interior reply weighed 0.4 worst + 0.6 mean in the deepened rows, a bounded risk
  node that is exact above its floor) and a rare-state band: each row within 20 of its own search's
  best is simulated one turn on a fork against the revealed move and scored by `texture::rarity` (the
  field's frozen -ln p of its status and effects views); it plays the rarest, ties by the move's
  shipped share. Drafted loadouts (pins cost it about 6 points held out).
- **Remixer** (singles and doubles). The shipped search whole plus a pair-rarity band (`PairBand`):
  within the band of the search's best row, the row that completes the rarest familiar pair under the
  frozen category table (`pairing.rs`: Physical / Special / Self / Other / rest / switch, from
  `state_novelty.py --pair-tables`), if it beats the shipped pick's by at least the gain. Singles band
  35, gain 0.1 nat, moves only; doubles band 30, gain 0.25 summed over both slots' lines, after adding
  the 4 highest-gain joints the candidate generator does not offer.
- **Maverick (doubles).** Its own doubles value system (`DoublesSpec`), its unlocked loadouts (each
  move past the default four replaces the default move the shipped doubles search plays least,
  `Policy::loadout`) under its pool, and the rare joint (band 10: the joint whose moves the shipped
  search plays least, after adding the rarest joints it does not offer).

### The Late Bloomer (`late_bloomer.rs`)

A joint rule over the doubles root: until turn 6 each slot prefers guarding when hurt, statusing an
unstatused target, resting when spent, attacking last; from turn 6 a boost while unboosted, then KOs
and damage. A joint's preference is its better slot's. Its preferred joints the candidate generator
does not offer are added (at most 4), valued against every reply.

### Doubles root, added rows, stall guard

`doubles::sparse_styled` hands a doubles persona the search's own root (`JointValues`): the candidate
joints, their d1 guidance values, the deepened beam, the shipped pick, `deepen` and `add_row`. The
root is exactly the shipped search's work; rows the guidance pass abandoned come back as upper bounds
and `deepen` forks their missing cells on demand. `doubles::slot_options` lists every legal
submission of a slot (lanes aimed by their `TargetSpec`, team-index payloads, every bench switch,
rest); an ordering adds its most preferred slot moves no candidate plays (at most 4 rows, valued up
front against their 4 most threatening replies, `persona::EXTRA_ROW_REPLIES`). Every doubles persona
carries a joint loop breaker (`persona::StallGuard`): a position that recurs 3 times in 12 decisions
vetoes every joint played there in the window.

### Leads (`solo_lead.rs`, `duo_lead.rs`)

Singles: a lead rule scores the own mons (Brawler: best damage share against the revealed lead;
Countdown: a delayed-damage mon; Ramp: any plan's opening piece) and the lead pick goes through the
band (40 / 120) over the search's lead rows. Doubles: a rule ranks own pairs (Countdown: delayed
payoffs; Late Bloomer: attrition pieces up front, the ace held back; Hexer: status spreaders) and
plays its most preferred pair within 3 of the shipped lead search's best maximin value. A team without
the rule's pieces leads as the search does.

### No dead moves (`fizzle.rs`)

A move is dead when playing it changes nothing compared with resting, the opponent's action held
fixed: the two forked turns end identical (`audit::signature`: actives, KOs, every mon's deltas and
skip flag, every effect and its data, the battlefield, globalKV) except for the mover's own stamina
and its own bookkeeping (`audit::Own`: Snack Break at full HP only bumps its counter). A rest is
live below the stamina cap; at the cap it is compared with no submission at all. A switch is never
dead. Salt pairs come from the turn id, the first reply compared on 6 of them; blind, the opponent's
action is rest and then each of its moves (doubles: rest, then the 2 most threatening staying
joints). `band_pick` forbids a dead pick and picks again (margin `FIZZLE_CAT` = 120); `settle`
replaces a dead final pick with the best live row, else a row whose only dead part is a rest, else
rests the dead slots. The checks are 1-2.4% of a decision. Against Xmon the at-cap rest comparison
makes the Engine revert (Old Vengeance reads the submitted lane, index 4); the fork is caught and the
rest reads live, but the panic message still prints on stderr.

### Fork budgets

In munch a fork costs about 100 µs (the TypeScript runtime on a fast machine, several times that on
a slow phone) and a decision that runs past 2 s falls back to a much weaker bot, so the tail of a
decision's forks matters. A persona's own work past its root (the search valuing the root rows) runs
under a per-decision budget counted on `Sim::forks` (monotonic, never restored) from the start of
the decision (`game::ask`, `Sim::begin_decision`; a rollout's decisions nest and keep their own).
Work asked for past it is refused (no fork), work under way finishes, and an exhausted decision
plays the fallback: the shipped pick, unless a dead check already found it dead and a row already
found live and deepened exactly is within `FIZZLE_CAT` of it. A decision whose work fits plays
exactly as before; the shipped bots do no work under a budget.

- **Singles** (`search::EXTRA_FORKS` = 800): the Ramp's selection rollouts and landing probes
  before its root, then `RootValues::deepen`, the dead checks and the Explorer's next-board forks.
  No rollout starts past it (selection keeps the best instance already rolled out) and what the
  decision spent before its root counts against the rest.
- **Doubles** (`doubles::EXTRA_FORKS` = 400): `JointValues::deepen`, `add_row` and the dead checks.

Forks per decision of the uncapped personas, 300 drafts against the shipped search (singles: blind,
and peeking as munch ships them; doubles: blind, against Hard and the shipped search), with the
singles budget's effect (shadow: each decision also decided capped on a restored fork key):

| Singles | blind mean / p99 / max | root max | own work p99 / max | binds (800) | after max | picks changed (800 / 400 / 250) | peeking mean / p99 / max | peeking after max |
|---|---|---|---|---|---|---|---|---|
| search-shipped | 494 / 1,071 / 1,356 | | | | | | 153 / 501 / 718 | |
| Countdown | 534 / 1,368 / 1,752 | 1,622 | 378 / 1,066 | 0.15% | 1,741 | 0.15 / 0.64 / 1.27% | 162 / 574 / 784 | 784 |
| Ramp | 638 / 1,980 / 3,187 | 1,843 | 644 / 1,512 | 0.37% | 2,720 | 0.41 / 5.24 / 8.86% | 212 / 822 / 1,417 | 1,351 |
| Remixer | 559 / 1,358 / 1,927 | 1,719 | 455 / 1,010 | 0.05% | 1,909 | 0.06 / 0.32 / 1.03% | 162 / 509 / 717 | 717 |
| Brawler | 580 / 1,393 / 2,292 | 1,538 | 428 / 1,110 | 0.08% | 2,254 | 0.09 / 1.56 / 4.76% | 171 / 553 / 736 | 736 |
| Explorer | 873 / 2,113 / 4,429 | 2,133 | 498 / 2,792 | 0.38% | 2,742 | 0.40 / 6.81 / 11.25% | 190 / 657 / 926 | 926 |

At 800, paired over 1,000 drafts against the uncapped persona (training / held out): win Countdown
+0.1 / -0.1, Ramp +0.2 / +0.6, Remixer +0.3 / +0.1, Brawler +0.5 / -0.3, Explorer -0.1 / -0.1 (every
CI inside [-1.0, +1.5]), board and lines novelty within 0.007 of the uncapped persona's. At 400 strength
held (-1.6 to +0.8) but the board novelty fell by 0.03-0.10 (Explorer +0.313 / +0.343 to +0.217 /
+0.271, Ramp +0.122 / +0.156 to +0.094 / +0.086), so 800 was kept. Peeking, as munch plays them, every
singles persona's worst decision is within about 1,400 forks (the Ramp's; the others under 930,
search-shipped 718). Blind the tail is the root itself (a persona's root reads more rows exactly than
the shipped search's, and the Explorer's leaf has a risk node), which a budget on own work cannot
cut; a narrower root would change the persona.

Doubles: the 400 budget binds on 0.4-1.1% of decisions and changes 0.3-1.0% of picks; it caps own
work near 490 (from up to 2,700) and moves no persona's strength or novelty beyond noise (worst: the
Maverick's lines -0.024 / -0.018 of +1.58). At 200 the novelty losses were significant (the Late
Bloomer lost a tenth of its lines and joints); 300 changes 0.1-0.7% of picks (the Remixer 2.2%) and
leaves the whole-decision maxima where the root puts them. Whole doubles decisions (300 drafts):
doubles-sparse-shipped 172 / 537 / 1,062, the personas 206-245 / 642-769 / 1,048-1,164.

Projected munch worst case at 100 µs a fork (before / after): singles peeking Countdown 78 ms, Ramp
142 / 135 ms, Remixer 72 ms, Brawler 74 ms, Explorer 93 ms (search-shipped 72 ms); singles blind
Ramp 319 / 272 ms, Explorer 443 / 274 ms, the others 175-229 ms; doubles 105-116 ms (the shipped
search 106 ms).

## Removed personas

The research round also built Sweeper, Hexer (singles), Fortress, Field Lord, Trickster,
Stormcaller, Clockwork, Pivot, Pacer, Anchor, Converter, Wildcard and the singles Maverick, and in
doubles Brawler-, Sweeper-, Fortress- and Field Lord-doubles, Explorer-doubles, Splitter, Bodyguard,
Rotation, Tempo, Opener and Stacker. They were removed for falling below the bar on strength or
novelty on random drafts, or for being subsumed by a promoted persona's boards (Maverick by the
Explorer, Converter by the Brawler, Field Lord by the Countdown, Field Lord- and Fortress-doubles by
the Countdown and the Hexer). Git history has them and their measurements.

## Porting to munch

munch registers persona CPUs next to `maximin` (Hell) in `src/app/services/cpu/registry.ts`. A
persona ports as another key:

1. `MaximinSearchCpu` exposes the `RootValues` seam (root rows, guidance, beam values, shipped pick,
   `deepen`); with no policy it picks exactly what it picks today. The doubles sparse search exposes
   `JointValues` the same way.
2. `band_pick`, `settle`, the row read, the orderings and the lead rules port as pure functions over
   that seam.
3. The Ramp keeps per-battle state (running plan, cooldowns, habit log, status sources) in the
   caller-owned `StrategyState`; selection needs a fork, the `HardCpu` heuristic as the blind player
   model and a depth-2 search; `probe_lands` is one forked turn per damaging lane.
4. The fork budgets ("Fork budgets": singles `search::EXTRA_FORKS` = 800, doubles
   `doubles::EXTRA_FORKS` = 400) must be mirrored exactly: the same count (every fork of the
   decision but its root's, the dead checks' and a rollout's decisions' included), the same points
   where work is refused (singles: before a selection rollout, a deepen that would fork, an
   unchecked dead check, a next-board fork; doubles: before a deepen that would fork, an added row,
   an unchecked dead check, a rest substitution) and the same fallback. A time budget would make the
   pick depend on the machine.
5. Persona logic over the root uses plain numbers or typed arrays (`Float64Array` for guidance cells
   and deepened values, `Uint8Array` for verdicts), not BigInt; only the engine's own words need
   BigInt.
6. Read each position once (`MonSnap` / `Side` snapshots, as `view.rs` does), not an engine getter
   per row: a getter costs about 5-20 µs in TypeScript against a few ns here, and a band reads dozens
   of rows.
7. Personas run inside the existing CPU Web Worker, under the same 2 s decision limit and fallback as
   `maximin`.
