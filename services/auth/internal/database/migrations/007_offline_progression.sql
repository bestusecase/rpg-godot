-- Offline progression: remember when the character last dealt or took damage.
--
-- The game server already persists cooldown, dodge-recharge, and dodge-gate
-- deadlines as absolute Unix-epoch milliseconds, so those timers keep expiring
-- while the character is offline and across a server restart. Health
-- regeneration needs one more fact: the absolute time of the last combat
-- event. With it the game server can replay the normal out-of-combat delay and
-- per-second rate for the offline gap without inventing state.
--
-- Zero means "unknown", which is how a row written before this migration is
-- read. A zero timestamp never advances health, so an upgraded database cannot
-- grant retroactive regeneration.

ALTER TABLE living_characters
    ADD COLUMN last_combat_at_ms INTEGER NOT NULL DEFAULT 0
    CHECK (last_combat_at_ms >= 0);
