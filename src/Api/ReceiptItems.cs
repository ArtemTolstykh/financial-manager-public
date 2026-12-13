using System.Security.Claims;
using System.Text.Json;
using System.Text.RegularExpressions;
using Npgsql;
using static LedgerStore;

internal sealed record ReceiptAllocation(int Row, string? Category, Guid? BudgetId);
internal sealed record ReceiptMatch(Guid Id, DateTime CreatedAt);
internal sealed record ReceiptSource(Guid Id, string FiscalKey, Guid? PaymentSpace, Guid? Operation, ReceiptDraft Draft, string? Assignment);

internal static class ReceiptItems
{
    public static void Map(RouteGroupBuilder group)
    {
        group.MapGet("/{id:guid}/matches", MatchesAsync);
        group.MapGet("/rules", RulesAsync);
        group.MapGet("/products", ProductHistoryAsync);
        group.MapGet("/{id:guid}/refunds/originals", ReceiptReturns.OriginalsAsync);
        group.MapPost("/{id:guid}/refunds", ReceiptReturns.RecordAsync);
    }

    internal static async Task<ReceiptSource?> LoadAsync(NpgsqlTransaction transaction, Guid spaceId, Guid id, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT d.id, d.amount_kopecks, d.booked_on, d.operation_type, d.state, d.issue, d.items, d.account_id,
                   d.fiscal_key, p.payment_space_id, p.operation_id, p.assignment
            FROM receipts.drafts d LEFT JOIN receipts.payments p ON p.draft_id = d.id
            WHERE d.space_id = $1 AND d.id = $2 FOR UPDATE OF d
            """, spaceId, id);
        await using var row = await query.ExecuteReaderAsync(cancellation);
        return await row.ReadAsync(cancellation) ? new(id, row.GetString(8), NullableId(row, 9), NullableId(row, 10),
            ReceiptEndpoints.Read(row), NullableText(row, 11)) : null;
    }

    internal static async Task<List<ReceiptMatch>> CandidatesAsync(NpgsqlTransaction transaction, Guid paymentSpace, Guid account,
        ReceiptDraft draft, CancellationToken cancellation, Guid? selected = null, Guid? editor = null)
    {
        await using var query = Command(transaction, """
            SELECT o.id, o.created_at FROM ledger.operations o
            WHERE o.space_id = $1 AND o.credit_account_id = $2 AND o.kind = 'expense'
                AND o.booked_on = $3 AND o.amount_kopecks = $4 AND ($5::uuid IS NULL OR o.id = $5)
                AND ($6::uuid IS NULL OR o.actor_id = $6)
                AND NOT EXISTS (SELECT 1 FROM ledger.operations undo WHERE undo.space_id = o.space_id AND undo.reverses_id = o.id)
                AND NOT EXISTS (SELECT 1 FROM receipts.payments p WHERE p.payment_space_id = o.space_id AND p.operation_id = o.id)
                AND NOT EXISTS (SELECT 1 FROM budgets.shared_purchases p WHERE p.payment_space_id = o.space_id AND p.id = o.id)
                AND NOT EXISTS (SELECT 1 FROM budgets.family_movements m WHERE m.personal_space_id = o.space_id AND m.id = o.id)
                AND NOT EXISTS (SELECT 1 FROM budgets.shared_purchase_refunds f WHERE f.payment_space_id = o.space_id AND f.id = o.id)
            ORDER BY o.created_at DESC, o.id LIMIT 30
            """, paymentSpace, account, draft.BookedOn, draft.AmountKopecks, selected, editor);
        var matches = new List<ReceiptMatch>();
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        while (await rows.ReadAsync(cancellation)) matches.Add(new(rows.GetGuid(0), rows.GetDateTime(1)));
        return matches;
    }

    internal static async Task<bool> HasSimilarPaymentAsync(NpgsqlTransaction transaction, Guid spaceId, Guid account,
        ReceiptDraft draft, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT 1 FROM ledger.operations o WHERE o.space_id = $1 AND o.credit_account_id = $2 AND o.kind = 'expense'
                AND o.booked_on = $3 AND o.amount_kopecks = $4
                AND NOT EXISTS (SELECT 1 FROM ledger.operations undo WHERE undo.space_id = o.space_id AND undo.reverses_id = o.id)
            LIMIT 1
            """, spaceId, account, draft.BookedOn, draft.AmountKopecks);
        return await query.ExecuteScalarAsync(cancellation) is not null;
    }

    internal static async Task LinkAsync(NpgsqlTransaction transaction, ReceiptSource source, Guid paymentSpace, Guid account,
        Guid operation, string? assignment, CancellationToken cancellation)
    {
        await using var link = Command(transaction, """
            WITH linked AS (
                INSERT INTO receipts.payments(draft_id, fiscal_key, payment_space_id, operation_id, assignment)
                VALUES ($1, $2, $3, $4, $5::jsonb) RETURNING draft_id
            )
            UPDATE receipts.drafts SET state = 'posted', account_id = CASE WHEN space_id = $3 THEN $6::uuid ELSE NULL END
            WHERE id IN (SELECT draft_id FROM linked)
            """, source.Id, source.FiscalKey, paymentSpace, operation, assignment, account);
        await link.ExecuteNonQueryAsync(cancellation);
        await using var catalog = Command(transaction, """
            INSERT INTO receipts.product_history(draft_id, row_index, space_id, booked_on, product_key)
            SELECT d.id, (item.position - 1)::integer, d.space_id, d.booked_on, item.key
            FROM receipts.drafts d CROSS JOIN LATERAL unnest($2::text[]) WITH ORDINALITY AS item(key, position)
            WHERE d.id = $1
            """, source.Id, source.Draft.Items!.Select(item => SharedPurchases.ProductKey(item.Name)).ToArray());
        await catalog.ExecuteNonQueryAsync(cancellation);
    }

    internal static async Task SavePersonalAsync(NpgsqlTransaction transaction, ReceiptSource source, Guid spaceId, Guid actor,
        ReceiptAllocation[] rows, bool remember, CancellationToken cancellation)
    {
        foreach (var row in rows)
        {
            var item = source.Draft.Items![row.Row];
            var key = SharedPurchases.ProductKey(item.Name);
            await using var save = Command(transaction, """
                INSERT INTO receipts.personal_items(draft_id, row_index, space_id, product_key, category, budget_id, amount_kopecks)
                VALUES ($1, $2, $3, $4, $5::text, $6::uuid, $7)
                """, source.Id, row.Row, spaceId, key, row.Category, row.BudgetId, item.TotalKopecks);
            await save.ExecuteNonQueryAsync(cancellation);
            if (!remember) continue;
            await using var rule = Command(transaction, """
                INSERT INTO budgets.purchase_rules(space_id, user_id, product_key, family, category, budget_id)
                VALUES ($1, $2, $3, false, $4::text, $5::uuid)
                ON CONFLICT (space_id, user_id, product_key) DO UPDATE
                SET category = EXCLUDED.category, budget_id = EXCLUDED.budget_id
                """, spaceId, actor, key, row.Category, row.BudgetId);
            await rule.ExecuteNonQueryAsync(cancellation);
        }
    }

    private static async Task<IResult> MatchesAsync(Guid spaceId, Guid id, Guid accountId, Guid? familyId,
        ClaimsPrincipal principal, NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (accountId == Guid.Empty || familyId == Guid.Empty) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        Guid? editor = null;
        if (familyId is Guid family)
        {
            if (await FamilyEndpoints.AccessAsync(transaction, family, actor, cancellation)
                is not { Mode: "bank", Role: not "observer" } access) return Results.NotFound();
            if (!access.Manages) editor = actor;
        }
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        if (await LoadAsync(transaction, spaceId, id, cancellation) is not { } source) return Results.NotFound();
        await using var account = Command(transaction, "SELECT 1 FROM ledger.accounts WHERE space_id = $1 AND id = $2",
            familyId ?? spaceId, accountId);
        if (await account.ExecuteScalarAsync(cancellation) is null) return Results.NotFound();
        var target = familyId ?? spaceId;
        var candidates = await CandidatesAsync(transaction, target, accountId, source.Draft, cancellation, editor: editor);
        return Results.Ok(new { candidates, requiresChoice = candidates.Count != 0 ||
            await HasSimilarPaymentAsync(transaction, target, accountId, source.Draft, cancellation) });
    }

    private static async Task<IResult> RulesAsync(Guid spaceId, ClaimsPrincipal principal, NpgsqlDataSource data,
        CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT product_key, category, budget_id FROM budgets.purchase_rules WHERE space_id = $1 AND user_id = $2
            """, spaceId, actor);
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        var rules = new List<object>();
        while (await rows.ReadAsync(cancellation))
            rules.Add(new { productKey = rows.GetString(0), category = NullableText(rows, 1), budgetId = NullableId(rows, 2) });
        return Results.Ok(rules);
    }

    private static async Task<IResult> ProductHistoryAsync(Guid spaceId, string? name, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (name?.Trim() is not { Length: > 0 and <= 240 }) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT d.id, h.booked_on, d.items->h.row_index, d.operation_type,
                EXISTS (SELECT 1 FROM ledger.operations undo WHERE undo.space_id = p.payment_space_id AND undo.reverses_id = p.operation_id)
            FROM receipts.product_history h JOIN receipts.drafts d ON d.id = h.draft_id
            LEFT JOIN receipts.payments p ON p.draft_id = h.draft_id
            WHERE h.space_id = $1 AND h.product_key = $2
            ORDER BY h.booked_on DESC, h.draft_id, h.row_index LIMIT 30
            """, spaceId, SharedPurchases.ProductKey(name));
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        var matches = new List<object>();
        while (await rows.ReadAsync(cancellation))
            matches.Add(new { id = rows.GetGuid(0), bookedOn = rows.GetFieldValue<DateOnly>(1), operationType = rows.GetInt32(3),
                reversed = rows.GetBoolean(4),
                item = JsonSerializer.Deserialize<ReceiptItem>(rows.GetString(2), ReceiptEndpoints.Json) });
        return Results.Ok(matches);
    }
}
