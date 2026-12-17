# Clean-room Engine rewrite

This folder holds the plan for a gas-efficient, fully on-chain, extensible rewrite of the battle Engine.

## Documents
- **[ARCHITECTURE.md](ARCHITECTURE.md)** is the working plan: the frame kernel, layout, command and resolver tiers, storage regions, transaction shapes, kits, migration and milestones. Section 10 records Owen's decisions; follow them over anything older in the document.
- **[BRAINSTORM.md](BRAINSTORM.md)** is the first-principles analysis that led to it: the measured baseline, the floor model, the levers, and the cost of extensibility.
- **[MILESTONE1.md](MILESTONE1.md)** records the milestone-1 prototype (`src/cleanroom/`, `test/cleanroom/`): equivalence on the 27-entry replay, the measured gas against every criterion, and where the remaining gas goes.

Every gas figure in both documents is an estimate until a milestone measures it.

## Where to start
Milestone 1 in ARCHITECTURE.md is the first step: a singles kernel on an in-memory frame, with both shells, replaying the 27-entry mainnet game. It has explicit acceptance criteria and a rejection threshold. Build it in a worktree or branch beside the current Engine; don't modify the live Engine.

## Repo conventions that still apply
See `CLAUDE.md`:
- solar is the only compiler;
- use `FOUNDRY_PROFILE=fast forge test` for correctness;
- measure gas with `processing/gas_profile/kpi.sh` (it never writes snapshots);
- the transpilers follow the Solidity, never the other way round;
- claim savings only from measured full-game A/Bs.
