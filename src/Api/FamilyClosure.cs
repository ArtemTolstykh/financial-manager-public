using System.Security.Claims;
using System.Text.Json;
using System.Text.Json.Serialization;
using Npgsql;
using static LedgerStore;

internal sealed record FamilyPayout(Guid MemberId,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long AmountKopecks);
internal sealed record FamilyClosure(Guid Id, DateOnly Month, string? Action, FamilyPayout[]? Payouts);
internal sealed record FamilyClosureApproval(Guid? AccountId);
internal sealed record FamilyClosureConfirmation(bool Confirmed);

internal static partial class FamilyMoney
{
    private static async Task<IResult> ProposeClosureAsync(Guid spaceId, FamilyClosure input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.Id == Guid.Empty || input.Month.Year < 1900 || input.Month.Day != 1 || input.Month >= Month(Today) ||
            input.Payouts is not { Length: <= 5 } payouts || input.Action is not ("carry" or "distribute") ||
            (input.Action == "carry") != (payouts.Length == 0) || payouts.Any(p => p is null || p.AmountKopecks <= 0) ||
            payouts.Select(p => p.MemberId).Distinct().Count() != payouts.Length)
            return Results.BadRequest();

        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Manages: true } access)
            return Results.NotFound();
        if (await IsClosedAsync(transaction, spaceId, input.Month, cancellation)) return Results.Conflict();
        var members = await FamilyEndpoints.ListMembersAsync(transaction, spaceId, cancellation);
        if (payouts.Any(p => !members.Exists(m => m.Id == p.MemberId && m.Role != "observer"))) return Results.BadRequest();
        var monthBalance = await HistoricalBalanceAsync(transaction, spaceId, input.Month.AddMonths(1), cancellation);
        if (monthBalance > long.MaxValue) return Results.Conflict();
        var amount = (long)Math.Max(0, monthBalance);
        if (payouts.Sum(p => (decimal)p.AmountKopecks) > amount) return Results.Conflict();
        if (access.Mode == "virtual" && !await MatchesCustodyAsync(transaction, spaceId, payouts, cancellation))
            return Results.Conflict(new { code = "payout_exceeds_custody" });

        await using var save = Command(transaction, """
            INSERT INTO budgets.family_closures(space_id, id, month, actor_id, amount_kopecks, disposition)
            VALUES ($1, $2, $3, $4, $5, $6::jsonb) ON CONFLICT DO NOTHING
            """, spaceId, input.Id, input.Month, actor, amount, JsonSerializer.Serialize(input));
        if (await save.ExecuteNonQueryAsync(cancellation) == 0) return Results.Conflict();
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { input.Id });
    }

    private static async Task<IResult> ReadClosuresAsync(Guid spaceId, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, MobileIdentity.UserId(principal), cancellation) is null)
            return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT c.disposition, c.amount_kopecks, c.closed_at IS NOT NULL,
                ARRAY(SELECT v.user_id FROM budgets.family_close_votes v WHERE v.space_id = c.space_id AND v.closure_id = c.id)
            FROM budgets.family_closures c WHERE c.space_id = $1 AND
                (c.closed_at IS NOT NULL OR NOT EXISTS (
                    SELECT 1 FROM budgets.family_closures other
                    WHERE other.space_id = c.space_id AND other.month = c.month AND other.closed_at IS NOT NULL))
            ORDER BY c.month DESC, c.created_at DESC LIMIT 50
            """, spaceId);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        var closures = new List<object>();
        while (await reader.ReadAsync(cancellation))
            closures.Add(new { plan = JsonSerializer.Deserialize<FamilyClosure>(reader.GetString(0)),
                amountKopecks = reader.GetInt64(1), closed = reader.GetBoolean(2), approved = reader.GetFieldValue<Guid[]>(3) });
        return Results.Ok(closures);
    }

    private static async Task<IResult> ApproveClosureAsync(Guid spaceId, Guid id, FamilyClosureApproval input,
        ClaimsPrincipal principal, NpgsqlDataSource data, CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" } access)
            return Results.NotFound();
        var stored = await ReadClosureAsync(transaction, spaceId, id, cancellation);
        if (stored is null) return Results.NotFound();
        if (stored.Closed || await IsClosedAsync(transaction, spaceId, stored.Plan.Month, cancellation)) return Results.Conflict();
        var bankRecipient = access.Mode == "bank" && stored.Plan.Payouts!.Any(p => p.MemberId == actor);
        if (bankRecipient != (input.AccountId != null)) return Results.BadRequest();
        if (bankRecipient)
        {
            await using var account = Command(transaction, """
                SELECT 1 FROM identity.spaces s JOIN ledger.accounts a ON a.space_id = s.id
                WHERE s.kind = 'personal' AND s.owner_id = $1 AND a.id = $2
                """, actor, input.AccountId);
            if (await account.ExecuteScalarAsync(cancellation) is null) return Results.NotFound();
        }
        await using var vote = Command(transaction, """
            INSERT INTO budgets.family_close_votes(space_id, closure_id, user_id, account_id) VALUES ($1, $2, $3, $4::uuid)
            ON CONFLICT (space_id, closure_id, user_id) DO UPDATE SET account_id = EXCLUDED.account_id
            """, spaceId, id, actor, input.AccountId);
        await vote.ExecuteNonQueryAsync(cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { id });
    }

    private static async Task<IResult> ConfirmClosureAsync(Guid spaceId, Guid id, FamilyClosureConfirmation input,
        ClaimsPrincipal principal, NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (!input.Confirmed) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Manages: true } access)
            return Results.NotFound();
        var stored = await ReadClosureAsync(transaction, spaceId, id, cancellation);
        if (stored is null) return Results.NotFound();
        if (stored.Closed) return Results.Ok(new { id });
        if (await IsClosedAsync(transaction, spaceId, stored.Plan.Month, cancellation)) return Results.Conflict();
        var members = await FamilyEndpoints.ListMembersAsync(transaction, spaceId, cancellation);
        var voters = members.Where(m => m.Role != "observer").Select(m => m.Id).ToHashSet();
        var approvals = new Dictionary<Guid, Guid?>();
        await using (var votes = Command(transaction, """
            SELECT user_id, account_id FROM budgets.family_close_votes WHERE space_id = $1 AND closure_id = $2
            """, spaceId, id))
        await using (var reader = await votes.ExecuteReaderAsync(cancellation))
            while (await reader.ReadAsync(cancellation)) approvals.Add(reader.GetGuid(0), NullableId(reader, 1));
        if (!voters.SetEquals(approvals.Keys) || stored.Plan.Payouts!.Any(p => !voters.Contains(p.MemberId)))
            return Results.Conflict(new { code = "family_closure_needs_approval" });

        var nextMonth = stored.Plan.Month.AddMonths(1);
        if (stored.Amount != Math.Max(0, await HistoricalBalanceAsync(transaction, spaceId, nextMonth, cancellation)))
            return Results.Conflict(new { code = "family_closure_balance_changed" });
        // Payouts are booked on the day they actually happen. Closing a historical month cannot fund a payout twice.
        var payouts = stored.Plan.Payouts!;
        if (payouts.Length > 0 && (await IsClosedAsync(transaction, spaceId, Today, cancellation) ||
            payouts.Sum(p => (decimal)p.AmountKopecks) > await MainBalanceAsync(transaction, spaceId, cancellation)))
            return Results.Conflict(new { code = "family_payout_funds_unavailable" });
        if (access.Mode == "virtual" && !await MatchesCustodyAsync(transaction, spaceId, payouts, cancellation))
            return Results.Conflict(new { code = "payout_exceeds_custody" });

        try
        {
            foreach (var payout in payouts.OrderBy(p => p.MemberId))
            {
                if (access.Mode == "bank")
                {
                    if (approvals[payout.MemberId] is not Guid accountId) return Results.Conflict();
                    await using var personal = Command(transaction, """
                        SELECT id FROM identity.spaces WHERE kind = 'personal' AND owner_id = $1 FOR UPDATE
                        """, payout.MemberId);
                    if (await personal.ExecuteScalarAsync(cancellation) is not Guid personalId) return Results.Conflict();
                    var operationId = Guid.NewGuid();
                    await InsertAsync(transaction, personalId, operationId, payout.MemberId,
                        Entry(accountId, payout.AmountKopecks, true, Today), cancellation);
                    await RecordMovementAsync(transaction, spaceId, operationId, payout.MemberId, personalId, accountId,
                        "payout", payout.AmountKopecks, false, Today, cancellation);
                }
                else
                {
                    await ReleasePayoutAsync(transaction, spaceId, payout, cancellation);
                }
            }
            await using var confirm = Command(transaction, """
                UPDATE budgets.family_closures SET closed_at = now() WHERE space_id = $1 AND id = $2
                """, spaceId, id);
            await confirm.ExecuteNonQueryAsync(cancellation);
            await transaction.CommitAsync(cancellation);
            return Results.Ok(new { id });
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "family_payout_conflict" });
        }
    }

    private static async Task ReleasePayoutAsync(NpgsqlTransaction transaction, Guid spaceId, FamilyPayout payout,
        CancellationToken cancellation)
    {
        var reserves = new List<(Guid Space, Guid Account, long Amount)>();
        await using (var query = Command(transaction, """
            SELECT personal_space_id, account_id, amount_kopecks FROM budgets.family_custody
            WHERE space_id = $1 AND user_id = $2 AND amount_kopecks > 0 ORDER BY account_id
            """, spaceId, payout.MemberId))
        await using (var reader = await query.ExecuteReaderAsync(cancellation))
            while (await reader.ReadAsync(cancellation)) reserves.Add((reader.GetGuid(0), reader.GetGuid(1), reader.GetInt64(2)));
        var left = payout.AmountKopecks;
        foreach (var reserve in reserves)
        {
            var part = Math.Min(left, reserve.Amount);
            await using var release = Command(transaction, """
                UPDATE budgets.family_custody SET amount_kopecks = amount_kopecks - $4
                WHERE space_id = $1 AND personal_space_id = $2 AND account_id = $3
                """, spaceId, reserve.Space, reserve.Account, part);
            await release.ExecuteNonQueryAsync(cancellation);
            await RecordMovementAsync(transaction, spaceId, Guid.NewGuid(), payout.MemberId, reserve.Space, reserve.Account,
                "payout", part, false, Today, cancellation);
            left -= part;
            if (left == 0) break;
        }
    }

    private static async Task<bool> MatchesCustodyAsync(NpgsqlTransaction transaction, Guid spaceId, FamilyPayout[] payouts,
        CancellationToken cancellation)
    {
        foreach (var payout in payouts)
        {
            await using var held = Command(transaction, """
                SELECT COALESCE(sum(amount_kopecks), 0) FROM budgets.family_custody WHERE space_id = $1 AND user_id = $2
                """, spaceId, payout.MemberId);
            if ((decimal)(await held.ExecuteScalarAsync(cancellation))! < payout.AmountKopecks) return false;
        }
        return true;
    }

    private sealed record StoredClosure(FamilyClosure Plan, long Amount, bool Closed);

    private static async Task<StoredClosure?> ReadClosureAsync(
        NpgsqlTransaction transaction, Guid spaceId, Guid id, CancellationToken cancellation)
    {
        await using var select = Command(transaction, """
            SELECT disposition, amount_kopecks, closed_at IS NOT NULL FROM budgets.family_closures
            WHERE space_id = $1 AND id = $2
            """, spaceId, id);
        await using var reader = await select.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation)
            ? new(JsonSerializer.Deserialize<FamilyClosure>(reader.GetString(0))!, reader.GetInt64(1), reader.GetBoolean(2))
            : null;
    }

    private static async Task<decimal> HistoricalBalanceAsync(NpgsqlTransaction transaction, Guid spaceId, DateOnly until,
        CancellationToken cancellation)
    {
        await using var balance = Command(transaction, """
            SELECT COALESCE(sum(p.amount_kopecks), 0) FROM ledger.postings p
            JOIN ledger.operations o ON o.space_id = p.space_id AND o.id = p.operation_id
            WHERE p.space_id = $1 AND p.account_id IS NOT NULL AND o.booked_on < $2
            """, spaceId, until);
        return (decimal)(await balance.ExecuteScalarAsync(cancellation))!;
    }

    private static async Task<decimal> MainBalanceAsync(NpgsqlTransaction transaction, Guid spaceId, CancellationToken cancellation)
    {
        await using var balance = Command(transaction, """
            SELECT a.balance_kopecks - COALESCE((SELECT sum(d.remaining_kopecks) FROM budgets.purchase_obligations d
                WHERE d.space_id = $1 AND d.direction = 'from_family'), 0)
            FROM ledger.accounts a WHERE a.space_id = $1 AND a.id = $1
            """, spaceId);
        return (decimal)(await balance.ExecuteScalarAsync(cancellation))!;
    }
}
