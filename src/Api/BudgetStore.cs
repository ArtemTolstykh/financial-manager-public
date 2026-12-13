using System.Data;
using Npgsql;

internal sealed class BudgetStore(NpgsqlDataSource data)
{
    private const string OverviewSql = """
        SELECT b.id, b.name, b.balance,
               (SELECT COALESCE(sum(a.balance_kopecks), 0) FROM ledger.accounts AS a WHERE a.space_id = s.id),
               COALESCE((SELECT sum(r.amount_kopecks) FROM budgets.family_custody r WHERE r.personal_space_id = s.id), 0),
               COALESCE((SELECT sum(d.remaining_kopecks) FROM budgets.purchase_obligations d
                         WHERE d.space_id = s.id AND d.direction = 'from_family'), 0)
        FROM identity.spaces AS s
        LEFT JOIN budgets.balances AS b ON b.space_id = s.id
        WHERE s.id = $1 AND EXISTS (SELECT 1 FROM identity.space_access a WHERE a.space_id = s.id AND a.user_id = $2)
        ORDER BY b.name, b.id
        """;

    public async Task<BudgetOverview?> ReadOverviewAsync(Guid spaceId, Guid actorId, CancellationToken cancellation)
    {
        await using var query = data.CreateCommand(OverviewSql);
        LedgerStore.Bind(query, spaceId, actorId);
        return await ReadOverviewAsync(query, cancellation);
    }

    internal static async Task<BudgetOverview?> ReadOverviewAsync(NpgsqlTransaction transaction, Guid spaceId,
        Guid actorId, CancellationToken cancellation)
    {
        await using var query = LedgerStore.Command(transaction, OverviewSql, spaceId, actorId);
        return await ReadOverviewAsync(query, cancellation);
    }

    private static async Task<BudgetOverview?> ReadOverviewAsync(NpgsqlCommand query, CancellationToken cancellation)
    {
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        if (!await reader.ReadAsync(cancellation))
        {
            return null;
        }

        var capital = reader.GetDecimal(3);
        var custody = reader.GetDecimal(4);
        var obligations = reader.GetDecimal(5);
        var budgets = new List<BudgetBalance>();
        do
        {
            if (!reader.IsDBNull(0))
            {
                budgets.Add(new(reader.GetGuid(0), reader.GetString(1), reader.GetDecimal(2)));
            }
        } while (await reader.ReadAsync(cancellation));

        var allocatableCapital = capital - custody - obligations;
        var unallocated = allocatableCapital - budgets.Sum(budget => budget.BalanceKopecks);
        var reserved = budgets.Sum(budget => Math.Max(0, budget.BalanceKopecks));
        return new("RUB", capital, unallocated, Math.Max(0, allocatableCapital - reserved),
            Math.Max(0, reserved - Math.Max(0, allocatableCapital)), budgets, custody);
    }

    public async Task<List<BudgetDefinition>?> ListCategoriesAsync(Guid spaceId, Guid actorId, CancellationToken cancellation)
    {
        await using var query = data.CreateCommand("""
            SELECT c.id, c.name, c.parent_id
            FROM identity.spaces AS s
            LEFT JOIN budgets.categories AS c ON c.space_id = s.id
            WHERE s.id = $1 AND EXISTS (SELECT 1 FROM identity.space_access a WHERE a.space_id = s.id AND a.user_id = $2)
            ORDER BY c.name, c.id
            """);
        LedgerStore.Bind(query, spaceId, actorId);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        if (!await reader.ReadAsync(cancellation))
        {
            return null;
        }

        var categories = new List<BudgetDefinition>();
        do
        {
            if (!reader.IsDBNull(0))
            {
                categories.Add(new(reader.GetGuid(0), reader.GetString(1), LedgerStore.NullableId(reader, 2)));
            }
        } while (await reader.ReadAsync(cancellation));

        return categories;
    }

    public Task<LedgerWrite<BudgetDefinition>> CreateBudgetAsync(Guid spaceId, Guid actorId,
        BudgetDefinition definition, CancellationToken cancellation) =>
        CreateDefinitionAsync(spaceId, actorId, definition, """
            WITH inserted AS (
                INSERT INTO budgets.budgets (space_id, id, name) VALUES ($1, $2, $3)
                ON CONFLICT (space_id, id) DO NOTHING RETURNING name
            )
            SELECT name, NULL::uuid, true FROM inserted
            UNION ALL
            SELECT name, NULL::uuid, false FROM budgets.budgets WHERE space_id = $1 AND id = $2
            """, cancellation, spaceId, definition.Id, definition.Name);

    public Task<LedgerWrite<BudgetDefinition>> CreateCategoryAsync(Guid spaceId, Guid actorId,
        BudgetDefinition definition, CancellationToken cancellation) =>
        CreateDefinitionAsync(spaceId, actorId, definition, """
            WITH inserted AS (
                INSERT INTO budgets.categories (space_id, id, name, parent_id) VALUES ($1, $2, $3, $4::uuid)
                ON CONFLICT (space_id, id) DO NOTHING RETURNING name, parent_id
            )
            SELECT name, parent_id, true FROM inserted
            UNION ALL
            SELECT name, parent_id, false FROM budgets.categories WHERE space_id = $1 AND id = $2
            """, cancellation, spaceId, definition.Id, definition.Name, definition.ParentId);

    private async Task<LedgerWrite<BudgetDefinition>> CreateDefinitionAsync(Guid spaceId, Guid actorId,
        BudgetDefinition definition, string sql, CancellationToken cancellation, params object?[] parameters)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(IsolationLevel.ReadCommitted, cancellation);
        if (!await LedgerStore.LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation, "manage"))
        {
            return new(404);
        }

        try
        {
            await using var query = LedgerStore.Command(transaction, sql, parameters);
            await using var reader = await query.ExecuteReaderAsync(cancellation);
            if (!await reader.ReadAsync(cancellation))
            {
                throw new InvalidOperationException("The budget definition was neither inserted nor found.");
            }

            var actual = new BudgetDefinition(definition.Id, reader.GetString(0), LedgerStore.NullableId(reader, 1));
            var created = reader.GetBoolean(2);
            await reader.DisposeAsync();
            await transaction.CommitAsync(cancellation);
            return actual == definition ? new(created ? 201 : 200, actual) : new(409, Code: "budget_id_conflict");
        }
        catch (PostgresException exception) when (exception.SqlState == PostgresErrorCodes.ForeignKeyViolation &&
            exception.ConstraintName == "category_parent")
        {
            return new(404);
        }
    }

    public async Task<LedgerWrite<BudgetAllocation>> AllocateAsync(Guid spaceId, Guid actorId, AllocateBudget request,
        CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(IsolationLevel.ReadCommitted, cancellation);
        if (!await LedgerStore.LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation, "manage"))
        {
            return new(404);
        }

        var amount = request.AmountKopecks!.Value;
        if (await FindAllocationAsync(transaction, spaceId, request.Id, cancellation) is { } existing)
        {
            return existing.FromBudgetId == request.FromBudgetId && existing.ToBudgetId == request.ToBudgetId &&
                   existing.AmountKopecks == amount ? new(200, existing) : new(409, Code: "budget_id_conflict");
        }

        await using var overviewQuery = LedgerStore.Command(transaction, OverviewSql, spaceId, actorId);
        var overview = (await ReadOverviewAsync(overviewQuery, cancellation))!;
        var source = overview.Budgets.Find(budget => budget.Id == request.FromBudgetId);
        if ((request.FromBudgetId is not null && source is null) ||
            (request.ToBudgetId is not null && !overview.Budgets.Exists(budget => budget.Id == request.ToBudgetId)))
        {
            return new(404);
        }

        if (amount > (source?.BalanceKopecks ?? overview.AvailableToAllocateKopecks))
        {
            return new(409, Code: "budget_insufficient_funds");
        }

        await using var insert = LedgerStore.Command(transaction, """
            INSERT INTO budgets.allocations (space_id, id, from_budget_id, to_budget_id, amount_kopecks, actor_id)
            VALUES ($1, $2, $3::uuid, $4::uuid, $5, $6)
            RETURNING created_at
            """, spaceId, request.Id, request.FromBudgetId, request.ToBudgetId, amount, actorId);
        var createdAt = (DateTime)(await insert.ExecuteScalarAsync(cancellation))!;
        await transaction.CommitAsync(cancellation);
        return new(201, new(request.Id, request.FromBudgetId, request.ToBudgetId, amount, actorId, createdAt));
    }

    private static async Task<BudgetAllocation?> FindAllocationAsync(NpgsqlTransaction transaction, Guid spaceId, Guid id,
        CancellationToken cancellation)
    {
        await using var query = LedgerStore.Command(transaction, """
            SELECT from_budget_id, to_budget_id, amount_kopecks, actor_id, created_at
            FROM budgets.allocations WHERE space_id = $1 AND id = $2
            """, spaceId, id);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation)
            ? new(id, LedgerStore.NullableId(reader, 0), LedgerStore.NullableId(reader, 1),
                reader.GetInt64(2), reader.GetGuid(3), reader.GetDateTime(4))
            : null;
    }
}

internal sealed record BudgetDefinition(Guid Id, string Name, Guid? ParentId = null);
internal sealed record BudgetBalance(Guid Id, string Name, decimal BalanceKopecks)
{
    public decimal DeficitKopecks => Math.Max(0, -BalanceKopecks);
}
internal sealed record BudgetOverview(string Currency, decimal CapitalKopecks, decimal UnallocatedKopecks,
    decimal AvailableToAllocateKopecks, decimal FundingShortfallKopecks, List<BudgetBalance> Budgets, decimal FamilyReserveKopecks);
internal sealed record BudgetAllocation(Guid Id, Guid? FromBudgetId, Guid? ToBudgetId, long AmountKopecks,
    Guid ActorId, DateTime CreatedAt);
