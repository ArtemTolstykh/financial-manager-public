CREATE SCHEMA IF NOT EXISTS receipts;

CREATE TABLE IF NOT EXISTS receipts.drafts (
    id uuid PRIMARY KEY,
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    fiscal_key text NOT NULL,
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks > 0),
    booked_on date NOT NULL,
    operation_type integer NOT NULL CHECK (operation_type BETWEEN 1 AND 4),
    qr text,
    state text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'fetching', 'waiting', 'review', 'ready', 'posted')),
    next_attempt timestamptz NOT NULL DEFAULT now(),
    attempts integer NOT NULL DEFAULT 0,
    items jsonb,
    issue text,
    account_id uuid,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (space_id, fiscal_key),
    FOREIGN KEY (space_id, account_id) REFERENCES ledger.accounts(space_id, id)
);

CREATE INDEX IF NOT EXISTS receipt_work ON receipts.drafts(next_attempt)
    WHERE state IN ('queued', 'fetching', 'waiting');
CREATE INDEX IF NOT EXISTS receipt_inbox ON receipts.drafts(space_id, created_at DESC, id);

CREATE TABLE IF NOT EXISTS receipts.provider_attempts (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    started_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS receipt_attempt_time ON receipts.provider_attempts(started_at);

CREATE TABLE IF NOT EXISTS receipts.provider_pause (
    singleton boolean PRIMARY KEY CHECK (singleton),
    until_at timestamptz NOT NULL
);
