CREATE SCHEMA IF NOT EXISTS budgets;

CREATE TABLE IF NOT EXISTS budgets.income_versions (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    item_id uuid NOT NULL,
    version integer NOT NULL CHECK (version > 0),
    kind text NOT NULL CHECK (kind IN ('source', 'template')),
    definition jsonb NOT NULL,
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (space_id, id),
    UNIQUE (space_id, kind, item_id, version)
);

ALTER TABLE ledger.operations ADD COLUMN IF NOT EXISTS income_plan jsonb;
ALTER TABLE ledger.operations ADD COLUMN IF NOT EXISTS reversal_preview jsonb;

CREATE TABLE IF NOT EXISTS budgets.budgets (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 120),
    PRIMARY KEY (space_id, id)
);

CREATE TABLE IF NOT EXISTS budgets.categories (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 120),
    parent_id uuid,
    PRIMARY KEY (space_id, id),
    CONSTRAINT category_parent FOREIGN KEY (space_id, parent_id) REFERENCES budgets.categories(space_id, id),
    CHECK (parent_id IS DISTINCT FROM id)
);

CREATE TABLE IF NOT EXISTS budgets.allocations (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    from_budget_id uuid,
    to_budget_id uuid,
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks > 0),
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (space_id, id),
    FOREIGN KEY (space_id, from_budget_id) REFERENCES budgets.budgets(space_id, id),
    FOREIGN KEY (space_id, to_budget_id) REFERENCES budgets.budgets(space_id, id),
    CHECK (from_budget_id IS DISTINCT FROM to_budget_id)
);

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ledger.operations'::regclass AND conname = 'ledger_expense_classification'
    ) THEN
        ALTER TABLE ledger.operations
            ADD COLUMN budget_id uuid,
            ADD COLUMN category_id uuid,
            ADD CONSTRAINT ledger_budget FOREIGN KEY (space_id, budget_id) REFERENCES budgets.budgets(space_id, id),
            ADD CONSTRAINT ledger_category FOREIGN KEY (space_id, category_id) REFERENCES budgets.categories(space_id, id),
            ADD CONSTRAINT ledger_expense_classification CHECK (
                counterpart IS NOT DISTINCT FROM 'expense' OR (budget_id IS NULL AND category_id IS NULL)
            );
    END IF;
END
$$;

CREATE INDEX IF NOT EXISTS budgets_ledger_expenses ON ledger.operations (space_id, budget_id)
    WHERE budget_id IS NOT NULL;
ALTER TABLE budgets.allocations ADD COLUMN IF NOT EXISTS operation_id uuid;
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'budgets.allocations'::regclass
                   AND conname = 'allocation_operation') THEN
        ALTER TABLE budgets.allocations ADD CONSTRAINT allocation_operation
            FOREIGN KEY (space_id, operation_id) REFERENCES ledger.operations(space_id, id);
    END IF;
END
$$;
CREATE INDEX IF NOT EXISTS income_allocations ON budgets.allocations (space_id, operation_id)
    WHERE operation_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS allocations_debits ON budgets.allocations (space_id, from_budget_id)
    WHERE from_budget_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS allocations_credits ON budgets.allocations (space_id, to_budget_id)
    WHERE to_budget_id IS NOT NULL;

CREATE OR REPLACE VIEW budgets.balances AS
WITH movements AS (
    SELECT space_id, from_budget_id AS budget_id, -amount_kopecks AS amount
    FROM budgets.allocations WHERE from_budget_id IS NOT NULL
    UNION ALL
    SELECT space_id, to_budget_id, amount_kopecks
    FROM budgets.allocations WHERE to_budget_id IS NOT NULL
    UNION ALL
    SELECT space_id, budget_id, CASE WHEN kind = 'expense' THEN -amount_kopecks ELSE amount_kopecks END
    FROM ledger.operations WHERE budget_id IS NOT NULL
), totals AS (
    SELECT space_id, budget_id, sum(amount) AS balance FROM movements GROUP BY space_id, budget_id
)
SELECT b.space_id, b.id, b.name, COALESCE(t.balance, 0) AS balance
FROM budgets.budgets AS b
LEFT JOIN totals AS t ON t.space_id = b.space_id AND t.budget_id = b.id;
