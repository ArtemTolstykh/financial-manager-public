CREATE SCHEMA IF NOT EXISTS ledger;

CREATE TABLE IF NOT EXISTS ledger.accounts (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 120),
    kind text NOT NULL CHECK (kind IN ('bank', 'cash', 'savings', 'deposit', 'shared', 'custom')),
    opened_on date NOT NULL,
    balance_kopecks bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (space_id, id)
);

CREATE TABLE IF NOT EXISTS ledger.operations (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    kind text NOT NULL,
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks > 0),
    debit_account_id uuid,
    credit_account_id uuid,
    counterpart text CHECK (counterpart IN ('equity', 'income', 'expense')),
    booked_on date NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    reverses_id uuid,
    reason text,
    PRIMARY KEY (space_id, id),
    CONSTRAINT ledger_debit_account FOREIGN KEY (space_id, debit_account_id) REFERENCES ledger.accounts(space_id, id),
    CONSTRAINT ledger_credit_account FOREIGN KEY (space_id, credit_account_id) REFERENCES ledger.accounts(space_id, id),
    FOREIGN KEY (space_id, reverses_id) REFERENCES ledger.operations(space_id, id),
    CHECK (debit_account_id IS DISTINCT FROM credit_account_id),
    CHECK ((counterpart IS NULL) = (debit_account_id IS NOT NULL AND credit_account_id IS NOT NULL)),
    CHECK (CASE kind
        WHEN 'opening' THEN counterpart IS NOT DISTINCT FROM 'equity'
        WHEN 'income' THEN counterpart IS NOT DISTINCT FROM 'income' AND debit_account_id IS NOT NULL
        WHEN 'expense' THEN counterpart IS NOT DISTINCT FROM 'expense' AND credit_account_id IS NOT NULL
        WHEN 'transfer' THEN counterpart IS NULL
        WHEN 'reversal' THEN reverses_id IS NOT NULL AND reverses_id <> id
        ELSE false
    END),
    CHECK ((kind = 'reversal') = (reverses_id IS NOT NULL)),
    CHECK (CASE WHEN kind = 'reversal' THEN reason IS NOT NULL AND char_length(reason) BETWEEN 1 AND 240
                ELSE reason IS NULL END),
    CONSTRAINT ledger_reverse_once UNIQUE (space_id, reverses_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS ledger_opening_once
    ON ledger.operations (space_id, COALESCE(debit_account_id, credit_account_id))
    WHERE kind = 'opening';

CREATE OR REPLACE VIEW ledger.postings AS
    SELECT space_id, id AS operation_id, 1 AS leg, debit_account_id AS account_id,
           CASE WHEN debit_account_id IS NULL THEN counterpart END AS counterpart, amount_kopecks
    FROM ledger.operations
    UNION ALL
    SELECT space_id, id, 2, credit_account_id,
           CASE WHEN credit_account_id IS NULL THEN counterpart END, -amount_kopecks
    FROM ledger.operations;
