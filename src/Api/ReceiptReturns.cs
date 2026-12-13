using System.Security.Claims;
using System.Text.Json;
using Npgsql;
using static LedgerStore;

internal sealed record ReceiptReturn(Guid OriginalId);

internal static class ReceiptReturns
{
    public static async Task<IResult> OriginalsAsync(Guid spaceId, Guid id, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, MobileIdentity.UserId(principal), cancellation))
            return Results.NotFound();
        if (await ReceiptItems.LoadAsync(transaction, spaceId, id, cancellation) is not { Draft: { OperationType: 2, State: "ready" } } refund)
            return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT d.id, d.booked_on, d.amount_kopecks, d.items
            FROM receipts.drafts d JOIN receipts.payments p ON p.draft_id = d.id
            JOIN ledger.operations o ON o.space_id = p.payment_space_id AND o.id = p.operation_id
            WHERE d.space_id = $1 AND p.payment_space_id = $1 AND d.operation_type = 1 AND d.state = 'posted'
                AND d.booked_on <= $2 AND d.amount_kopecks >= $3 AND o.kind = 'expense'
                AND NOT EXISTS (SELECT 1 FROM ledger.operations undo WHERE undo.space_id = o.space_id AND undo.reverses_id = o.id)
                AND NOT EXISTS (SELECT 1 FROM budgets.shared_purchases s WHERE s.payment_space_id = o.space_id AND s.id = o.id)
            ORDER BY d.booked_on DESC, d.id
            """, spaceId, refund.Draft.BookedOn, refund.Draft.AmountKopecks);
        var choices = new List<object>();
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        while (choices.Count < 30 && await rows.ReadAsync(cancellation))
            if (Fits(Decode(rows.GetString(3)), refund.Draft.Items!))
                choices.Add(new { id = rows.GetGuid(0), bookedOn = rows.GetFieldValue<DateOnly>(1), amountKopecks = rows.GetInt64(2) });
        return Results.Ok(choices);
    }

    public static async Task<IResult> RecordAsync(Guid spaceId, Guid id, ReceiptReturn input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (id == input.OriginalId || input.OriginalId == Guid.Empty) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        if (await ReceiptItems.LoadAsync(transaction, spaceId, id, cancellation) is not { Draft.OperationType: 2 } refund)
            return Results.NotFound();
        await using var replay = Command(transaction, "SELECT original_id FROM receipts.refunds WHERE refund_id = $1", id);
        if (await replay.ExecuteScalarAsync(cancellation) is Guid prior)
            return prior == input.OriginalId ? Results.Ok(refund.Draft) : Results.Conflict();
        if (refund.Draft.State != "ready" || refund.Draft.Items is not { } returned) return Results.Conflict();
        if (await ReceiptItems.LoadAsync(transaction, spaceId, input.OriginalId, cancellation)
            is not { Draft: { OperationType: 1, State: "posted", Items: { } bought, AccountId: Guid account }, PaymentSpace: var target,
                Operation: Guid payment } original || target != spaceId || refund.Draft.BookedOn < original.Draft.BookedOn)
            return Results.NotFound();
        await using var expense = Command(transaction, """
            SELECT budget_id FROM ledger.operations o WHERE o.space_id = $1 AND o.id = $2 AND o.kind = 'expense'
            AND NOT EXISTS (SELECT 1 FROM ledger.operations undo WHERE undo.space_id = o.space_id AND undo.reverses_id = o.id)
            AND NOT EXISTS (SELECT 1 FROM budgets.shared_purchases s WHERE s.payment_space_id = o.space_id AND s.id = o.id)
            """, spaceId, payment);
        var paymentBudget = await expense.ExecuteScalarAsync(cancellation);
        if (paymentBudget is null) return Results.Conflict();

        await using var earlier = Command(transaction, """
            SELECT d.items FROM receipts.refunds r JOIN receipts.drafts d ON d.id = r.refund_id WHERE r.original_id = $1
            """, original.Id);
        var all = new List<ReceiptItem>(returned);
        await using (var rows = await earlier.ExecuteReaderAsync(cancellation))
            while (await rows.ReadAsync(cancellation)) all.AddRange(Decode(rows.GetString(0)));
        if (!Fits(bought, all)) return Results.Conflict(new { code = "refund_exceeds_purchase" });

        await using var query = Command(transaction, """
            SELECT product_key, category, budget_id FROM receipts.personal_items WHERE draft_id = $1
            """, original.Id);
        var assigned = new Dictionary<string, List<(string? Category, Guid? Budget)>>();
        await using (var rows = await query.ExecuteReaderAsync(cancellation))
            while (await rows.ReadAsync(cancellation))
            {
                var name = rows.GetString(0);
                if (!assigned.TryGetValue(name, out var saved)) assigned[name] = saved = [];
                saved.Add((NullableText(rows, 1), NullableId(rows, 2)));
            }
        var allocations = new List<ReceiptAllocation>();
        var overridesBudget = assigned.Values.SelectMany(items => items).Any(item => item.Budget != null);
        foreach (var (item, index) in returned.Select((item, index) => (item, index)))
        {
            var key = SharedPurchases.ProductKey(item.Name);
            if (!overridesBudget && paymentBudget is Guid budget)
            {
                allocations.Add(new(index, null, budget));
                continue;
            }
            if (assigned.TryGetValue(key, out var values))
            {
                var distinct = values.Distinct().ToArray();
                if (distinct.Length != 1 || values.Count != bought.Count(i => SharedPurchases.ProductKey(i.Name) == key))
                    return Results.Conflict(new { code = "ambiguous_refund_budget" });
                allocations.Add(new(index, distinct[0].Category, distinct[0].Budget));
            }
        }
        try
        {
            await InsertAsync(transaction, spaceId, id, actor, new("family-movement", refund.Draft.AmountKopecks, account,
                null, "family", refund.Draft.BookedOn, null, null), cancellation);
            await ReceiptItems.LinkAsync(transaction, refund, spaceId, account, id, null, cancellation);
            await ReceiptItems.SavePersonalAsync(transaction, refund, spaceId, actor, allocations.ToArray(), false, cancellation);
            await using var link = Command(transaction, "INSERT INTO receipts.refunds(refund_id, original_id) VALUES ($1, $2)", id, original.Id);
            await link.ExecuteNonQueryAsync(cancellation);
            await transaction.CommitAsync(cancellation);
            return Results.Ok(refund.Draft with { State = "posted", AccountId = account });
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.UniqueViolation
            or PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation) { return Results.Conflict(); }
    }

    private static ReceiptItem[] Decode(string value) =>
        JsonSerializer.Deserialize<ReceiptItem[]>(value, ReceiptEndpoints.Json)!;

    private static bool Fits(IEnumerable<ReceiptItem> purchased, IEnumerable<ReceiptItem> returned)
    {
        var limits = purchased.GroupBy(i => SharedPurchases.ProductKey(i.Name)).ToDictionary(g => g.Key,
            g => (Quantity: g.Sum(i => i.Quantity), Amount: g.Sum(i => (decimal)i.TotalKopecks)));
        return returned.GroupBy(i => SharedPurchases.ProductKey(i.Name)).All(g => limits.TryGetValue(g.Key, out var maximum) &&
            g.Sum(i => i.Quantity) <= maximum.Quantity && g.Sum(i => (decimal)i.TotalKopecks) <= maximum.Amount);
    }
}
