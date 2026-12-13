CREATE TABLE IF NOT EXISTS receipts.payments (
    draft_id uuid PRIMARY KEY REFERENCES receipts.drafts(id),
    fiscal_key text NOT NULL UNIQUE,
    payment_space_id uuid NOT NULL,
    operation_id uuid NOT NULL,
    assignment jsonb,
    UNIQUE (payment_space_id, operation_id),
    FOREIGN KEY (payment_space_id, operation_id) REFERENCES ledger.operations(space_id, id)
);

INSERT INTO receipts.payments(draft_id, fiscal_key, payment_space_id, operation_id)
SELECT d.id, d.fiscal_key, d.space_id, d.id
FROM receipts.drafts d JOIN ledger.operations o ON o.space_id = d.space_id AND o.id = d.id
WHERE d.state = 'posted' ORDER BY d.created_at, d.id ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS receipts.personal_items (
    draft_id uuid NOT NULL REFERENCES receipts.drafts(id),
    row_index integer NOT NULL,
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    product_key text NOT NULL,
    category text,
    budget_id uuid,
    amount_kopecks bigint NOT NULL CHECK (amount_kopecks >= 0),
    PRIMARY KEY (draft_id, row_index),
    FOREIGN KEY (space_id, budget_id) REFERENCES budgets.budgets(space_id, id)
);
CREATE INDEX IF NOT EXISTS personal_receipt_item_budget ON receipts.personal_items(space_id, budget_id);

CREATE TABLE IF NOT EXISTS receipts.refunds (
    refund_id uuid PRIMARY KEY REFERENCES receipts.payments(draft_id),
    original_id uuid NOT NULL REFERENCES receipts.payments(draft_id),
    CHECK (refund_id <> original_id)
);
CREATE INDEX IF NOT EXISTS receipt_refunds_original ON receipts.refunds(original_id);

CREATE TABLE IF NOT EXISTS receipts.product_history (
    draft_id uuid NOT NULL REFERENCES receipts.drafts(id),
    row_index integer NOT NULL,
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    booked_on date NOT NULL,
    product_key text NOT NULL,
    PRIMARY KEY (draft_id, row_index)
);
CREATE INDEX IF NOT EXISTS receipt_product_history
    ON receipts.product_history(space_id, product_key, booked_on DESC, draft_id);

INSERT INTO receipts.product_history(draft_id, row_index, space_id, booked_on, product_key)
SELECT d.id, (item.position - 1)::integer, d.space_id, d.booked_on,
       lower(translate(regexp_replace(btrim(item.value->>'name'), '\s+', ' ', 'g'),
                       'АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ', 'абвгдеёжзийклмнопрстуфхцчшщъыьэюя'))
FROM receipts.drafts d CROSS JOIN LATERAL jsonb_array_elements(d.items) WITH ORDINALITY AS item(value, position)
WHERE d.state = 'posted' ON CONFLICT DO NOTHING;

-- A receipt may replace the category allocation of a manual expense. Its monetary posting stays unchanged.
CREATE OR REPLACE VIEW budgets.balances AS
WITH movements AS (
    SELECT space_id, from_budget_id AS budget_id, -amount_kopecks AS amount
    FROM budgets.allocations WHERE from_budget_id IS NOT NULL
    UNION ALL
    SELECT space_id, to_budget_id, amount_kopecks FROM budgets.allocations WHERE to_budget_id IS NOT NULL
    UNION ALL
    SELECT o.space_id, o.budget_id, CASE WHEN o.kind = 'expense' THEN -o.amount_kopecks ELSE o.amount_kopecks END
    FROM ledger.operations o WHERE o.budget_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM receipts.payments p WHERE p.payment_space_id = o.space_id AND
            p.operation_id = COALESCE(o.reverses_id, o.id)
            AND (EXISTS (SELECT 1 FROM receipts.personal_items i WHERE i.draft_id = p.draft_id AND i.budget_id IS NOT NULL)
                OR EXISTS (SELECT 1 FROM budgets.shared_purchases s
                           WHERE s.payment_space_id = p.payment_space_id AND s.id = p.operation_id)))
    UNION ALL
    SELECT i.space_id, i.budget_id, CASE WHEN d.operation_type = 2 THEN i.amount_kopecks ELSE -i.amount_kopecks END
    FROM receipts.personal_items i JOIN receipts.payments p ON p.draft_id = i.draft_id
    JOIN receipts.drafts d ON d.id = i.draft_id
    WHERE i.budget_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM ledger.operations undo WHERE undo.space_id = p.payment_space_id AND undo.reverses_id = p.operation_id)
    UNION ALL
    SELECT space_id, budget_id, -amount_kopecks FROM budgets.shared_purchase_budgets
    UNION ALL
    SELECT space_id, budget_id, family_kopecks FROM budgets.shared_purchase_refunds WHERE budget_id IS NOT NULL
), totals AS (
    SELECT space_id, budget_id, sum(amount) AS balance FROM movements GROUP BY space_id, budget_id
)
SELECT b.space_id, b.id, b.name, COALESCE(t.balance, 0) AS balance
FROM budgets.budgets b LEFT JOIN totals t ON t.space_id = b.space_id AND t.budget_id = b.id;
