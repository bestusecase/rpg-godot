-- Permanent death archive identity.
--
-- A dead-archive row still exposes only the character name and death time to
-- players. The internal character id makes an archive insert idempotent under a
-- retried death request and gives the game server a stable receipt when its
-- first response was lost. It is never selected by the public archive query.
--
-- Existing rows stay nullable; the partial unique index prevents a character
-- from being archived twice while allowing historical rows that predate this
-- migration.

ALTER TABLE dead_characters ADD COLUMN character_id INTEGER;

CREATE UNIQUE INDEX dead_characters_character_id_uniq
    ON dead_characters(character_id)
    WHERE character_id IS NOT NULL;
