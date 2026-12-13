using System.Security.Claims;
using System.Text.Json;
using Npgsql;
using static LedgerStore;

internal static partial class BankStatements
{
    private sealed record StoredRow(Guid Id, Guid Statement, Guid Account, DateOnly AccountOpened,
        DateTime Occurred, DateTime Posted, long Amount, string Kind, Guid? Operation, BankDecision? Decision);

    private static async Task<IResult> ConfirmAsync(Guid spaceId, Guid id, BankConfirmation input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.Rows is not { Length: > 0 and <= 2000 } items || items.Any(item => !ValidDecision(item)) ||
            items.Select(item => item.RowId).Distinct().Count() != items.Length) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        var entries = new List<object>();
        try
        {
            foreach (var item in items)
            {
                var row = await LoadRowAsync(transaction, spaceId, item.RowId, cancellation);
                if (row is null || row.Statement != id) return Results.NotFound();
                if (row.Decision is not null)
                {
                    if (row.Decision != item) return Conflict(row.Id, "decision_changed");
                    entries.Add(new { rowId = row.Id, operationId = row.Operation });
                    continue;
                }
                var date = DateOnly.FromDateTime(row.Occurred);
                if (item.Action is ("post" or "transfer") && date < row.AccountOpened)
                    return Conflict(row.Id, "before_opening_balance");
                Guid? operation = null;
                switch (item.Action)
                {
                    case "link":
                        if (!await IsExistingPaymentAsync(transaction, spaceId, row, item.OperationId, cancellation))
                            return Conflict(row.Id, "payment_match_changed");
                        operation = item.OperationId;
                        break;
                    case "post":
                        if (row.Kind == "internal_transfer") return Conflict(row.Id, "transfer_requires_both_accounts");
                        if (!item.Separate && await HasOverlapAsync(transaction, spaceId, row, cancellation))
                            return Conflict(row.Id, "payment_needs_review");
                        operation = row.Id;
                        var income = row.Amount > 0;
                        var kind = income ? "income" : "expense";
                        await InsertAsync(transaction, spaceId, row.Id, actor,
                            new(kind, Math.Abs(row.Amount), income ? row.Account : null, income ? null : row.Account, kind, date, null, null),
                            cancellation);
                        break;
                    case "transfer":
                        var other = await LoadRowAsync(transaction, spaceId, item.CounterRowId!.Value, cancellation);
                        if (other is null || !TransferPair(row, other)) return Conflict(row.Id, "transfer_match_changed");
                        if (!item.Separate && (await HasOverlapAsync(transaction, spaceId, row, cancellation)
                            || await HasOverlapAsync(transaction, spaceId, other, cancellation)))
                            return Conflict(row.Id, "payment_needs_review");
                        operation = row.Id;
                        var source = row.Amount < 0 ? row : other;
                        var target = row.Amount < 0 ? other : row;
                        var booked = DateOnly.FromDateTime(source.Occurred);
                        if (booked < source.AccountOpened || booked < target.AccountOpened)
                            return Conflict(row.Id, "before_opening_balance");
                        await InsertAsync(transaction, spaceId, row.Id, actor,
                            new("transfer", Math.Abs(row.Amount), target.Account, source.Account, null, booked, null, null),
                            cancellation);
                        await MarkAsync(transaction, spaceId, other.Id,
                            new(other.Id, "transfer", null, row.Id, item.Separate), operation, cancellation);
                        break;
                }
                await MarkAsync(transaction, spaceId, row.Id, item, operation, cancellation);
                entries.Add(new { rowId = row.Id, operationId = operation });
            }
            await transaction.CommitAsync(cancellation);
            return Results.Ok(entries);
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.UniqueViolation
            or PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "statement_application_conflict" });
        }
    }

    private static bool ValidDecision(BankDecision? item) =>
        item is { RowId: var id } && id != Guid.Empty && item.Action switch
        {
            "link" => item.OperationId is Guid operation && operation != Guid.Empty && item.CounterRowId is null && !item.Separate,
            "transfer" => item.CounterRowId is Guid row && row != Guid.Empty && row != id && item.OperationId is null,
            "post" => item.OperationId is null && item.CounterRowId is null,
            "skip" => item.OperationId is null && item.CounterRowId is null && !item.Separate,
            _ => false
        };

    private static bool TransferPair(StoredRow row, StoredRow other) =>
        row.Kind == "internal_transfer" && other.Kind == "internal_transfer" && row.Amount == -other.Amount &&
        row.Account != other.Account && other.Decision is null &&
        Math.Abs((row.Occurred - other.Occurred).TotalMinutes) <= 2;

    private static IResult Conflict(Guid rowId, string code) => Results.Conflict(new { rowId, code });

    private static async Task<StoredRow?> LoadRowAsync(NpgsqlTransaction transaction, Guid spaceId, Guid id, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT s.id, s.account_id, a.opened_on, r.occurred, r.posted, r.kopecks, r.kind, r.operation_id, r.decision
            FROM bank_import.rows r JOIN bank_import.statements s ON s.space_id = r.space_id AND s.id = r.statement_id
            JOIN ledger.accounts a ON a.space_id = s.space_id AND a.id = s.account_id
            WHERE r.space_id = $1 AND r.id = $2
            """, spaceId, id);
        await using var row = await query.ExecuteReaderAsync(cancellation);
        return await row.ReadAsync(cancellation) ? new(id, row.GetGuid(0), row.GetGuid(1), row.GetFieldValue<DateOnly>(2),
            row.GetDateTime(3), row.GetDateTime(4), row.GetInt64(5), row.GetString(6), NullableId(row, 7),
            row.IsDBNull(8) ? null : JsonSerializer.Deserialize<BankDecision>(row.GetString(8), Json)) : null;
    }

    private static async Task<bool> IsExistingPaymentAsync(NpgsqlTransaction transaction, Guid spaceId, StoredRow row,
        Guid? operation, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT 1 FROM ledger.operations o WHERE o.space_id = $1 AND ($6::uuid IS NULL OR o.id = $6)
            AND o.booked_on IN ($3, $4) AND o.amount_kopecks = abs($5)
            AND CASE WHEN $5 > 0 THEN o.debit_account_id = $2 ELSE o.credit_account_id = $2 END
            AND o.kind IN ('income','expense','transfer','family-movement','reversal')
            AND NOT EXISTS (SELECT 1 FROM ledger.operations u WHERE u.space_id = o.space_id AND u.reverses_id = o.id)
            AND NOT EXISTS (SELECT 1 FROM bank_import.rows used WHERE used.space_id = $1
                AND used.statement_id = $7 AND used.operation_id = o.id)
            LIMIT 1
            """, spaceId, row.Account, DateOnly.FromDateTime(row.Occurred), DateOnly.FromDateTime(row.Posted), row.Amount, operation,
            row.Statement);
        return await query.ExecuteScalarAsync(cancellation) is not null;
    }

    private static async Task<bool> HasOverlapAsync(NpgsqlTransaction transaction, Guid spaceId, StoredRow row,
        CancellationToken cancellation)
    {
        if (await IsExistingPaymentAsync(transaction, spaceId, row, null, cancellation)) return true;
        await using var query = Command(transaction, """
            SELECT 1 FROM bank_import.rows other JOIN bank_import.statements s ON s.space_id = other.space_id AND s.id = other.statement_id
            WHERE other.space_id = $1 AND s.account_id = $2 AND other.statement_id <> $3 AND other.kopecks = $4
                AND other.occurred::date = $5
                AND (other.operation_id IS NOT NULL OR (other.decision IS NULL AND s.created_at <=
                      (SELECT created_at FROM bank_import.statements WHERE space_id = $1 AND id = $3)))
            LIMIT 1
            """, spaceId, row.Account, row.Statement, row.Amount, DateOnly.FromDateTime(row.Occurred));
        return await query.ExecuteScalarAsync(cancellation) is not null;
    }

    private static async Task MarkAsync(NpgsqlTransaction transaction, Guid spaceId, Guid row, BankDecision item,
        Guid? operation, CancellationToken cancellation)
    {
        await using var update = Command(transaction, """
            UPDATE bank_import.rows SET operation_id = $3::uuid, decision = $4::jsonb
            WHERE space_id = $1 AND id = $2
            """, spaceId, row, operation, JsonSerializer.Serialize(item, Json));
        await update.ExecuteNonQueryAsync(cancellation);
    }
}
