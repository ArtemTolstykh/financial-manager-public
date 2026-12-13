DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'ledger.operations'::regclass
                   AND conname = 'family_movement_operation') THEN
        ALTER TABLE ledger.operations
            DROP CONSTRAINT ledger_counterpart, DROP CONSTRAINT ledger_operation_kind,
            ADD CONSTRAINT ledger_counterpart CHECK (counterpart IN ('equity', 'income', 'expense', 'adjustment', 'family')),
            ADD CONSTRAINT family_movement_operation CHECK (CASE kind
                WHEN 'opening' THEN counterpart IS NOT DISTINCT FROM 'equity'
                WHEN 'income' THEN counterpart IS NOT DISTINCT FROM 'income' AND debit_account_id IS NOT NULL
                WHEN 'expense' THEN counterpart IS NOT DISTINCT FROM 'expense' AND credit_account_id IS NOT NULL
                WHEN 'transfer' THEN counterpart IS NULL
                WHEN 'family-movement' THEN counterpart IS NOT DISTINCT FROM 'family'
                WHEN 'adjustment' THEN counterpart IS NOT DISTINCT FROM 'adjustment'
                WHEN 'reversal' THEN reverses_id IS NOT NULL AND reverses_id <> id
                ELSE false END);
    END IF;
END
$$;

CREATE TABLE IF NOT EXISTS budgets.family_custody (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    personal_space_id uuid NOT NULL,
    account_id uuid NOT NULL,
    user_id uuid NOT NULL REFERENCES identity.users(id),
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks >= 0),
    PRIMARY KEY (space_id, personal_space_id, account_id),
    FOREIGN KEY (personal_space_id, account_id) REFERENCES ledger.accounts(space_id, id)
);

CREATE TABLE IF NOT EXISTS budgets.family_movements (
    space_id uuid NOT NULL,
    id uuid NOT NULL,
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    personal_space_id uuid NOT NULL,
    account_id uuid NOT NULL,
    kind text NOT NULL CHECK (kind IN ('contribution', 'release', 'spend', 'payout')),
    PRIMARY KEY (space_id, id),
    FOREIGN KEY (space_id, id) REFERENCES ledger.operations(space_id, id),
    FOREIGN KEY (personal_space_id, account_id) REFERENCES ledger.accounts(space_id, id)
);

CREATE TABLE IF NOT EXISTS budgets.family_plans (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    month date NOT NULL CHECK (extract(day FROM month) = 1),
    version integer NOT NULL CHECK (version >= 1),
    goal_kopecks bigint NOT NULL CHECK (goal_kopecks > 0),
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    PRIMARY KEY (space_id, month, version)
);

CREATE TABLE IF NOT EXISTS budgets.family_rules (
    space_id uuid NOT NULL,
    month date NOT NULL,
    version integer NOT NULL,
    member_id uuid NOT NULL REFERENCES identity.users(id),
    fixed_kopecks bigint CHECK (fixed_kopecks >= 0),
    basis_points integer CHECK (basis_points BETWEEN 0 AND 10000),
    CHECK ((fixed_kopecks IS NULL) <> (basis_points IS NULL)),
    PRIMARY KEY (space_id, month, version, member_id),
    FOREIGN KEY (space_id, month, version) REFERENCES budgets.family_plans(space_id, month, version)
);

CREATE TABLE IF NOT EXISTS budgets.family_closures (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    month date NOT NULL,
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks >= 0),
    disposition jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    closed_at timestamptz,
    PRIMARY KEY (space_id, id)
);
CREATE UNIQUE INDEX IF NOT EXISTS one_closed_family_month
    ON budgets.family_closures(space_id, month) WHERE closed_at IS NOT NULL;

CREATE TABLE IF NOT EXISTS budgets.family_close_votes (
    space_id uuid NOT NULL,
    closure_id uuid NOT NULL,
    user_id uuid NOT NULL REFERENCES identity.users(id),
    account_id uuid,
    PRIMARY KEY (space_id, closure_id, user_id),
    FOREIGN KEY (space_id, closure_id) REFERENCES budgets.family_closures(space_id, id)
);

CREATE TABLE IF NOT EXISTS budgets.shared_purchases (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    id uuid NOT NULL,
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    payment_space_id uuid NOT NULL,
    booked_on date NOT NULL,
    paid_from_family boolean NOT NULL,
    family_kopecks bigint NOT NULL CHECK (family_kopecks > 0),
    fiscal_key text,
    definition jsonb NOT NULL,
    family_view jsonb NOT NULL,
    PRIMARY KEY (space_id, id),
    FOREIGN KEY (payment_space_id, id) REFERENCES ledger.operations(space_id, id)
);
CREATE UNIQUE INDEX IF NOT EXISTS shared_purchase_fiscal ON budgets.shared_purchases(fiscal_key) WHERE fiscal_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS shared_purchase_family_date ON budgets.shared_purchases(space_id, booked_on DESC, id DESC);
CREATE INDEX IF NOT EXISTS shared_purchase_payment ON budgets.shared_purchases(payment_space_id, id);

CREATE TABLE IF NOT EXISTS budgets.purchase_obligations (
    space_id uuid NOT NULL,
    purchase_id uuid NOT NULL,
    member_id uuid NOT NULL REFERENCES identity.users(id),
    direction text NOT NULL CHECK (direction IN ('to_family', 'from_family')),
    original_kopecks bigint NOT NULL CHECK (original_kopecks > 0),
    remaining_kopecks bigint NOT NULL CHECK (remaining_kopecks BETWEEN 0 AND original_kopecks),
    PRIMARY KEY (space_id, purchase_id, member_id, direction),
    FOREIGN KEY (space_id, purchase_id) REFERENCES budgets.shared_purchases(space_id, id)
);

CREATE TABLE IF NOT EXISTS budgets.purchase_settlements (
    space_id uuid NOT NULL,
    id uuid NOT NULL,
    purchase_id uuid NOT NULL,
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    member_id uuid NOT NULL,
    direction text NOT NULL,
    private_space_id uuid NOT NULL,
    definition jsonb NOT NULL,
    PRIMARY KEY (space_id, id),
    FOREIGN KEY (space_id, id) REFERENCES ledger.operations(space_id, id),
    FOREIGN KEY (private_space_id, id) REFERENCES ledger.operations(space_id, id),
    FOREIGN KEY (space_id, purchase_id, member_id, direction)
        REFERENCES budgets.purchase_obligations(space_id, purchase_id, member_id, direction)
);
CREATE INDEX IF NOT EXISTS purchase_settlement_private ON budgets.purchase_settlements(private_space_id, id);

CREATE TABLE IF NOT EXISTS budgets.purchase_rules (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    user_id uuid NOT NULL REFERENCES identity.users(id),
    product_key text NOT NULL,
    family boolean NOT NULL,
    category text,
    PRIMARY KEY (space_id, user_id, product_key)
);
ALTER TABLE budgets.purchase_rules ADD COLUMN IF NOT EXISTS budget_id uuid;

CREATE TABLE IF NOT EXISTS budgets.shared_purchase_budgets (
    space_id uuid NOT NULL,
    purchase_id uuid NOT NULL,
    budget_id uuid NOT NULL,
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks > 0),
    PRIMARY KEY (space_id, purchase_id, budget_id),
    FOREIGN KEY (space_id, purchase_id) REFERENCES budgets.shared_purchases(space_id, id),
    FOREIGN KEY (space_id, budget_id) REFERENCES budgets.budgets(space_id, id)
);

CREATE TABLE IF NOT EXISTS budgets.shared_purchase_refunds (
    space_id uuid NOT NULL,
    id uuid NOT NULL,
    purchase_id uuid NOT NULL,
    payment_space_id uuid NOT NULL,
    actor_id uuid NOT NULL REFERENCES identity.users(id),
    booked_on date NOT NULL,
    family_kopecks bigint NOT NULL CHECK (family_kopecks >= 0),
    budget_id uuid,
    row_index integer NOT NULL,
    part_index integer NOT NULL,
    quantity numeric(13, 6) NOT NULL CHECK (quantity > 0),
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks > 0),
    definition jsonb NOT NULL,
    PRIMARY KEY (space_id, id),
    FOREIGN KEY (space_id, purchase_id) REFERENCES budgets.shared_purchases(space_id, id),
    FOREIGN KEY (payment_space_id, id) REFERENCES ledger.operations(space_id, id),
    FOREIGN KEY (space_id, budget_id) REFERENCES budgets.budgets(space_id, id)
);
CREATE INDEX IF NOT EXISTS shared_purchase_refund_part
    ON budgets.shared_purchase_refunds(space_id, purchase_id, row_index, part_index);

CREATE OR REPLACE VIEW budgets.balances AS
WITH movements AS (
    SELECT space_id, from_budget_id AS budget_id, -amount_kopecks AS amount
    FROM budgets.allocations WHERE from_budget_id IS NOT NULL
    UNION ALL
    SELECT space_id, to_budget_id, amount_kopecks FROM budgets.allocations WHERE to_budget_id IS NOT NULL
    UNION ALL
    SELECT space_id, budget_id, CASE WHEN kind = 'expense' THEN -amount_kopecks ELSE amount_kopecks END
    FROM ledger.operations WHERE budget_id IS NOT NULL
    UNION ALL
    SELECT space_id, budget_id, -amount_kopecks FROM budgets.shared_purchase_budgets
    UNION ALL
    SELECT space_id, budget_id, family_kopecks FROM budgets.shared_purchase_refunds WHERE budget_id IS NOT NULL
), totals AS (
    SELECT space_id, budget_id, sum(amount) AS balance FROM movements GROUP BY space_id, budget_id
)
SELECT b.space_id, b.id, b.name, COALESCE(t.balance, 0) AS balance
FROM budgets.budgets b LEFT JOIN totals t ON t.space_id = b.space_id AND t.budget_id = b.id;
