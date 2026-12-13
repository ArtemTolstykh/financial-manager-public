using System.Data;
using System.Text.Json;
using System.Text.Json.Serialization;
using Npgsql;

internal sealed class LedgerStore(NpgsqlDataSource data)
{
    public async Task ApplySchemaAsync()
    {
        await using var connection = await data.OpenConnectionAsync();
        await using var transaction = await connection.BeginTransactionAsync();
        await ApplyResourceAsync(transaction, "ledger.sql");
        await ApplyResourceAsync(transaction, "ledger-reconciliation.sql");
        await ApplyResourceAsync(transaction, "budgets.sql");
        await ApplyResourceAsync(transaction, "family.sql");
        await ApplyResourceAsync(transaction, "receipts.sql");
        await ApplyResourceAsync(transaction, "receipt-items.sql");
        await ApplyResourceAsync(transaction, "mail-receipts.sql");
        await ApplyResourceAsync(transaction, "bank-statements.sql");
        await transaction.CommitAsync();
    }

    private static async Task ApplyResourceAsync(NpgsqlTransaction transaction, string resource)
    {
        await using var schema = typeof(LedgerStore).Assembly.GetManifestResourceStream(resource)!;
        using var reader = new StreamReader(schema);
        await using var command = Command(transaction, await reader.ReadToEndAsync());
        command.CommandTimeout = 30;
        await command.ExecuteNonQueryAsync();
    }

    public async Task<PersonalLedgerOverview?> ReadPersonalOverviewAsync(Guid spaceId, Guid actorId, CancellationToken cancellation)
    {
        var today = FamilyMoney.Today;
        var month = new DateOnly(today.Year, today.Month, 1);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(IsolationLevel.RepeatableRead, cancellation);
        await using var summary = Command(transaction, LedgerStatistics.ActivitySql + "\n" + """
            SELECT (SELECT count(*) FROM ledger.accounts WHERE space_id = s.id),
                   COALESCE(sum(a.income), 0), COALESCE(sum(a.expense), 0)
            FROM personal_scope s LEFT JOIN activity a ON a.space_id = s.id
            GROUP BY s.id
            """, spaceId, actorId, month, today);
        decimal income, expense;
        long count;
        await using (var row = await summary.ExecuteReaderAsync(cancellation))
        {
            if (!await row.ReadAsync(cancellation)) return null;
            count = row.GetInt64(0);
            income = row.GetDecimal(1);
            expense = row.GetDecimal(2);
        }
        var budgets = await BudgetStore.ReadOverviewAsync(transaction, spaceId, actorId, cancellation);
        if (budgets is null) return null;
        await using var journal = Command(transaction, JournalSql);
        var recent = await ReadJournalAsync(journal, spaceId, actorId, new(null, today, null, null, null, null), null, 5, cancellation);
        await transaction.CommitAsync(cancellation);
        return recent is null ? null : new(budgets.CapitalKopecks, budgets.AvailableToAllocateKopecks, count,
            income, expense, recent.Operations);
    }

    private const string JournalSql = """
            SELECT o.kind, o.amount_kopecks, o.debit_account_id, o.credit_account_id, o.counterpart, o.booked_on,
                   o.reverses_id, o.reason, o.actor_id, o.created_at, o.previous_balance_kopecks,
                   o.observed_balance_kopecks, o.comment, o.budget_id, o.category_id, o.income_plan, o.reversal_preview, o.id,
                   COALESCE(m.kind, CASE WHEN settlement.id IS NOT NULL THEN 'compensation'
                                        WHEN purchase.id IS NOT NULL THEN 'shared_purchase'
                                        WHEN o.kind = 'family-movement' AND (EXISTS (
                                            SELECT 1 FROM receipts.payments p JOIN receipts.refunds r ON r.refund_id = p.draft_id
                                            WHERE p.payment_space_id = o.space_id AND p.operation_id = o.id
                                        ) OR EXISTS (
                                            SELECT 1 FROM budgets.shared_purchase_refunds r
                                            WHERE r.payment_space_id = o.space_id AND r.id = o.id
                                        )) THEN 'purchase_refund' END),
                   EXISTS (SELECT 1 FROM ledger.operations undo WHERE undo.space_id = o.space_id AND undo.reverses_id = o.id)
            FROM identity.spaces AS s
            LEFT JOIN LATERAL (
                SELECT operation.*
                FROM ledger.operations AS operation
                WHERE operation.space_id = s.id
                  AND ($3::date IS NULL OR operation.booked_on >= $3)
                  AND ($4::date IS NULL OR operation.booked_on <= $4)
                  AND ($5::uuid IS NULL OR $5 IN (operation.debit_account_id, operation.credit_account_id))
                  AND ($6::text IS NULL OR operation.kind = $6)
                  AND ($7::date IS NULL OR (operation.booked_on, operation.created_at, operation.id) < ($7,
                    (SELECT anchor.created_at FROM ledger.operations anchor WHERE anchor.space_id = s.id
                        AND anchor.id = $8 AND anchor.booked_on = $7), $8::uuid))
                ORDER BY operation.booked_on DESC, operation.created_at DESC, operation.id DESC
                LIMIT $9
            ) AS o ON true
            LEFT JOIN budgets.family_movements m ON m.space_id = o.space_id AND m.id = o.id
            LEFT JOIN budgets.shared_purchases purchase ON purchase.space_id = o.space_id AND purchase.id = o.id
            LEFT JOIN budgets.purchase_settlements settlement ON settlement.space_id = o.space_id AND settlement.id = o.id
            WHERE s.id = $1 AND EXISTS (SELECT 1 FROM identity.space_access a WHERE a.space_id = s.id AND a.user_id = $2)
              AND ($5::uuid IS NULL OR EXISTS (SELECT 1 FROM ledger.accounts WHERE space_id = s.id AND id = $5))
            ORDER BY o.booked_on DESC, o.created_at DESC, o.id DESC
            """;

    public async Task<LedgerJournalPage?> ListOperationsAsync(Guid spaceId, Guid actorId, LedgerJournalQuery filters,
        LedgerCursor? cursor, int limit, CancellationToken cancellation)
    {
        await using var query = data.CreateCommand(JournalSql);
        return await ReadJournalAsync(query, spaceId, actorId, filters, cursor, limit, cancellation);
    }

    private static async Task<LedgerJournalPage?> ReadJournalAsync(NpgsqlCommand query, Guid spaceId, Guid actorId,
        LedgerJournalQuery filters, LedgerCursor? cursor, int limit, CancellationToken cancellation)
    {
        Bind(query, spaceId, actorId, filters.From, filters.To, filters.AccountId, filters.Kind,
            cursor?.BookedOn, cursor?.Id, limit + 1);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        if (!await reader.ReadAsync(cancellation))
        {
            return null;
        }

        var operations = new List<LedgerOperationReceipt>();
        do
        {
            if (!reader.IsDBNull(17))
            {
                operations.Add(ReadEntry(reader).ToReceipt(reader.GetGuid(17)) with
                {
                    FamilyMovement = NullableText(reader, 18),
                    IsReversed = reader.GetBoolean(19) ? true : null
                });
            }
        } while (await reader.ReadAsync(cancellation));

        string? nextCursor = null;
        if (operations.Count > limit)
        {
            var last = operations[limit - 1];
            nextCursor = new LedgerCursor(last.BookedOn, last.Id).ToString();
            operations.RemoveAt(limit);
        }

        return new("RUB", operations, nextCursor);
    }

    private const string ReconciliationSql = """
        SELECT a.balance_kopecks,
               COALESCE((SELECT sum(p.amount_kopecks) FROM ledger.postings AS p
                         WHERE p.space_id = a.space_id AND p.account_id = a.id), 0)
        FROM identity.spaces AS s
        JOIN ledger.accounts AS a ON a.space_id = s.id
        WHERE s.id = $1 AND EXISTS (SELECT 1 FROM identity.space_access a WHERE a.space_id = s.id AND a.user_id = $2) AND a.id = $3
        """;

    public async Task<LedgerReconciliationBalance?> ReadReconciliationAsync(Guid spaceId, Guid actorId, Guid accountId,
        CancellationToken cancellation)
    {
        await using var query = data.CreateCommand(ReconciliationSql);
        Bind(query, spaceId, actorId, accountId);
        return await ReadReconciliationAsync(query, cancellation);
    }

    public async Task<LedgerWrite<LedgerOperationReceipt>> ReconcileAsync(Guid spaceId, Guid actorId, Guid accountId,
        ReconcileLedgerAccount request, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(System.Data.IsolationLevel.ReadCommitted, cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation, "manage_bank"))
        {
            return new(404);
        }

        await using var query = Command(transaction, ReconciliationSql, spaceId, actorId, accountId);
        var balance = await ReadReconciliationAsync(query, cancellation);
        if (balance is null)
        {
            return new(404);
        }

        var details = new LedgerAdjustment(accountId, request.ExpectedBalanceKopecks!.Value,
            request.ActualBalanceKopecks!.Value, request.Comment);
        if (await FindEntryAsync(transaction, spaceId, request.Id, cancellation) is { } existing)
        {
            return existing.Entry.Adjustment == details && existing.Entry.BookedOn == request.BookedOn &&
                   existing.Entry.Reason == request.Reason
                ? new(200, existing.ToReceipt(request.Id))
                : new(409, Code: "ledger_id_conflict");
        }
        if (await FamilyMoney.IsClosedAsync(transaction, spaceId, request.BookedOn, cancellation))
            return new(409, Code: "family_month_closed");

        if (balance.BookBalanceKopecks != balance.JournalBalanceKopecks)
        {
            return new(409, Code: "ledger_balance_mismatch");
        }

        if (balance.BookBalanceKopecks != details.PreviousBalanceKopecks)
        {
            return new(409, Code: "ledger_stale_balance");
        }

        var difference = details.DifferenceKopecks;
        if (difference == 0)
        {
            return new(409, Code: "ledger_no_adjustment");
        }

        if (Math.Abs(difference) > long.MaxValue)
        {
            return new(409, Code: "ledger_balance_out_of_range");
        }

        var entry = new JournalEntry("adjustment", (long)Math.Abs(difference), difference > 0 ? accountId : null,
            difference < 0 ? accountId : null, "adjustment", request.BookedOn, null, request.Reason, details);
        var createdAt = await InsertAsync(transaction, spaceId, request.Id, actorId, entry, cancellation);
        await transaction.CommitAsync(cancellation);
        return new(201, new StoredEntry(entry, actorId, createdAt).ToReceipt(request.Id));
    }

    private static async Task<LedgerReconciliationBalance?> ReadReconciliationAsync(NpgsqlCommand query,
        CancellationToken cancellation)
    {
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation) ? new(reader.GetInt64(0), reader.GetDecimal(1)) : null;
    }

    public async Task<List<LedgerAccount>?> ListAccountsAsync(Guid spaceId, Guid actorId, CancellationToken cancellation)
    {
        await using var query = data.CreateCommand("""
            SELECT a.id, a.name, a.kind, a.opened_on, a.balance_kopecks
            FROM identity.spaces AS s
            LEFT JOIN ledger.accounts AS a ON a.space_id = s.id
            WHERE s.id = $1 AND EXISTS (SELECT 1 FROM identity.space_access a WHERE a.space_id = s.id AND a.user_id = $2)
            ORDER BY a.name, a.id
            """);
        query.Parameters.Add(new NpgsqlParameter<Guid> { TypedValue = spaceId });
        query.Parameters.Add(new NpgsqlParameter<Guid> { TypedValue = actorId });
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        if (!await reader.ReadAsync(cancellation))
        {
            return null;
        }

        var accounts = new List<LedgerAccount>();
        do
        {
            if (!reader.IsDBNull(0))
            {
                accounts.Add(new(reader.GetGuid(0), reader.GetString(1), reader.GetString(2),
                    reader.GetFieldValue<DateOnly>(3), reader.GetInt64(4)));
            }
        } while (await reader.ReadAsync(cancellation));

        return accounts;
    }

    public async Task<LedgerWrite<AccountOpeningReceipt>> CreateAccountAsync(Guid spaceId, Guid actorId,
        CreateLedgerAccount request, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(System.Data.IsolationLevel.ReadCommitted, cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation, "manage_bank"))
        {
            return new(404);
        }

        if (await FindOpeningAsync(transaction, spaceId, request.Id, cancellation) is { } existing)
        {
            return existing.Name == request.Name && existing.Kind == request.Kind &&
                   existing.OpenedOn == request.OpenedOn && existing.OpeningKopecks == request.OpeningKopecks
                ? new(200, existing)
                : new(409, Code: "ledger_id_conflict");
        }
        if (await FamilyMoney.IsClosedAsync(transaction, spaceId, request.OpenedOn, cancellation))
            return new(409, Code: "family_month_closed");

        var amount = request.OpeningKopecks!.Value;
        await using var insert = Command(transaction, """
            INSERT INTO ledger.accounts (space_id, id, name, kind, opened_on)
            VALUES ($1, $2, $3, $4, $5)
            """, spaceId, request.Id, request.Name, request.Kind, request.OpenedOn);
        await insert.ExecuteNonQueryAsync(cancellation);

        Guid? openingId = null;
        if (amount != 0)
        {
            openingId = Guid.NewGuid();
            var opening = new JournalEntry("opening", Math.Abs(amount), amount > 0 ? request.Id : null,
                amount < 0 ? request.Id : null, "equity", request.OpenedOn, null, null);
            await InsertAsync(transaction, spaceId, openingId.Value, actorId, opening, cancellation);
        }

        await transaction.CommitAsync(cancellation);
        return new(201, new AccountOpeningReceipt(request.Id, request.Name!, request.Kind!, request.OpenedOn, amount, openingId));
    }

    public async Task<LedgerWrite<ReversalImpact[]>> ReversalPreviewAsync(Guid spaceId, Guid actorId, Guid id,
        CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation)) return new(404);
        var source = await FindEntryAsync(transaction, spaceId, id, cancellation);
        if (source?.Entry.IncomePlan is not { } plan) return new(404);
        await using var check = Command(transaction,
            "SELECT 1 FROM ledger.operations WHERE space_id = $1 AND reverses_id = $2", spaceId, id);
        if (await check.ExecuteScalarAsync(cancellation) is 1) return new(409, Code: "ledger_already_reversed");
        return new(200, await ImpactAsync(transaction, spaceId, actorId, plan, cancellation));
    }

    private static async Task<ReversalImpact[]> ImpactAsync(NpgsqlTransaction transaction, Guid spaceId, Guid actorId,
        IncomePlan plan, CancellationToken cancellation)
    {
        var overview = (await BudgetStore.ReadOverviewAsync(transaction, spaceId, actorId, cancellation))!;
        var amounts = IncomeDistribution.Amounts(plan);
        return overview.Budgets.Where(b => amounts.ContainsKey(b.Id))
            .Select(b => new ReversalImpact(b.Id, b.BalanceKopecks, b.BalanceKopecks - amounts[b.Id])).ToArray();
    }

    public async Task<LedgerWrite<LedgerOperationReceipt>> PostOperationAsync(Guid spaceId, Guid actorId,
        PostLedgerOperation request, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(System.Data.IsolationLevel.ReadCommitted, cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation, "write_bank"))
        {
            return new(404);
        }

        if (await FindEntryAsync(transaction, spaceId, request.Id, cancellation) is { } existing)
        {
            return existing.ActorId == actorId && existing.Entry.Matches(request)
                ? new(200, existing.ToReceipt(request.Id))
                : new(409, Code: "ledger_id_conflict");
        }
        if (await FamilyMoney.IsClosedAsync(transaction, spaceId, request.BookedOn, cancellation))
            return new(409, Code: "family_month_closed");

        JournalEntry entry;
        IncomePlan? distribution = request.IncomePlan;
        if (request.ReversesId is { } sourceId)
        {
            var source = await FindEntryAsync(transaction, spaceId, sourceId, cancellation);
            if (source is null)
            {
                return new(404);
            }

            if (source.Entry.Kind == "family-movement")
                return new(409, Code: "reverse_in_family_journal");
            await using var linked = Command(transaction, """
                SELECT 1 FROM budgets.family_movements WHERE (personal_space_id = $1 OR space_id = $1) AND id = $2
                UNION ALL SELECT 1 FROM budgets.shared_purchases WHERE payment_space_id = $1 AND id = $2
                UNION ALL SELECT 1 FROM budgets.purchase_settlements WHERE private_space_id = $1 AND id = $2
                UNION ALL SELECT 1 FROM receipts.payments p JOIN receipts.refunds r ON r.original_id = p.draft_id
                    WHERE p.payment_space_id = $1 AND p.operation_id = $2
                """, spaceId, sourceId);
            if (await linked.ExecuteScalarAsync(cancellation) is not null)
                return new(409, Code: "reverse_in_family_journal");
            if (source.ActorId != actorId)
            {
                await using var authority = Command(transaction, """
                    SELECT 1 FROM identity.space_access WHERE space_id = $1 AND user_id = $2 AND role IN ('owner', 'admin')
                    """, spaceId, actorId);
                if (await authority.ExecuteScalarAsync(cancellation) is null) return new(404);
            }

            if (source.Entry.Kind == "reversal")
            {
                return new(409, Code: "ledger_reversal_of_reversal");
            }

            distribution = source.Entry.IncomePlan;
            if (distribution != null)
            {
                var impact = await ImpactAsync(transaction, spaceId, actorId, distribution, cancellation);
                if (!(request.ReversalPreview ?? []).SequenceEqual(impact))
                    return new(409, Code: "review_income_reversal");
            }
            else if (request.ReversalPreview != null) return new(400);

            entry = new("reversal", source.Entry.Amount, source.Entry.Credit, source.Entry.Debit,
                source.Entry.Counterpart, request.BookedOn, sourceId, request.Reason,
                BudgetId: source.Entry.BudgetId, CategoryId: source.Entry.CategoryId, ReversalPreview: request.ReversalPreview);
        }
        else
        {
            if (distribution != null)
            {
                if (!await LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation)) return new(404);
                var calculation = await IncomeDistribution.CalculateAsync(transaction, spaceId, actorId,
                    new(request.AmountKopecks!.Value, distribution.Selection), cancellation);
                if (calculation.Status != 200) return new(calculation.Status, Code: calculation.Code);
                if (!SamePlan(calculation.Value, distribution)) return new(409, Code: "review_income_distribution");
            }
            var counterpart = request.Kind is "transfer" ? null : request.Kind;
            entry = new(request.Kind!, request.AmountKopecks!.Value, request.ToAccountId, request.FromAccountId,
                counterpart, request.BookedOn, null, null, BudgetId: request.BudgetId, CategoryId: request.CategoryId,
                IncomePlan: distribution);
        }

        try
        {
            var createdAt = await InsertAsync(transaction, spaceId, request.Id, actorId, entry, cancellation);
            if (distribution != null)
                await IncomeDistribution.ApplyAsync(transaction, spaceId, actorId, request.Id, distribution,
                    request.ReversesId != null, cancellation);
            await transaction.CommitAsync(cancellation);
            return new(201, new StoredEntry(entry, actorId, createdAt).ToReceipt(request.Id));
        }
        catch (PostgresException exception) when (exception.SqlState == PostgresErrorCodes.ForeignKeyViolation &&
            exception.ConstraintName is "ledger_debit_account" or "ledger_credit_account" or "ledger_budget" or "ledger_category")
        {
            return new(404);
        }
        catch (PostgresException exception) when (exception.SqlState == PostgresErrorCodes.UniqueViolation &&
            exception.ConstraintName == "ledger_reverse_once")
        {
            return new(409, Code: "ledger_already_reversed");
        }
        catch (PostgresException exception) when (exception.SqlState == PostgresErrorCodes.NumericValueOutOfRange)
        {
            return new(409, Code: "ledger_balance_out_of_range");
        }
    }

    internal static async Task<bool> LockOwnedSpaceAsync(NpgsqlTransaction transaction, Guid spaceId, Guid actorId,
        CancellationToken cancellation, string permission = "personal")
    {
        await using var takeLock = Command(transaction, """
            SELECT 1 FROM identity.spaces s WHERE s.id = $1 AND EXISTS (
                SELECT 1 FROM identity.space_access a WHERE a.space_id = $1 AND a.user_id = $2) FOR UPDATE
            """, spaceId, actorId);
        if (await takeLock.ExecuteScalarAsync(cancellation) is null) return false;

        // A permission change may have committed while the row lock was being acquired.
        await using var query = Command(transaction, """
            SELECT 1 FROM identity.spaces s JOIN identity.space_access a ON a.space_id = s.id
            WHERE s.id = $1 AND a.user_id = $2 AND (s.kind = 'personal' OR CASE $3
                WHEN 'manage_bank' THEN s.mode = 'bank' AND a.role IN ('owner', 'admin')
                WHEN 'write_bank' THEN s.mode = 'bank' AND a.role <> 'observer'
                WHEN 'manage' THEN a.role IN ('owner', 'admin')
                WHEN 'write' THEN a.role <> 'observer'
                ELSE false END)
            """, spaceId, actorId, permission);
        return await query.ExecuteScalarAsync(cancellation) is 1;
    }

    private static async Task<AccountOpeningReceipt?> FindOpeningAsync(NpgsqlTransaction transaction, Guid spaceId,
        Guid accountId, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT a.name, a.kind, a.opened_on,
                   COALESCE(CASE WHEN o.debit_account_id = a.id THEN o.amount_kopecks ELSE -o.amount_kopecks END, 0),
                   o.id
            FROM ledger.accounts AS a
            LEFT JOIN ledger.operations AS o ON o.space_id = a.space_id AND o.kind = 'opening'
                AND COALESCE(o.debit_account_id, o.credit_account_id) = a.id
            WHERE a.space_id = $1 AND a.id = $2
            """, spaceId, accountId);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation)
            ? new(accountId, reader.GetString(0), reader.GetString(1), reader.GetFieldValue<DateOnly>(2),
                reader.GetInt64(3), NullableId(reader, 4))
            : null;
    }

    private static async Task<StoredEntry?> FindEntryAsync(NpgsqlTransaction transaction, Guid spaceId,
        Guid operationId, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT kind, amount_kopecks, debit_account_id, credit_account_id, counterpart, booked_on,
                   reverses_id, reason, actor_id, created_at, previous_balance_kopecks, observed_balance_kopecks, comment,
                   budget_id, category_id, income_plan, reversal_preview
            FROM ledger.operations
            WHERE space_id = $1 AND id = $2
            """, spaceId, operationId);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation) ? ReadEntry(reader) : null;
    }

    private static StoredEntry ReadEntry(NpgsqlDataReader reader)
    {
        var debit = NullableId(reader, 2);
        var credit = NullableId(reader, 3);
        var adjustment = reader.IsDBNull(10) ? null : new LedgerAdjustment((debit ?? credit)!.Value,
            reader.GetInt64(10), reader.GetInt64(11), NullableText(reader, 12));
        return new(new JournalEntry(reader.GetString(0), reader.GetInt64(1), debit, credit,
            NullableText(reader, 4), reader.GetFieldValue<DateOnly>(5), NullableId(reader, 6), NullableText(reader, 7),
            adjustment, NullableId(reader, 13), NullableId(reader, 14),
            reader.IsDBNull(15) ? null : JsonSerializer.Deserialize<IncomePlan>(reader.GetString(15)),
            reader.IsDBNull(16) ? null : JsonSerializer.Deserialize<ReversalImpact[]>(reader.GetString(16))),
            reader.GetGuid(8), reader.GetDateTime(9));
    }

    internal static async Task<DateTime> InsertAsync(NpgsqlTransaction transaction, Guid spaceId, Guid id, Guid actorId,
        JournalEntry entry, CancellationToken cancellation)
    {
        await using var insert = Command(transaction, """
            INSERT INTO ledger.operations (space_id, id, kind, amount_kopecks, debit_account_id, credit_account_id,
                                           counterpart, booked_on, actor_id, reverses_id, reason,
                                           previous_balance_kopecks, observed_balance_kopecks, comment, budget_id, category_id,
                                           income_plan, reversal_preview)
            VALUES ($1, $2, $3, $4, $5::uuid, $6::uuid, $7::text, $8, $9, $10::uuid, $11::text,
                    $12::bigint, $13::bigint, $14::text, $15::uuid, $16::uuid, $17::jsonb, $18::jsonb)
            RETURNING created_at
            """, spaceId, id, entry.Kind, entry.Amount, entry.Debit, entry.Credit, entry.Counterpart,
            entry.BookedOn, actorId, entry.ReversesId, entry.Reason, entry.Adjustment?.PreviousBalanceKopecks,
            entry.Adjustment?.ObservedBalanceKopecks, entry.Adjustment?.Comment, entry.BudgetId, entry.CategoryId,
            entry.IncomePlan == null ? null : JsonSerializer.Serialize(entry.IncomePlan),
            entry.ReversalPreview == null ? null : JsonSerializer.Serialize(entry.ReversalPreview));
        var createdAt = (DateTime)(await insert.ExecuteScalarAsync(cancellation))!;

        await using var update = Command(transaction, """
            UPDATE ledger.accounts AS a
            SET balance_kopecks = a.balance_kopecks + p.amount_kopecks
            FROM ledger.postings AS p
            WHERE p.space_id = $1 AND p.operation_id = $2 AND a.space_id = p.space_id AND a.id = p.account_id
            """, spaceId, id);
        await update.ExecuteNonQueryAsync(cancellation);
        return createdAt;
    }

    internal static Guid? NullableId(NpgsqlDataReader reader, int ordinal) =>
        reader.IsDBNull(ordinal) ? null : reader.GetGuid(ordinal);

    internal static string? NullableText(NpgsqlDataReader reader, int ordinal) =>
        reader.IsDBNull(ordinal) ? null : reader.GetString(ordinal);

    internal static NpgsqlCommand Command(NpgsqlTransaction transaction, string sql, params object?[] values)
    {
        var command = new NpgsqlCommand(sql, transaction.Connection, transaction);
        Bind(command, values);
        return command;
    }

    internal static void Bind(NpgsqlCommand command, params object?[] values)
    {
        foreach (var value in values)
        {
            command.Parameters.Add(new NpgsqlParameter { Value = value ?? DBNull.Value });
        }
    }

    private static bool SamePlan(IncomePlan? a, IncomePlan? b) =>
        a == b || (a != null && b != null && a.GapKopecks == b.GapKopecks && a.HeldKopecks == b.HeldKopecks &&
        a.UnallocatedKopecks == b.UnallocatedKopecks && b.Shares != null && b.Coverage != null &&
        a.Shares.SequenceEqual(b.Shares) && a.Coverage.SequenceEqual(b.Coverage) && b.Selection?.Rules != null &&
        a.Selection == (b.Selection with { Rules = a.Selection.Rules }) && a.Selection.Rules.SequenceEqual(b.Selection.Rules));

    internal sealed record JournalEntry(string Kind, long Amount, Guid? Debit, Guid? Credit, string? Counterpart,
        DateOnly BookedOn, Guid? ReversesId, string? Reason, LedgerAdjustment? Adjustment = null,
        Guid? BudgetId = null, Guid? CategoryId = null, IncomePlan? IncomePlan = null, ReversalImpact[]? ReversalPreview = null)
    {
        public bool Matches(PostLedgerOperation request) =>
            Kind == request.Kind && BookedOn == request.BookedOn && SamePlan(IncomePlan, request.IncomePlan) &&
            (ReversalPreview ?? []).SequenceEqual(request.ReversalPreview ?? []) &&
            (Kind == "reversal"
                ? ReversesId == request.ReversesId && Reason == request.Reason
                : Amount == request.AmountKopecks && Debit == request.ToAccountId && Credit == request.FromAccountId &&
                  BudgetId == request.BudgetId && CategoryId == request.CategoryId);
    }

    private sealed record StoredEntry(JournalEntry Entry, Guid ActorId, DateTime CreatedAt)
    {
        public LedgerOperationReceipt ToReceipt(Guid id) =>
            new(id, Entry.Kind, Entry.Amount, Entry.BookedOn, ActorId, CreatedAt, Entry.ReversesId, Entry.Reason,
            [
                new(Entry.Debit, Entry.Debit is null ? Entry.Counterpart : null, Entry.Amount),
                new(Entry.Credit, Entry.Credit is null ? Entry.Counterpart : null, -Entry.Amount)
            ], Entry.Adjustment, Entry.BudgetId, Entry.CategoryId, Entry.IncomePlan, Entry.ReversalPreview);
    }
}

internal sealed record LedgerWrite<T>(int Status, T? Value = default, string? Code = null);
internal sealed record LedgerAccount(Guid Id, string Name, string Kind, DateOnly OpenedOn, long BalanceKopecks);
internal sealed record AccountOpeningReceipt(Guid Id, string Name, string Kind, DateOnly OpenedOn, long OpeningKopecks,
    Guid? OpeningOperationId);
internal sealed record LedgerPosting(Guid? AccountId, string? Counterpart, long AmountKopecks);
internal sealed record LedgerOperationReceipt(Guid Id, string Kind, long AmountKopecks, DateOnly BookedOn, Guid ActorId,
    DateTime CreatedAt, Guid? ReversesId, string? Reason, LedgerPosting[] Postings,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] LedgerAdjustment? Adjustment,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Guid? BudgetId,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Guid? CategoryId,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IncomePlan? IncomePlan,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ReversalImpact[]? ReversalPreview,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? FamilyMovement = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? IsReversed = null);
internal sealed record LedgerAdjustment(Guid AccountId, long PreviousBalanceKopecks, long ObservedBalanceKopecks, string? Comment)
{
    public decimal DifferenceKopecks => (decimal)ObservedBalanceKopecks - PreviousBalanceKopecks;
}
internal sealed record LedgerReconciliationBalance(long BookBalanceKopecks, decimal JournalBalanceKopecks);
internal sealed record LedgerJournalPage(string Currency, IReadOnlyList<LedgerOperationReceipt> Operations, string? NextCursor);
internal sealed record PersonalLedgerOverview(decimal BalanceKopecks, decimal AvailableToAllocateKopecks, long AccountCount, decimal MonthIncomeKopecks,
    decimal MonthExpenseKopecks, IReadOnlyList<LedgerOperationReceipt> Operations);
