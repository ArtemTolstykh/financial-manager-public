using System.Security.Claims;
using Npgsql;
using static LedgerStore;

internal static class LedgerStatistics
{
    // Both summaries use the booked date of the reversal or refund.
    internal const string ActivitySql = """
        WITH RECURSIVE personal_scope AS (
            SELECT id FROM identity.spaces WHERE id = $1 AND owner_id = $2 AND kind = 'personal'
        ), activity AS (
            SELECT o.id, o.space_id,
                   COALESCE(original.category_id, purchase.category_id, o.category_id) AS category_id,
                   COALESCE(original.id, o.id) AS expense_source,
                   receipt.draft_id, refund.original_id,
                   shared_refund.space_id AS refund_family, shared_refund.purchase_id, shared_refund.row_index,
                   CASE WHEN o.kind = 'income' THEN o.amount_kopecks
                        WHEN original.kind = 'income' THEN -o.amount_kopecks ELSE 0 END AS income,
                   CASE WHEN o.kind = 'expense' THEN o.amount_kopecks
                        WHEN original.kind = 'expense' OR refund.refund_id IS NOT NULL OR shared_refund.id IS NOT NULL
                        THEN -o.amount_kopecks ELSE 0 END AS expense
            FROM personal_scope s JOIN ledger.operations o ON o.space_id = s.id
            LEFT JOIN ledger.operations original ON original.space_id = o.space_id AND original.id = o.reverses_id
            LEFT JOIN receipts.payments receipt ON receipt.payment_space_id = o.space_id
                 AND receipt.operation_id = COALESCE(original.id, o.id)
            LEFT JOIN receipts.refunds refund ON refund.refund_id = receipt.draft_id AND o.kind = 'family-movement'
            LEFT JOIN receipts.payments refunded_receipt ON refunded_receipt.draft_id = refund.original_id
                 AND refunded_receipt.payment_space_id = o.space_id
            LEFT JOIN LATERAL (
                SELECT r.id, r.space_id, r.purchase_id, r.row_index FROM budgets.shared_purchase_refunds r
                WHERE o.kind = 'family-movement' AND r.payment_space_id = o.space_id AND r.id = o.id
                LIMIT 1
            ) AS shared_refund ON true
            LEFT JOIN ledger.operations purchase ON purchase.space_id = o.space_id
                 AND purchase.id = COALESCE(refunded_receipt.operation_id, shared_refund.purchase_id)
            WHERE o.booked_on BETWEEN $3 AND $4 AND o.kind IN ('income', 'expense', 'reversal', 'family-movement')
        )
        """;

    private const string ReportSql = ActivitySql + """
        , category_paths AS (
            SELECT c.id, c.space_id, c.name AS path
            FROM budgets.categories c JOIN personal_scope s ON s.id = c.space_id WHERE c.parent_id IS NULL
            UNION ALL
            SELECT c.id, c.space_id, parent.path || ' › ' || c.name
            FROM budgets.categories c JOIN category_paths parent ON parent.space_id = c.space_id AND parent.id = c.parent_id
        ), labels AS (
            SELECT a.id, COALESCE(i.category, inherited.category) AS label, i.amount_kopecks AS amount
            FROM activity a JOIN receipts.personal_items i ON i.draft_id = a.draft_id AND i.space_id = a.space_id
            LEFT JOIN LATERAL (
                SELECT min(previous.category) AS category
                FROM receipts.product_history h LEFT JOIN receipts.personal_items previous
                     ON previous.draft_id = h.draft_id AND previous.row_index = h.row_index AND previous.space_id = a.space_id
                WHERE a.original_id IS NOT NULL AND i.category IS NULL AND h.draft_id = a.original_id
                    AND h.space_id = a.space_id AND h.product_key = i.product_key
                HAVING count(*) = count(previous.category) AND count(DISTINCT previous.category) = 1
            ) inherited ON true
            WHERE a.expense <> 0
            UNION ALL
            SELECT a.id, line.value->>'category', (line.value->>'totalKopecks')::bigint
            FROM activity a JOIN budgets.shared_purchases p ON p.payment_space_id = a.space_id AND p.id = a.expense_source
            CROSS JOIN LATERAL jsonb_array_elements(p.definition->'lines') AS line(value)
            WHERE a.expense <> 0 AND a.refund_family IS NULL
            UNION ALL
            SELECT a.id, p.definition->'lines'->a.row_index->>'category', abs(a.expense)
            FROM activity a JOIN budgets.shared_purchases p ON p.space_id = a.refund_family AND p.id = a.purchase_id
                AND p.payment_space_id = a.space_id
        ), categorized AS (
            SELECT id, label, amount
            FROM labels WHERE label IS NOT NULL AND amount > 0
        ), assignment_totals AS (
            SELECT c.id, sum(c.amount) AS amount
            FROM categorized c JOIN activity a ON a.id = c.id
            GROUP BY c.id, a.expense HAVING sum(c.amount) <= abs(a.expense)
        ), expenses AS (
            SELECT c.label, sign(a.expense::numeric) * c.amount AS amount
            FROM activity a JOIN assignment_totals t ON t.id = a.id JOIN categorized c ON c.id = t.id
            UNION ALL
            SELECT c.path, a.expense - sign(a.expense::numeric) * COALESCE(t.amount, 0)
            FROM activity a LEFT JOIN assignment_totals t ON t.id = a.id
            LEFT JOIN category_paths c ON c.id = a.category_id AND c.space_id = a.space_id
            WHERE a.expense <> 0
        ), breakdown AS (
            SELECT label, sum(amount) AS expense FROM expenses GROUP BY label HAVING sum(amount) <> 0
        )
        SELECT totals.income, totals.expense, b.label, b.expense
        FROM personal_scope s CROSS JOIN (
            SELECT COALESCE(sum(income), 0) AS income, COALESCE(sum(expense), 0) AS expense FROM activity
        ) totals LEFT JOIN breakdown b ON true
        ORDER BY b.expense DESC NULLS LAST, b.label NULLS LAST
        """;

    public static async Task<IResult> ReadAsync(Guid spaceId, DateOnly? from, DateOnly? to, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (from is not { } first || to is not { } last || first == default || first > last)
            return Results.BadRequest(new { code = "invalid_statistics_period" });
        await using var query = data.CreateCommand(ReportSql);
        Bind(query, spaceId, MobileIdentity.UserId(principal), first, last);
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        if (!await rows.ReadAsync(cancellation)) return Results.NotFound();
        var income = rows.GetDecimal(0);
        var expense = rows.GetDecimal(1);
        var categories = new List<ExpenseCategory>();
        do
        {
            if (!rows.IsDBNull(3)) categories.Add(new(NullableText(rows, 2), rows.GetDecimal(3)));
        } while (await rows.ReadAsync(cancellation));
        return Results.Ok(new { from = first, to = last, incomeKopecks = income, expenseKopecks = expense, categories });
    }

    private sealed record ExpenseCategory(string? Name, decimal ExpenseKopecks);
}
