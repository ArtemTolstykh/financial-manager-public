CREATE SCHEMA IF NOT EXISTS identity;

CREATE TABLE IF NOT EXISTS identity.users (
    id uuid PRIMARY KEY,
    login text NOT NULL UNIQUE,
    password_hash text NOT NULL
);

CREATE TABLE IF NOT EXISTS identity.spaces (
    id uuid PRIMARY KEY,
    owner_id uuid NOT NULL UNIQUE REFERENCES identity.users(id)
);

ALTER TABLE identity.spaces ADD COLUMN IF NOT EXISTS kind text NOT NULL DEFAULT 'personal'
    CHECK (kind IN ('personal', 'family'));
ALTER TABLE identity.spaces ADD COLUMN IF NOT EXISTS name text;
ALTER TABLE identity.spaces ADD COLUMN IF NOT EXISTS mode text CHECK (mode IN ('bank', 'virtual'));
ALTER TABLE identity.spaces DROP CONSTRAINT IF EXISTS spaces_owner_id_key;
CREATE UNIQUE INDEX IF NOT EXISTS personal_space_owner ON identity.spaces(owner_id) WHERE kind = 'personal';

CREATE TABLE IF NOT EXISTS identity.family_members (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    user_id uuid NOT NULL REFERENCES identity.users(id),
    role text NOT NULL CHECK (role IN ('owner', 'admin', 'member', 'observer')),
    joined_at timestamptz NOT NULL DEFAULT now(),
    revoked_at timestamptz,
    PRIMARY KEY (space_id, user_id)
);

CREATE TABLE IF NOT EXISTS identity.family_invitations (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    token_hash bytea NOT NULL UNIQUE,
    invitee text NOT NULL,
    role text NOT NULL CHECK (role IN ('admin', 'member', 'observer')),
    issued_by uuid NOT NULL REFERENCES identity.users(id),
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    revoked_at timestamptz,
    PRIMARY KEY (space_id, id)
);

CREATE OR REPLACE VIEW identity.space_access AS
SELECT id AS space_id, owner_id AS user_id, 'owner'::text AS role
FROM identity.spaces WHERE kind = 'personal'
UNION ALL
SELECT space_id, user_id, role FROM identity.family_members WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS identity.family_revocation_approvals (
    space_id uuid NOT NULL,
    target_id uuid NOT NULL,
    voter_id uuid NOT NULL,
    PRIMARY KEY (space_id, target_id, voter_id),
    FOREIGN KEY (space_id, target_id) REFERENCES identity.family_members(space_id, user_id),
    FOREIGN KEY (space_id, voter_id) REFERENCES identity.family_members(space_id, user_id)
);

CREATE TABLE IF NOT EXISTS identity.invitations (
    login text PRIMARY KEY,
    token_hash bytea NOT NULL UNIQUE,
    expires_at timestamptz NOT NULL,
    accepted_at timestamptz
);

CREATE TABLE IF NOT EXISTS identity.mobile_sessions (
    id uuid PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES identity.users(id),
    access_hash bytea NOT NULL UNIQUE,
    refresh_hash bytea NOT NULL UNIQUE,
    access_expires_at timestamptz NOT NULL,
    refresh_expires_at timestamptz NOT NULL
);
