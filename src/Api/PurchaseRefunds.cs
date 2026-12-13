using System.Security.Claims;
using System.Text.Json;
using Npgsql;
using static LedgerStore;

internal sealed record PurchaseRefund(Guid Id, Guid PurchaseId, int Row, Guid? MemberId,
    decimal Quantity, long AmountKopecks, DateOnly BookedOn);

internal static partial class SharedPurchases
{
    private static async Task<IResult> RefundAsync(Guid spaceId, PurchaseRefund input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.Id == Guid.Empty || input.PurchaseId == Guid.Empty || input.MemberId == Guid.Empty || input.Row < 0 ||
            !ValidQuantity(input.Quantity) || input.AmountKopecks <= 0 || input.BookedOn == default ||
            input.BookedOn > FamilyMoney.Today) return Results.BadRequest();

        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" } access)
            return Results.NotFound();

        var original = await ReadOriginalAsync(transaction, spaceId, input.PurchaseId, cancellation);
        if (original is null || original.Actor != actor && (!original.Purchase.PaidFromFamily || !access.Manages))
            return Results.NotFound();
        if (input.BookedOn < original.Purchase.BookedOn || Allocate(original.Purchase) is not { } view ||
            input.Row >= view.Lines.Length) return Results.BadRequest();
        var line = view.Lines[input.Row];
        var partIndex = Array.FindIndex(line.Parts, p => p.MemberId == input.MemberId);
        if (partIndex < 0) return Results.BadRequest();
        var part = line.Parts[partIndex];
        var json = JsonSerializer.Serialize(input, Json);
        await using var replay = Command(transaction, """
            SELECT actor_id = $3 AND definition = $4::jsonb FROM budgets.shared_purchase_refunds WHERE space_id = $1 AND id = $2
            """, spaceId, input.Id, actor, json);
        if (await replay.ExecuteScalarAsync(cancellation) is bool matches)
            return matches ? Results.Ok(new { input.Id }) : Results.Conflict();
        if (await FamilyMoney.IsClosedAsync(transaction, spaceId, input.BookedOn, cancellation)) return Results.Conflict();

        await using (var prior = Command(transaction, """
            SELECT COALESCE(sum(quantity), 0), COALESCE(sum(amount_kopecks), 0) FROM budgets.shared_purchase_refunds
            WHERE space_id = $1 AND purchase_id = $2 AND row_index = $3 AND part_index = $4
            """, spaceId, input.PurchaseId, input.Row, partIndex))
        await using (var row = await prior.ExecuteReaderAsync(cancellation))
        {
            await row.ReadAsync(cancellation);
            if (row.GetDecimal(0) + input.Quantity > part.Quantity || row.GetDecimal(1) + input.AmountKopecks > part.AmountKopecks)
                return Results.Conflict(new { code = "refund_exceeds_purchase_part" });
        }

        var paymentSpace = original.Purchase.PaidFromFamily ? spaceId : await LockPersonalAsync(transaction, actor, cancellation);
        var familyAmount = input.MemberId is null ? input.AmountKopecks : 0;
        try
        {
            await InsertAsync(transaction, paymentSpace, input.Id, actor,
                new("family-movement", input.AmountKopecks, original.Purchase.AccountId, null, "family",
                    input.BookedOn, null, null), cancellation);
            await using var add = Command(transaction, """
                INSERT INTO budgets.shared_purchase_refunds(space_id, id, purchase_id, payment_space_id,
                    actor_id, booked_on, family_kopecks, budget_id, row_index, part_index, quantity, amount_kopecks, definition)
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8::uuid, $9, $10, $11, $12, $13::jsonb)
                """, spaceId, input.Id, input.PurchaseId, paymentSpace, actor, input.BookedOn, familyAmount,
                familyAmount == 0 ? null : line.BudgetId, input.Row, partIndex, input.Quantity, input.AmountKopecks, json);
            await add.ExecuteNonQueryAsync(cancellation);

            if (original.Purchase.PaidFromFamily && input.MemberId is Guid member)
                await AdjustDebtAsync(transaction, spaceId, input.PurchaseId, member, "to_family", "from_family",
                    input.AmountKopecks, cancellation);
            if (!original.Purchase.PaidFromFamily && input.MemberId is null)
                await AdjustDebtAsync(transaction, spaceId, input.PurchaseId, original.Actor, "from_family", "to_family",
                    input.AmountKopecks, cancellation);
            await transaction.CommitAsync(cancellation);
            return Results.Json(new { input.Id }, statusCode: 201);
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.UniqueViolation
            or PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "refund_conflict" });
        }
    }

    private static async Task<(SharedPurchase Purchase, Guid Actor)?> LookupOriginalAsync(
        NpgsqlTransaction transaction, Guid spaceId, Guid purchaseId, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT definition, actor_id FROM budgets.shared_purchases WHERE space_id = $1 AND id = $2
            """, spaceId, purchaseId);
        await using var row = await query.ExecuteReaderAsync(cancellation);
        return await row.ReadAsync(cancellation)
            ? (JsonSerializer.Deserialize<SharedPurchase>(row.GetString(0), Json)!, row.GetGuid(1))
            : null;
    }

    private sealed record Original(SharedPurchase Purchase, Guid Actor);

    private static async Task<Original?> ReadOriginalAsync(NpgsqlTransaction transaction, Guid spaceId, Guid purchaseId,
        CancellationToken cancellation) =>
        await LookupOriginalAsync(transaction, spaceId, purchaseId, cancellation) is { } original
            ? new(original.Purchase, original.Actor) : null;

    private static async Task AdjustDebtAsync(NpgsqlTransaction transaction, Guid spaceId, Guid purchaseId, Guid member,
        string direction, string reverse, long refund, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT remaining_kopecks FROM budgets.purchase_obligations
            WHERE space_id = $1 AND purchase_id = $2 AND member_id = $3 AND direction = $4
            """, spaceId, purchaseId, member, direction);
        var remaining = (long?)await query.ExecuteScalarAsync(cancellation) ?? 0;
        if (remaining > 0)
        {
            await using var reduce = Command(transaction, """
                UPDATE budgets.purchase_obligations SET remaining_kopecks = GREATEST(0, remaining_kopecks - $5)
                WHERE space_id = $1 AND purchase_id = $2 AND member_id = $3 AND direction = $4
                """, spaceId, purchaseId, member, direction, refund);
            await reduce.ExecuteNonQueryAsync(cancellation);
        }
        if (refund <= remaining) return;
        await using var increase = Command(transaction, """
            INSERT INTO budgets.purchase_obligations(space_id, purchase_id, member_id, direction, original_kopecks, remaining_kopecks)
            VALUES ($1, $2, $3, $4, $5, $5)
            ON CONFLICT (space_id, purchase_id, member_id, direction) DO UPDATE SET
                original_kopecks = budgets.purchase_obligations.original_kopecks + EXCLUDED.original_kopecks,
                remaining_kopecks = budgets.purchase_obligations.remaining_kopecks + EXCLUDED.remaining_kopecks
            """, spaceId, purchaseId, member, reverse, refund - remaining);
        await increase.ExecuteNonQueryAsync(cancellation);
    }
}
