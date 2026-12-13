-- Upgrade P2-02 in place. The original constraint names are from ledger.sql.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ledger.operations'::regclass AND conname = 'ledger_adjustment_values'
    ) THEN
        ALTER TABLE ledger.operations
            ADD COLUMN previous_balance_kopecks bigint,
            ADD COLUMN observed_balance_kopecks bigint,
            ADD COLUMN comment text,
            DROP CONSTRAINT operations_counterpart_check,
            DROP CONSTRAINT operations_check2,
            DROP CONSTRAINT operations_check4,
            ADD CONSTRAINT ledger_counterpart CHECK (counterpart IN ('equity', 'income', 'expense', 'adjustment')),
            ADD CONSTRAINT ledger_operation_kind CHECK (CASE kind
                WHEN 'opening' THEN counterpart IS NOT DISTINCT FROM 'equity'
                WHEN 'income' THEN counterpart IS NOT DISTINCT FROM 'income' AND debit_account_id IS NOT NULL
                WHEN 'expense' THEN counterpart IS NOT DISTINCT FROM 'expense' AND credit_account_id IS NOT NULL
                WHEN 'transfer' THEN counterpart IS NULL
                WHEN 'adjustment' THEN counterpart IS NOT DISTINCT FROM 'adjustment'
                WHEN 'reversal' THEN reverses_id IS NOT NULL AND reverses_id <> id
                ELSE false
            END),
            ADD CONSTRAINT ledger_operation_reason CHECK (CASE WHEN kind IN ('reversal', 'adjustment')
                THEN reason IS NOT NULL AND char_length(reason) BETWEEN 1 AND 240 ELSE reason IS NULL END),
            ADD CONSTRAINT ledger_adjustment_values CHECK (CASE WHEN kind = 'adjustment' THEN
                previous_balance_kopecks IS NOT NULL AND observed_balance_kopecks IS NOT NULL
                AND observed_balance_kopecks::numeric - previous_balance_kopecks::numeric =
                    CASE WHEN debit_account_id IS NOT NULL THEN amount_kopecks ELSE -amount_kopecks END
                AND (comment IS NULL OR char_length(comment) BETWEEN 1 AND 500)
                ELSE previous_balance_kopecks IS NULL AND observed_balance_kopecks IS NULL AND comment IS NULL END);
    END IF;
END
$$;

CREATE INDEX IF NOT EXISTS ledger_history_by_time ON ledger.operations (space_id, booked_on DESC, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS ledger_debit_history_by_time ON ledger.operations (space_id, debit_account_id, booked_on DESC, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS ledger_credit_history_by_time ON ledger.operations (space_id, credit_account_id, booked_on DESC, created_at DESC, id DESC);
