CREATE SCHEMA IF NOT EXISTS bank_import;

CREATE TABLE IF NOT EXISTS bank_import.statements (
    space_id uuid NOT NULL,
    id uuid NOT NULL,
    account_id uuid NOT NULL,
    digest bytea NOT NULL,
    pages integer NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (space_id, id),
    UNIQUE (space_id, account_id, digest),
    FOREIGN KEY (space_id, account_id) REFERENCES ledger.accounts(space_id, id)
);

CREATE TABLE IF NOT EXISTS bank_import.rows (
    space_id uuid NOT NULL,
    statement_id uuid NOT NULL,
    id uuid NOT NULL,
    ordinal integer NOT NULL,
    occurred timestamp NOT NULL,
    posted timestamp NOT NULL,
    kopecks bigint NOT NULL CHECK (kopecks <> 0),
    kind text NOT NULL CHECK (kind IN ('purchase', 'internal_transfer', 'review')),
    operation_id uuid,
    decision jsonb,
    PRIMARY KEY (space_id, id),
    UNIQUE (space_id, statement_id, ordinal),
    FOREIGN KEY (space_id, statement_id) REFERENCES bank_import.statements(space_id, id),
    FOREIGN KEY (space_id, operation_id) REFERENCES ledger.operations(space_id, id)
);

CREATE INDEX IF NOT EXISTS bank_rows_matches ON bank_import.rows(space_id, kopecks, occurred);
CREATE INDEX IF NOT EXISTS bank_rows_operation ON bank_import.rows(space_id, operation_id) WHERE operation_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS bank_rows_payment_once_per_statement
    ON bank_import.rows(space_id, statement_id, operation_id) WHERE operation_id IS NOT NULL;
