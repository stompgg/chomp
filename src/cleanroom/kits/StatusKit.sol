// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";

/// @notice Kit 0: the exclusive statuses the kernel does not run inline (Sleep, Panic, Zap, Blessed).
///         The kernel owns exclusivity and the status nibble; these hooks are the legacy contracts'
///         behaviour, with Sleep's per-side sleeper key as a side marker instance.
contract StatusKit is KitBase {
    uint256 private constant DURATION = 3;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        uint256 id = Cmd.callLocalId(c);
        uint256 hook = Cmd.callHook(c);
        uint256 self = Cmd.callSelfLane(c);
        uint256 side = self >> 2;
        uint256 mon = self & 3;
        uint256 data = Cmd.callData(c);
        if (id == Cmd.SLEEP) {
            uint256 marker = FrameLib.TARGET_SIDE0 + side;
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_APPLY) {
                // One sleeper per side, unless the current one is KO'd.
                (bool has, uint256 sleeper) = _findEffect(Cmd.SLEEP_MARKER, marker);
                if (has && sleeper != 0 && !FrameLib.isKo(_lane((side << 2) | (sleeper - 1)))) {
                    _removeSelf(o);
                    return o;
                }
                _push(o, Cmd.effectUpsert(Cmd.SLEEP_MARKER, 0, marker, mon + 1));
                uint256 slot = _slotOfMon(side, mon);
                if (slot != FrameLib.NO_SLOT && !_slotActed(slot)) {
                    _sleep(o, slot);
                }
                _setData(o, DURATION);
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_START) {
                if (_hash3(_rng(), side, mon) % 3 == 0) {
                    _removeSelf(o); // wakes early
                } else {
                    uint256 slot = _slotOfMon(side, mon);
                    if (slot != FrameLib.NO_SLOT) {
                        _sleep(o, slot);
                    }
                }
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                return _countdown(o, data);
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_REMOVE) {
                (, uint256 sleeper) = _findEffect(Cmd.SLEEP_MARKER, marker);
                if (sleeper == mon + 1) {
                    _push(o, Cmd.effectRemove(Cmd.SLEEP_MARKER, marker));
                }
                return o;
            }
        } else if (id == Cmd.PANIC) {
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_APPLY) {
                _setData(o, DURATION);
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_START) {
                if (_hash3(_rng(), side, mon) % 3 == 0) {
                    _removeSelf(o);
                }
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                if (FrameLib.staminaOf(_lane(self)) > 0) {
                    _push(o, Cmd.stamina(self, -1));
                }
                return _countdown(o, data);
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_REMOVE) {
                return o;
            }
        } else if (id == Cmd.ZAP) {
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_APPLY) {
                uint256 state;
                uint256 slot = _slotOfMon(side, mon);
                if (slot != FrameLib.NO_SLOT && !_slotActed(slot)) {
                    _push(o, Cmd.setSkip(self, true));
                    state = 1;
                }
                _setData(o, state);
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_START) {
                uint256 slot = _slotOfMon(side, mon);
                if (slot == FrameLib.NO_SLOT || _moveLimb(slot) & 0xFF == 125) {
                    _setData(o, 0);
                } else {
                    _push(o, Cmd.setSkip(self, true));
                    _setData(o, 1);
                }
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                if (data == 1) {
                    _removeSelf(o);
                }
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_REMOVE) {
                return o;
            }
        } else if (id == Cmd.BLESSED) {
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_APPLY) {
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_PRE_DAMAGE) {
                // Absorbs the next positive hit, then goes (its removal heals).
                if (int32(uint32(Cmd.callPrior(c))) > 0) {
                    _setInflight(o, 0);
                    _removeSelf(o);
                }
                return o;
            }
            if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_REMOVE) {
                int256 heal = int256(FrameLib.maxHpOf(_staticS(self)) / 16);
                int256 delta = FrameLib.hpDeltaOf(_lane(self));
                if (heal > -delta) {
                    heal = -delta;
                }
                if (heal != 0) {
                    _push(o, Cmd.hpDelta(self, heal));
                }
                return o;
            }
        }
        revert UnknownMechanic(id, hook);
    }

    /// @dev Legacy _applySleep: the sleeper's move this turn becomes a rest unless it is a switch.
    function _sleep(Out memory o, uint256 slot) private pure {
        if (_moveLimb(slot) & 0xFF != 125) {
            _push(o, Cmd.setMoveSlot(slot, 126, 0));
        }
    }

    function _countdown(Out memory o, uint256 turnsLeft) private pure returns (Out memory) {
        if (turnsLeft == 1) {
            _removeSelf(o);
        } else {
            _setData(o, turnsLeft - 1);
        }
        return o;
    }

    /// @dev keccak256(abi.encode(rng, side, mon)).
    function _hash3(uint256 a, uint256 b, uint256 c) private pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), c)
            h := keccak256(p, 0x60)
        }
    }
}
