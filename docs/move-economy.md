# Move economy (snapshot)

What one stamina buys in the current roster, as a pricing reference for new kits. This is a
snapshot of a moving meta: regenerate the numbers with `python3 processing/moveEconomy.py`
(damage curve, every move grouped by cost with its flags and effect text, type coverage) and
treat the rules below as defaults to argue against, not law. Last refreshed 2026-12-14
(66 moves, 15 mons).

## Baseline

| Cost | Plain damage | What else sits at this cost |
|---|---|---|
| 0 | none plain (Dual Shock 60 carries self-Zap) | Guaranteed status with a condition (Chill Out, Heat Beacon); resets |
| 1 | 30–40 | Utility: −50% to two enemy stats (Big Bellow), decaying 50% heal, multi-turn field setups, conditional status (Invoke Taboo), pivot chip (Round Trip 30) |
| 2 | 70–90, the efficient tier (~40 power/stamina) | +50%/+50% or +75% self boost; 50% heal with a rider; 120–150 only with a real cost (accuracy, recoil, delay, rest-gated) |
| 3 | 90–100 (~30 power/stamina) | 80–90 plus a 10–30% status chance; lasting regen (Iron Wall) |
| 4 | 120 | Game-changing fields (Summon Storm) |

Rest nets +2 stamina. Active mons regen +1 per full turn; benched mons don't regenerate.

## Pricing rules

1. **2-cost attacks set the bar.** Anything at cost 2 competes with an 80–90 hit; anything at 3+
   needs a rider that 2-cost can't buy.
2. **Status is cheap.** Guaranteed status is 0–1 stamina, balanced by a condition, not by cost.
3. **Non-damaging utility is 0–1** unless its effect is worth an attack.
4. **Multi-turn effects are 1** unless they swing the game.
5. **Free stamina is worth ~15 win-rate points.** Any refund, discount or deferral needs a
   loophole check (chained casts, switching to reset, stacking across the team).

## Designing off the curve

Off-curve moves are fine and are where novelty comes from, but every trade must be paid back
somewhere:

- **Below-curve damage buys a second effect.** A move that hits lighter than its cost implies is
  two moves fused into one turn (damage plus a debuff, a bench effect, a setup); the stamina
  premium is the price of the tempo.
- **A buff pairs with a debuff.** Gains for the user come with a cost the opponent can see and
  exploit (a stat drop, a bench exposure, a predictable next turn).
- **Delayed payoffs need present value.** CPU and human players both undervalue future-only
  effects; give a delayed move an immediate component, or it goes unused.

## Before simulating a kit

Run these checks on paper first; each takes minutes and catches what a sim run takes hours to show.

- **Horizon.** Stints are short: a mon averages about 2 stints per game of about 2 moves each,
  a fifth of stints end before it moves, and a third of its actions are switches. A ramp, stack or
  mark that pays on the third move or later is inert; pay on the first or second action, or on
  entry and exit, which happen constantly.
- **Stamina budget.** 5 stamina plus 1 regen per active turn: chain the kit's intended sequence and
  check it is affordable, and what it costs in rests.
- **Is the counterplay real?** Switching is common, but it is driven by matchups, not by reading
  a kit's state. A mechanic whose only answer is "switch to the right wall" plays as a flat buff,
  and a conditional ±25–30% damage passive is worth about 1 win-rate point; type and stats
  decide more.
- **Is the decision solved?** If one order or one choice is always best (alternate every time,
  cycle in a fixed order), the mechanic adds numbers, not decisions.
- **Is the guess a guess?** Most mons attack in one class and two types, so "predict the
  opponent's class/type" is usually free information.
- **Plain-kit baseline.** A new mon with about 1,230 total stats and plain 2-cost 80s measures
  about 45–46%, near the bottom of the roster, before its mechanic adds anything.
- **Price every move against the table** and ask when a player would pick it over a plain cost-2
  attack. If there is no clear answer, the move will go unused.
