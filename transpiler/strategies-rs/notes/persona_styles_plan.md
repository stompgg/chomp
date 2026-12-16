# Persona play styles for the Hard rotation (draft for review)

## Goal
Hard rotates among CPUs with distinct play styles a player can notice within a few turns. We trade a few points of win rate for novelty. Hell stays the strongest CPU.

## Why the current personas failed
- **Style was a nudge on the search's scores** (weight overlays plus a small root bias). The depth-3 search absorbs those, so every persona played like blind Hell. The blind-spot dial (l1–l3) didn't change strength, and play metrics were nearly identical to the shipped search.
- **They searched blind**, at about 4× Hell's cost per decision.

## Core mechanism: a tolerance band over Hell's search
For each decision:
1. **Run the peeking Hell search** (cheap: about 0.4 ms in Rust, about 25 ms in TS) to get a value for every root action.
2. **Apply hard rules.** An action the style forbids is removed. The exception: if every allowed action is worse than the best action by more than a catastrophe margin `C`, ignore the rule (for example, don't stay in to die without reason).
3. **Pick by the style's preference.** Of the actions within `δ` of the best value, choose the style's most-preferred one, with ties broken by value.

`δ` is the knob that trades win rate for character: `δ = 0` is Hell, and larger `δ` gives more style. It's set once per archetype so the strength cost lands in the chosen band.

Preference is an explicit ordering, not a score blend, so the search can't wash it out.

Each persona keeps per-battle state (stint memory, "which mon is my ace", consecutive-switch counter) in `StrategyState`, the same pattern munch's stall breaker uses.

## Candidate archetypes (critiqued on paper)
Each has the tell a player should notice, the rules, and the risks.

**1. Sweeper.** Tell: boosts on every fresh entry, then attacks and refuses to leave while boosted.
- Rules:
  - On entry with an unused setup move, prefer the setup move.
  - While boosted, forbid voluntary switches.
  - Prefer the highest-damage attack.
- Risk: setting up into a one-turn KO. `C` covers the catastrophic case, and the rest is the intended exploitable tell.
- Needs setup moves on the team; 14 Self moves exist, not every mon has one.

**2. Pivot.** Tell: switches often, into resistances, and brings mons back repeatedly.
- Rules:
  - Prefer switching to the bench mon with the best matchup whenever the current matchup is bad.
  - Prefer self-mon (switch) moves.
- Risk: switch loops against a passive player, so cap consecutive switches at 2.
- Risk: switching costs tempo, so the strength cost may be the largest here. Needs measuring.

**3. Wall.** Tell: status first, rests to bank stamina, wins slowly by chip damage.
- Rules:
  - Prefer status and defensive moves when the target is unstatused.
  - Prefer resting at low stamina.
  - Avoid risky trades.
- Risk: draws and turn caps. It needs a closing rule: attack when it can KO or once the opponent is statused and low.
- Gate: draw rate.
- munch's existing `stall` CPU is a seed.

**4. Hexer.** Tell: statuses every opposing mon it sees before committing to damage, then turns aggressive.
- Rules: if the opposing active is unstatused and a status move is affordable, prefer it; otherwise prefer damage.
- Risk: overlap with Wall. It's distinguished by being aggressive once status is applied, and by never resting or banking stamina.

**5. Brawler.** Tell: never rests or switches voluntarily, always swings its biggest affordable move, and finishes with priority moves.
- Rules:
  - Forbid rest while any attack is affordable.
  - Forbid voluntary switches.
  - Prefer max damage, and prefer priority moves when they KO.
- Risk: stamina starvation causes forced rests. That's a recognizable trait and also its weakness.

**6. Ace.** Tell: protects one star mon, pulls it out at low HP, and brings it back to close.
- Rules:
  - Pick the ace at battle start (best average matchup into the opponent's team).
  - Switch the ace out below about 40% HP if a safe switch exists.
  - Prefer bringing the ace in once the opponent is weakened.
- Risk: the "safe switch" judgment. This is the most complex archetype.

**Dropped: Gambler** (prefers high-variance moves). Only 3 moves have accuracy under 100 (Infernal Flame, Mega Star Blast, Vital Siphon), so there's too little to work with.

## Round 2 direction (Owen)
- **Dropped:** Opener; Pivot (subsumed by the existing switch rules).
- **Focus:** multi-turn plans that pay off, and steering the game into interesting board states for the player.

### Plans: commit to a multi-turn combo the team supports
A plan has five parts:
- **Enabler:** what must be on the team, and the current state that allows the plan.
- **Steps:** preferences applied through the tolerance band, which may include switches to bench mons.
- **Payoff:** the condition the plan works toward.
- **Abort conditions:** infeasible, a step blocked, or the value lost exceeds `C`.
- **Horizon:** how many turns the plan has to pay off.

How plans are valued and run:
- **Valuation:** at plan start only, with rollouts that follow the plan policy against a modelled player over H turns, compared with plain Hell. The cost is spread over the plan's turns.
- **Distinctness:** comes from horizon and commitment. The depth-3 search already finds 2-turn combos, so it doesn't find long setups (Q5, relays, traps) and won't commit when a combo is slightly suboptimal.
- **Plan library:** hand-authored, one entry per combo in the roster, with new mons adding entries.
- **Auto-pick:** chooses the plan family the team supports.

Plan families from the current roster:
- **Prime then cash in:** Chill Out → Deep Freeze; any status → Grave Affliction; burned Embursa → Heat Beacon spreads burn; Contagious Slumber with Dreamcatcher.
- **Delayed bomb:** Q5, then 5 turns of play that keep a good target in (defensive play, Pistol Squat forced switches).
- **Field play:** Summon Storm → Cloud Strike; Dual Shock Overclock → Mega Star Blast at full accuracy; Chain Expansion plus forced switches (Pistol Squat) for switch-in damage.
- **Relay:** Initialize boost passed to the next mon; Round Trip pivots; early mons clear threats or prime, then the win condition comes in late.
- **Charge-up:** Chronoffense two-step; Nine Nine Nine into big hits; Iblivion's Baselight stacks into Unbounded Strike; Rise From The Grave (sacrifice, then return).
- **Trap:** read the player's habits from their move history (not from peek), then set the matching trap. Invoke Taboo for a spammed move, Somniphobia or Hard Reset for frequent resting, Rock Pull for frequent switching.

### Steering toward interesting board states
- **Director:** among actions within `δ`, prefer states where the player's next decision is interesting. That means the player's top replies are close in value (a real choice, read from the maximin grid the search already builds), with no dead turns and a live HP race.
  - Risk: it reads as rubber-banding if obvious. `δ` bounds it.
- **Telegraphing:** a plan's setup step is a visible tell ("it froze me, Deep Freeze is coming") that gives the player a counterplay window. Plans are interesting partly because they can be countered.

## Gates (Rust arena first, then port)
- **Distinctness:** humanlab action profile (attack / setup / status / rest / switch rates, stint length).
  - Each archetype's tell rate is at least 2× Hell's.
  - Each pair of archetypes differs clearly on at least one rate.
- **Strength:** inside the chosen band (open question 1). Seat-swapped, 500 drafts.
- **Draw rate:** no more than Hell's +2 points.
- **Cost:** about Hell's peek cost per decision. This holds because it reuses one peek search, with no blind full grid.

## Port to munch
- The tolerance-band layer goes in `maximin-search-cpu.ts`: return root values instead of just the argmax.
- Each archetype is a small policy over the root values plus `StrategyState`, about 50–100 lines each.
- Register them in `HARD_POOL`.
- The Hell-side ports (dominance veto, root targets) are a prerequisite, already estimated at about 130 lines.

## Decisions (Owen, 2026-12-15)
- **Strength band:** a few points below Hell. The current Hard members move down or drop out.
- **Prototype first:** Sweeper and Brawler. Brainstorm more archetypes in parallel.
- **Team pairing:** each battle auto-picks a style the CPU team's moves support.

## Open questions for Owen (resolved above)
1. **Strength band for Hard.**
   - (a) A few points below Hell. Hard becomes nearly Hell-strength with style; current Hard members drop out or move down.
   - (b) Around the current Hard pool (`heuristic` / `greedy-risk` / `planner`). This needs a larger `δ` or an extra weakening knob.
2. **Which archetypes to prototype first.** I'd recommend Sweeper, Brawler, Hexer and Wall: they're simplest and most visibly distinct. Pivot and Ace come second.
3. **Team pairing.** The persona could be chosen per battle to fit the CPU team's moves (a Sweeper needs setup moves), or teams could be authored per persona.

## Plan sketches (round 3: all families, per team)

### Shared machinery (built once)
- **Plan record:** `{family, owner mon(s), enabler(state) -> bool, steps: [StepRule], payoff(state) -> bool, abort(state) -> bool, horizon H, cooldown}`.
  - A `StepRule` is a preference over root actions, e.g. "prefer move X", "prefer switching to mon M", "forbid rest", "keep the current active in".
  - Steps are applied through the tolerance band (`δ`, catastrophe margin `C`), so a plan can never pick a move more than `δ` worse than Hell's best, or `C` when the plan forbids moves.
- **Selection:** at a plan boundary (no plan, plan finished, plan aborted, or a forced switch), list the enabled plans for the team.
  - Value each one by rolling out the plan policy for H turns against the player model, using a few salts, compared with Hell.
  - Pick the best plan whose gain is above zero, or one within `ε` of Hell when the persona wants flavour.
  - Cost happens only at boundaries, every 3–6 turns.
- **Player model for rollouts:** blind Hell (or `heuristic` when cheaper). Rollouts must not use the peeked move beyond the current turn.
- **Habit tracker** (Trap family; available to all): per battle, count the player's move indices, rests and switches, and record their last move. It reads history only, never peek.
- **Telemetry for humanlab:**
  - plans started, completed, aborted (with cause) and paid off, per family;
  - average plan length;
  - how much win value the plan gave up against Hell.
- **Auto-pick:** a persona is a weighted set of families. For a given team, the enabled families decide which persona is used; it falls back to plain Hell when nothing is enabled.

### Coverage on the three CPU teams (`script/cpu-teams.json`)
| Team | Families it supports |
|---|---|
| Mulong, Nirvamma, Ekineki, Inutia | Field (Storm → Cloud Strike; Chain Expansion), Relay (Initialize hand-off), Charge (Chronoffense; Nine Nine Nine), Trap (Hard Reset) |
| Ghouliath, Sofabbi, Volthare, Aurox | Prime (status → Grave Affliction), Field (Dual Shock Overclock → Mega Star Blast), Charge (Rise From The Grave), Relay (Round Trip) |
| Malalien, Pengym, Xmon, Glob | Prime (Chill Out → Deep Freeze), Trap (Invoke Taboo; Somniphobia), Prime (Contagious Slumber with Dreamcatcher) |

Embursa, Iblivion and Gorillax aren't on a CPU team, but daily and gauntlet teams can include them (Q5, Baselight, Rock Pull).

### 1. Prime, then cash in
- **Instances:**
  - **Frostbite into Deep Freeze (Pengym):** Chill Out, then Deep Freeze (consumes Frostbite for double damage). Payoff: Deep Freeze lands on a frostbitten target.
  - **Status into Grave Affliction (Ghouliath):** any status from a teammate or Infernal Flame, then switch Ghouliath in and use Grave Affliction (both mons lose half current HP).
    - Best when Ghouliath is lower than the target, or when Rise From The Grave makes Ghouliath's own HP cheap.
  - **Burn spread (Embursa):** Tinderclaws self-burn (or a rest), then Heat Beacon spreads burn plus +1 priority.
  - **Sleep lock (Xmon):** Contagious Slumber, then Dreamcatcher heals Xmon on each stamina gain while the opponent sleeps. It plays into Somniphobia (family 6).
- **Steps:**
  1. Apply the prime: prefer the priming move, or switch to the primer.
  2. Hold: keep the primed target in, using forced-switch moves to drag it back.
  3. Switch to the cashing mon if needed.
  4. Cash in.
- **Abort:** the prime is cleansed (Gilded Recovery, Post-Workout heal on swap), or the target is KO'd before the cash-in. The plan restarts on the new target only if it's still cheap.
- **Horizon:** 2–4 turns.
- **Tell and counterplay:** the status icon is the warning. The player can switch the target out (Pengym's Post-Workout punishes this for some mons) or cleanse it.
- **Paper risk:** the depth-3 search already finds the 2-turn Pengym line. Distinctness comes from cross-mon versions (a primer on one mon, the cash-in on another) and from holding the target in.
  - Check: the cross-mon share of payoffs should be at least 40%.

### 2. Delayed bomb
- **Instance:** Embursa's Q5. 150 damage at the start of the 5th round after casting, aimed at a slot, using the caster's stats, one per side.
- **Steps:**
  1. Cast Q5 when the predicted occupant at detonation is worth hitting.
  2. For 4 turns, play to keep a good target in that slot: prefer moves that don't force the player out, avoid KOing the current occupant early if a worse target would replace it, and stall with defensive or status play.
  3. Pistol Squat, if available, can force a fragile bench mon into the slot.
- **Abort:** none once cast (it's committed). The steering preferences turn off if the predicted target becomes a mon that resists.
- **Horizon:** 5 turns, the longest plan, and the one the depth-3 search can't see at all.
- **Tell:** the Q5 countdown is visible on the field. The player can time a switch to put a resistant mon or a blessed mon (Sanctify, Chosen One) in the slot.
- **Paper risk:** the stalling in steps 2–3 can cost tempo.
  - Check: the bomb's payoff rate (hits a non-resisting target for 100+) should be at least 50%.

### 3. Field play
- **Instances:**
  - **Storm (Mulong):** Summon Storm (5 turns of damage to all actives), then Cloud Strike at its storm power and frostbite chance.
    - King's Leisure halves Mulong's damage for its first 3 turns, so cast the Storm during those turns and strike afterwards.
  - **Overclock (Volthare):** Dual Shock (self-Zap, Overclocks the team), then Mega Star Blast at +2 priority and 100% accuracy (it clears the Overclock).
  - **Chain Expansion (Inutia):** set the field (4 charges: enemy switch-ins take Faith-weighted damage, friendly switch-ins heal 1/8), then force enemy switches.
    - Ways to force switches: Pistol Squat on teams that have it; pressure through type threat.
    - Also pivot its own team to collect the heals.
- **Steps:** set the field while the setter is safe, play to the field's window, cash in before it expires.
- **Abort:** the field gets cleared, or the setter must leave before the cash-in.
- **Horizon:** 3–5 turns.
- **Tell:** the field overlay itself, plus Overclock and charge counters.
- **Paper risk:** Storm also hurts the CPU's own active.
  - Check: Storm turns should net positive HP difference.

### 4. Relay (team-level plan across switches)
- **Instances:**
  - **Initialize hand-off (Inutia):** Initialize's ATK/SpATK boost transfers to the next incoming mon. Initialize, then switch to the team's best attacker into a favourable matchup.
  - **Round Trip pivot (Volthare):** use the free switch to bring in a matchup counter, chaining with Preemptive Shock chip on re-entry.
  - **Win condition preserved:** early mons prime or chip the threats to the designated finisher (Ace logic), then the finisher comes in late.
- **Steps:**
  1. Set up on the relayer.
  2. Switch to the receiver.
  3. The receiver attacks; forbid switching it out while it's boosted (Sweeper rule).
- **Abort:** the receiver is threatened with a one-turn KO on entry.
- **Horizon:** 2–4 turns.
- **Tell:** a boosted mon arriving from a switch.
- **Paper risk:** a voluntary switch is a free hit for the player, so it costs tempo.
  - Check: the receiver's damage over its stint, with vs without the plan.

### 5. Charge-up
- **Instances:**
  - **Chronoffense (Nirvamma):** first use gives +25% SpDef and anchors the turn; the second use deals damage scaled by turns elapsed. The plan delays the second use to a turn when its damage is high and the target is worth it.
  - **Nine Nine Nine (Ekineki):** 90% crit next turn. Use it on a turn the player is likely to stay in, then the biggest hit. Sneak Attack can snipe a damaged bench mon.
  - **Baselight (Iblivion):** bank stacks by taking hits (it trades favourably while stacking), then Unbounded Strike or Loop. Renormalize resets to 3 stacks.
  - **Rise From The Grave (Ghouliath):** deliberately trade Ghouliath early (it revives with 1 HP after 3 turns), using the revived turns for Grave Affliction or chip damage.
- **Steps:** charge, protect the charge (don't switch the charged mon out), release at the best window.
- **Abort:** the charged mon is forced out, or the charge would expire unused.
- **Horizon:** 2–5 turns.
- **Tell:** stacks, counters and the crit-glint state.
- **Paper risk:** Rise From The Grave sacrifice is counterintuitive and must be gated by rollout value.

### 6. Trap (reads the player's habits)
- **Instances:**

  | Trap | Mon | Triggered by | Effect |
  |---|---|---|---|
  | Invoke Taboo | Xmon | The player repeats one move (it's 50%+ of their recent moves) | Taboos the player's last move; reusing it before switching causes sleep |
  | Somniphobia | Xmon | The player rests often or relies on stamina gain | Opposing mons that gain stamina take damage per stack for 4 rounds |
  | Hard Reset | Nirvamma | The player rests often | The opponent's next rest backfires |
  | Rock Pull | Gorillax | The player switches often | Heavy damage on a switching target, self-damage otherwise |

- **Steps:**
  1. Observe: the habit tracker must see the habit at least N times.
  2. Set the trap.
  3. Keep pressure that makes the habit tempting: e.g. drain stamina so resting is attractive under Somniphobia, or threaten so switching is attractive for Rock Pull.
- **Abort:** the habit stops, measured as the habit rate falling after the trap.
- **Horizon:** 2–4 turns.
- **Tell:** the trap icon. A player who adapts beats it; one who doesn't learns the lesson.
- **Fairness:** the trap decision uses habit history only, never peek. Otherwise Rock Pull just becomes "I saw you switch".
  - Rock Pull's priority already arms off a committed switch in the engine. The persona must choose it from history, before any peek effect.
- **Paper risk:** habit thresholds tuned against a bot player model may not match humans. Measure against heuristic and greedy, which have strong habits (`greedy` rests 36%).

### 7. Director (tie-breaker layer, on top of any persona)
- Among actions within `δ_dir` (smaller than the plan `δ`), prefer the resulting state with the highest player decision interest.
- **Interest score**, from the maximin grid the search already builds:
  - **closeness:** a small gap between the player's top-2 replies;
  - **breadth:** the number of replies within a margin of the player's best;
  - **liveness:** both sides have a live path to a KO.
- Penalise states where one player reply clearly dominates, or a dead turn (both sides rest).
- **Paper risk:** rubber-banding perception, so it never trades material for interest beyond `δ_dir`.
  - Check: the player's reply-value spread is lower (better), while win rate against the panel stays within 1 point of the persona without the Director.

### Order of work
1. Shared machinery, plus Prime (simplest, clearest payoff) and Trap (most novel; exercises the habit tracker).
   - These build on the Sweeper/Brawler tolerance band once that lands.
2. Field and Charge-up (mon-specific, mostly the same template).
3. Relay and Delayed bomb (cross-switch and long-horizon; hardest to value).
4. Director last, as a layer.

### Gates per family
- **Payoff rate** (plan reaches its payoff): at least 50% of started plans.
- **Strength:** the persona is within a few points of Hell (the agreed band), measured per team.
- **Distinctness:** the family's tell action rate is at least 2× Hell's on the same team.
- **Draws:** no more than Hell's +2 points.

### Custom teams, one per plan persona (Owen: new custom teams are allowed)
- Each persona ships with a team built so its plans fire often.
- The three existing CPU teams keep their auto-picked mix.
- Loadouts are named where a mon has 5 moves.

| Persona | Team (loadout notes) | Why it fits |
|---|---|---|
| **Prime: Alchemist** | Pengym (Chill Out, Deep Freeze, Pistol Squat, Deadlift); Ghouliath (with Grave Affliction and Infernal Flame); Aurox (Volatile Punch, Gilded Recovery, Iron Wall, Bull Rush); Malalien (with Infinite Love and Negative Thoughts) | Every mon primes a status (Frostbite, Burn, Sleep, Panic). There are two cash-ins: Deep Freeze, and Grave Affliction off any status. Pistol Squat drags primed targets back. Gilded Recovery cleanses the CPU's own side. |
| **Bomb: Countdown** | Embursa (Q5, Heat Beacon, Set Ablaze, Honey Bribe); Pengym (Pistol Squat for slot control); Inutia (with Sanctify, to bless its own mon in the bombed slot's line); Aurox (Iron Wall, to stall the countdown) | Q5 plus four turns of slot steering: force a fragile bench mon in, and stall safely while the timer runs. |
| **Field: Stormcaller** | Mulong (Summon Storm, Cloud Strike, Thunderclap, Grand Respite); Volthare (Dual Shock, Mega Star Blast, Electrocute, Round Trip); Inutia (Chain Expansion, Initialize, Hit And Dip, Big Bite); Pengym (Pistol Squat into Chain Expansion) | Three field engines (Storm, Overclock, Chain Expansion), plus forced switches that cash Chain Expansion. Round Trip and Hit And Dip pivot to collect friendly Chain Expansion heals. |
| **Relay: Baton** | Inutia (Initialize, Hit And Dip, Chain Expansion, Big Bite); Volthare (Round Trip, ...); Glob (Get Slippery, Holy Molt; Chosen One starts it Blessed, a safe receiver); Aurox (Up Only, finisher) | Initialize's boost hands off to a Blessed or snowballing receiver. Two free pivots (Round Trip, Hit And Dip) make the relay cheap. |
| **Charge: Clockwork** | Nirvamma (Chronoffense, Modal Bolt, Hard Reset, Scary Numbers); Ekineki (Nine Nine Nine, Sneak Attack, Overflow, Bubble Bop); Iblivion (Baselight: Unbounded Strike, Loop, Brightback, Renormalize); Ghouliath (Rise From The Grave sacrifice line) | Four timing engines: elapsed-turn damage, a crit window, banked stacks and a revive. The persona plays a "wind up, then release" rhythm. |
| **Trap: Trickster** | Xmon (Invoke Taboo, Somniphobia, Contagious Slumber, Vital Siphon); Nirvamma (Hard Reset, ...); Gorillax (Rock Pull, ...); Malalien (with Foul Language or Infinite Love) | A trap for each habit: spamming a move (Taboo), resting (Somniphobia, Hard Reset), switching (Rock Pull). Malalien adds sleep and panic pressure that makes resting tempting. |

**Team caveats:**
- **Gates:** each custom team must be checked by the same gates when piloted by plain Hell. If a team is too strong or weak on its own, the persona result isn't meaningful. Compare Hell-on-team with persona-on-team.
- **Loadout support: confirmed.** `CPU.startCustomBattle` passes `moveSelections` (a per-mon loadout bitmap) to `GachaTeamRegistry._setOpponentTeam`, which applies no unlock or ownership checks. CPU teams can pin any 4 of a mon's moves, level-6 unlocks included.
- **Arena support:** the arena needs a way to seat a fixed team against drafted player teams. evalab/humanlab currently draft both sides.

## Decisions after step 1 (Owen, 2026-12-15)
- **Trap payoff gate lowered to 35–40%.** A visible trap the player can sidestep is intended counterplay.
- **Trickster:** keep Invoke Taboo and Hard Reset. Drop Somniphobia as a trap; Hell already uses it. Park Rock Pull until there's human switch data.
- **Next:** step 2, Stormcaller (Field) and Clockwork (Charge-up). In parallel, re-evaluate Sweeper and Brawler: keep, build out, fold into the plan machinery, or drop.
- **Generality (Owen):** personas must work with many sets of mons, not just their showcase team.
  - Plans bind mechanic roles (status source, status cash-in, field setter, field profiteer, charge, release) to whichever team members fill them.
  - Roles and tags live in data, so new mons enroll by adding tags.
  - Each persona is measured on several teams and on drafts that support it, with auto-pick coverage reported.

## Status at end of 2026-12-15 (all on origin/cpu-rework @ 6069bc4)
- **Role-based plans are built** (a `ROLES` data table in `plans.rs`). Coverage on random drafts: Alchemist 26%, Trickster 27%, Stormcaller 65%, Clockwork 76%.
- **Strength, persona minus Hell on the same team, vs blind Hell:** about −3 for every persona; Alchemist is −5.1.
- **Lines Hell doesn't play by itself, all of which pay off:**
  - Overclock into Mega Star Blast: 77% payoff, used 4.3× as often as Hell.
  - Chain Expansion: 78% payoff, used 7× as often.
  - Chronoffense held for 4+ turns: 52% payoff, 9× as often.
  - Rise From The Grave: 90% payoff.
  - Invoke Taboo: 41% payoff, 7× as often.
- **Parked:**
  - storm: its turns net negative HP;
  - nines and baselight: Hell already plays them;
  - Rock Pull trap: no human switch data.
- **Gate misses:** the rise tell is only 1.6× Hell's, and the Hard Reset trap pays 31.6%.
- **Sweeper/Brawler evaluation** (`notes/persona_style_eval.txt`):
  - Fold Sweeper into a plan family "Setup-sweep": rollout-gated setup on entry plus holding while boosted, with no attack-first ordering, and setup moves recognised by data tag.
  - Turn Brawler into a "temperament" modifier: no rest while able plus damage ordering. Drop the no-switch rule, which is the whole cost.
  - Test the damage tie-break inside the band as a possible free gain for Hell.
- **Next:**
  - measure the alternate teams and `drafted:PERSONA`;
  - investigate Alchemist's −5;
  - step 3, Relay and Delayed bomb;
  - Setup-sweep and the Brawler temperament;
  - the Director layer;
  - the munch port.

## Follow-up note (Owen, 2026-12-15)
- **Brawler "ordering only" vs Hell:** if the damage/priority tie-break inside the band keeps beating Hell (it was +3.1 and +1.3 on drafts across two seeds, mostly vs blind Hell), study it in more detail as a Hell upgrade.
  - First, confirm with 2000-draft seat-swapped rows against peeking Hell.
  - Then separate the two possible sources: the extra on-demand deepening (the wider-beam effect) and the damage tie-break itself.

## Status at end of 2026-12-16 (claude/intelligent-turing-uyitwz)
- Spec and full results: `notes/PERSONAS.md`. Raw tables: `notes/persona_style_eval.txt`.
- Measured and fixed: alternates and drafted rows for every persona; Alchemist's coverage was really 0% on
  default loadouts (support ignored cross-mon); payoffs are checked with a one-turn simulation (`lands`),
  which stopped Clockwork releasing into immune or Blessed targets; Grave Affliction only trades up.
- Sweeper and Brawler: measured rule masks applied (Sweeper setup-on-entry only, delta 20; Brawler no-rest
  plus damage ordering, no-switch dropped). Sweeper's setup moves are a data tag (`Role::Setup`).
- Parked: Clockwork's rise (cost 3-4 on an alternate team, tell 1.6x), and Trickster's Hard Reset trap.
  **The Hard Reset park contradicts the decision above; Owen to confirm** (the persona set it as often as
  Hell: 14.3 vs 14.9 per 100 free turns).
- Generality: personas are measured on role-filling team SETS (`humanlab --team set:PERSONA`, 500
  distinct-ish teams each), all within -0.1 to -1.0 of Hell with tells 5x-48x; Alchemist is rare (about one
  cash-in per four games) because the roster has one cross-mon cash-in.
- Draws: no persona exceeds Hell's draw rate by more than 0.15 points.
- Still open from the list above: step 3 (Relay, Delayed bomb), the Director layer, the Brawler tie-break
  study as a Hell upgrade, and the munch port.
