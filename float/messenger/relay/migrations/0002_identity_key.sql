-- Identity tokens (PROTOCOL.md §8) are signed with their own per-site key, not the admin secret key.
-- The key is KEK-wrapped; `identity_kid` is the public id a token names in its `kid` header.
ALTER TABLE sites ADD COLUMN identity_kid TEXT;
ALTER TABLE sites ADD COLUMN identity_key_wrapped TEXT;
ALTER TABLE sites ADD COLUMN prev_identity_kid TEXT;
ALTER TABLE sites ADD COLUMN prev_identity_key_wrapped TEXT;
ALTER TABLE sites ADD COLUMN prev_identity_until INTEGER;
