using System.Security.Claims;
using Npgsql;
using static LedgerStore;

internal static partial class FamilyMoney
{
    private sealed record OriginalMovement(Guid Contributor, Guid PersonalSpace, Guid Account, string Kind,
        long Amount, DateOnly BookedOn, Guid? Budget, bool Incoming);

    private static async Task<IResult> ReverseMovementAsync(Guid spaceId, FamilyMovementReversal input,
        ClaimsPrincipal principal, NpgsqlDataSource data, CancellationToken cancellation)
    {
        var reason = input.Reason?.Trim();
        if (input.Id == Guid.Empty || input.ReversesId == Guid.Empty || input.Id == input.ReversesId ||
            input.BookedOn == default || input.BookedOn > Today ||
            reason is not { Length: > 0 and <= 240 } || reason.Contains('\0')) return Results.BadRequest();

        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" } access)
            return Results.NotFound();
        var original = await ReadOriginalMovementAsync(transaction, spaceId, input.ReversesId, cancellation);
        if (original is null || (!access.Manages && original.Contributor != actor)) return Results.NotFound();
        if (input.BookedOn < original.BookedOn) return Results.BadRequest();

        await using var replay = Command(transaction, """
            SELECT o.actor_id = $3 AND o.reverses_id = $4 AND o.booked_on = $5 AND o.reason = $6
            FROM budgets.family_movements m JOIN ledger.operations o USING (space_id, id)
            WHERE m.space_id = $1 AND m.id = $2
            """, spaceId, input.Id, actor, input.ReversesId, input.BookedOn, reason);
        if (await replay.ExecuteScalarAsync(cancellation) is bool matches)
            return matches ? Results.Ok(new { input.Id }) : Results.Conflict();
        if (await IsClosedAsync(transaction, spaceId, input.BookedOn, cancellation)) return Results.Conflict();
        await using var existing = Command(transaction, """
            SELECT 1 FROM ledger.operations WHERE space_id = $1 AND reverses_id = $2
            """, spaceId, input.ReversesId);
        if (await existing.ExecuteScalarAsync(cancellation) is not null) return Results.Conflict();

        await using var lockPersonal = Command(transaction, """
            SELECT 1 FROM identity.spaces WHERE id = $1 FOR UPDATE
            """, original.PersonalSpace);
        await lockPersonal.ExecuteScalarAsync(cancellation);
        var amount = original.Amount;
        try
        {
            if (access.Mode == "virtual")
            {
                if (original.Kind == "release")
                {
                    await using var query = Command(transaction, """
                        SELECT balance_kopecks FROM ledger.accounts WHERE space_id = $1 AND id = $2
                        """, original.PersonalSpace, original.Account);
                    var balance = (long)(await query.ExecuteScalarAsync(cancellation))!;
                    if (!await CanReserveAsync(transaction, original.PersonalSpace, original.Account, original.Contributor,
                            balance, amount, cancellation)) return Results.Conflict();
                }
                if (!await ChangeCustodyAsync(transaction, spaceId, original.PersonalSpace, original.Account,
                        original.Contributor, original.Incoming ? -amount : amount, cancellation)) return Results.Conflict();
            }
            else if (await MainBalanceAsync(transaction, spaceId, cancellation) < amount)
            {
                return Results.Conflict(new { code = "family_funds_unavailable" });
            }

            var counterpart = original.Kind == "spend" ? "expense" : "family";
            if (access.Mode == "bank" || original.Kind == "spend")
                await InsertAsync(transaction, original.PersonalSpace, input.Id, actor,
                    new("reversal", amount, original.Account, null, counterpart, input.BookedOn, input.ReversesId, reason),
                    cancellation);
            await InsertAsync(transaction, spaceId, input.Id, actor,
                new("reversal", amount, original.Incoming ? null : spaceId, original.Incoming ? spaceId : null,
                    counterpart, input.BookedOn, input.ReversesId, reason, BudgetId: original.Budget),
                cancellation);
            await MarkMovementAsync(transaction, spaceId, input.Id, original.Contributor, original.PersonalSpace,
                original.Account, original.Kind, cancellation);
            await transaction.CommitAsync(cancellation);
            return Results.Json(new { input.Id }, statusCode: 201);
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.UniqueViolation
            or PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "family_movement_conflict" });
        }
    }

    private static async Task<OriginalMovement?> ReadOriginalMovementAsync(NpgsqlTransaction transaction, Guid spaceId,
        Guid id, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT m.actor_id, m.personal_space_id, m.account_id, m.kind, o.amount_kopecks, o.booked_on,
                   o.budget_id, o.debit_account_id IS NOT NULL
            FROM budgets.family_movements m JOIN ledger.operations o USING (space_id, id)
            WHERE m.space_id = $1 AND m.id = $2 AND m.kind <> 'payout' AND o.reverses_id IS NULL
            """, spaceId, id);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation)
            ? new(reader.GetGuid(0), reader.GetGuid(1), reader.GetGuid(2), reader.GetString(3),
                reader.GetInt64(4), reader.GetFieldValue<DateOnly>(5), NullableId(reader, 6), reader.GetBoolean(7))
            : null;
    }
}
