using System.Security.Claims;
using System.Text.Json;
using Npgsql;
using static LedgerStore;

internal sealed record IncomeRule(Guid BudgetId, int BasisPoints);
internal sealed record IncomeVersion(Guid Id, Guid ItemId, int Version, string Kind, string Name,
    Guid? DefaultTemplateId, IncomeRule[]? Rules);
internal sealed record IncomeSelection(Guid? SourceId, Guid? TemplateId, int? Version, IncomeRule[] Rules, bool CoverFirst);
internal sealed record IncomePreview(long AmountKopecks, IncomeSelection Selection);
internal sealed record IncomeShare(Guid BudgetId, long AmountKopecks);
internal sealed record IncomePlan(IncomeSelection Selection, decimal GapKopecks, long HeldKopecks,
    IncomeShare[] Coverage, IncomeShare[] Shares, long UnallocatedKopecks);
internal sealed record ReversalImpact(Guid BudgetId, decimal BeforeKopecks, decimal AfterKopecks);

internal static class IncomeDistribution
{
    public static void Map(WebApplication app)
    {
        var income = app.MapGroup("/api/v1/spaces/{spaceId:guid}/income").RequireAuthorization();
        income.MapGet("/catalog", CatalogAsync);
        income.MapPost("/versions", SaveAsync);
        income.MapPost("/preview", PreviewAsync);
    }

    private static async Task<IResult> CatalogAsync(Guid spaceId, ClaimsPrincipal principal, NpgsqlDataSource data,
        CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, MobileIdentity.UserId(principal), cancellation))
            return Results.NotFound();

        return Results.Ok(await CurrentAsync(transaction, spaceId, cancellation));
    }

    private static async Task<List<IncomeVersion>> CurrentAsync(NpgsqlTransaction transaction, Guid spaceId,
        CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT DISTINCT ON (kind, item_id) definition FROM budgets.income_versions
            WHERE space_id = $1 ORDER BY kind, item_id, version DESC
            """, spaceId);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        var versions = new List<IncomeVersion>();
        while (await reader.ReadAsync(cancellation))
            versions.Add(JsonSerializer.Deserialize<IncomeVersion>(reader.GetString(0))!);
        return versions;
    }

    private static async Task<IResult> SaveAsync(Guid spaceId, ClaimsPrincipal principal, IncomeVersion input,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.Id == Guid.Empty || input.ItemId == Guid.Empty || input.Version < 1 ||
            string.IsNullOrWhiteSpace(input.Name) || input.Name.Length > 120 || input.Name.Contains('\0') ||
            input.Kind is not ("source" or "template") ||
            (input.Kind == "source" && input.Rules is not null) ||
            (input.Kind == "template" && (input.DefaultTemplateId != null || !ValidRules(input.Rules))))
            return Results.BadRequest();

        var actorId = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation))
            return Results.NotFound();

        var json = JsonSerializer.Serialize(input);
        await using var replay = Command(transaction, """
            SELECT definition = $3::jsonb FROM budgets.income_versions WHERE space_id = $1 AND id = $2
            """, spaceId, input.Id, json);
        if (await replay.ExecuteScalarAsync(cancellation) is bool matches)
            return matches ? Results.Ok(input) : Results.Conflict();

        var catalog = await CurrentAsync(transaction, spaceId, cancellation);
        var previous = catalog.Find(item => item.ItemId == input.ItemId && item.Kind == input.Kind);
        if ((previous?.Version ?? 0) != input.Version - 1)
            return Results.Conflict(new { code = "stale_version" });
        if (input.DefaultTemplateId is { } template &&
            !catalog.Exists(item => item.Kind == "template" && item.ItemId == template))
            return Results.NotFound();
        if (input.Rules is { } rules)
        {
            var overview = await BudgetStore.ReadOverviewAsync(transaction, spaceId, actorId, cancellation);
            if (!HasBudgets(overview!, rules)) return Results.NotFound();
        }

        await using var insert = Command(transaction, """
            INSERT INTO budgets.income_versions (space_id, id, item_id, version, kind, definition, actor_id)
            VALUES ($1, $2, $3, $4, $5, $6::jsonb, $7)
            """, spaceId, input.Id, input.ItemId, input.Version, input.Kind, json, actorId);
        await insert.ExecuteNonQueryAsync(cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Json(input, statusCode: 201);
    }

    private static bool ValidRules(IncomeRule[]? rules) =>
        rules is { Length: > 0 } &&
        rules.All(rule => rule != null && rule.BudgetId != Guid.Empty && rule.BasisPoints is >= 0 and <= 10000) &&
        rules.Sum(rule => (long)rule.BasisPoints) is > 0 and <= 10000 &&
        rules.DistinctBy(rule => rule.BudgetId).Count() == rules.Length;

    private static bool HasBudgets(BudgetOverview overview, IncomeRule[] rules)
    {
        var ids = overview.Budgets.Select(b => b.Id).ToHashSet();
        return rules.All(rule => ids.Contains(rule.BudgetId));
    }

    private static async Task<IResult> PreviewAsync(Guid spaceId, ClaimsPrincipal principal, IncomePreview input,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        var actorId = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actorId, cancellation)) return Results.NotFound();
        var result = await CalculateAsync(transaction, spaceId, actorId, input, cancellation);
        return result.Status == 400 ? Results.BadRequest() : LedgerEndpoints.ToResponse(result);
    }

    internal static async Task<LedgerWrite<IncomePlan>> CalculateAsync(NpgsqlTransaction transaction, Guid spaceId,
        Guid actorId, IncomePreview input, CancellationToken cancellation)
    {
        var selection = input.Selection;
        if (input.AmountKopecks <= 0 || selection?.Rules == null ||
            (selection.TemplateId is null) != (selection.Version is null) ||
            (selection.Rules.Length == 0 ? selection.TemplateId != null || selection.CoverFirst : !ValidRules(selection.Rules)))
            return new(400);

        var catalog = await CurrentAsync(transaction, spaceId, cancellation);
        if (selection.SourceId is { } source && !catalog.Exists(item => item.Kind == "source" && item.ItemId == source))
            return new(404);
        if (selection.TemplateId is { } id)
        {
            var template = catalog.Find(item => item.Kind == "template" && item.ItemId == id);
            if (template == null) return new(404);
            if (template.Version != selection.Version) return new(409, Code: "stale_template");
        }

        var overview = (await BudgetStore.ReadOverviewAsync(transaction, spaceId, actorId, cancellation))!;
        if (!HasBudgets(overview, selection.Rules)) return new(404);
        var gap = selection.Rules.Length == 0 ? 0 : Math.Max(0,
            overview.Budgets.Sum(b => Math.Max(0, b.BalanceKopecks)) - (overview.CapitalKopecks - overview.FamilyReserveKopecks));
        var held = selection.CoverFirst ? (long)Math.Min(gap, input.AmountKopecks) : 0;
        var coverage = new List<IncomeShare>();
        var remaining = held;
        foreach (var budget in overview.Budgets.Where(b => b.DeficitKopecks > 0).OrderBy(b => b.Id))
        {
            if (remaining == 0) break;
            var amount = (long)Math.Min(remaining, budget.DeficitKopecks);
            coverage.Add(new(budget.Id, amount));
            remaining -= amount;
        }

        var shares = Split(input.AmountKopecks - held, selection.Rules);
        var unallocated = input.AmountKopecks - shares.Sum(line => line.AmountKopecks) - coverage.Sum(line => line.AmountKopecks);
        var plan = new IncomePlan(selection, gap, held, coverage.ToArray(), shares, unallocated);
        var balances = overview.Budgets.ToDictionary(b => b.Id, b => b.BalanceKopecks);
        foreach (var line in shares.Concat(coverage)) balances[line.BudgetId] += line.AmountKopecks;
        var reserved = balances.Values.Sum(value => Math.Max(0, value));
        if (selection.Rules.Length > 0 && !selection.CoverFirst && reserved > (overview.CapitalKopecks - overview.FamilyReserveKopecks) + input.AmountKopecks)
            return new(409, Code: "insufficient_after_income");
        return new(200, plan);
    }

    private static IncomeShare[] Split(long amount, IncomeRule[] rules)
    {
        var exact = rules.Select(rule => (decimal)amount * rule.BasisPoints / 10000m).ToArray();
        var portions = exact.Select(value => (long)decimal.Floor(value)).ToArray();
        var total = (long)decimal.Round(exact.Sum(), 0, MidpointRounding.AwayFromZero);
        var extras = (int)(total - portions.Sum());
        // LINQ preserves the original rule order for equal fractional remainders.
        foreach (var index in Enumerable.Range(0, rules.Length).OrderByDescending(i => exact[i] - portions[i]).Take(extras))
            portions[index]++;
        return rules.Select((rule, index) => new IncomeShare(rule.BudgetId, portions[index])).ToArray();
    }

    internal static Dictionary<Guid, long> Amounts(IncomePlan plan) =>
        plan.Shares.Concat(plan.Coverage).Where(line => line.AmountKopecks > 0)
            .GroupBy(line => line.BudgetId).ToDictionary(group => group.Key, group => group.Sum(line => line.AmountKopecks));

    internal static async Task ApplyAsync(NpgsqlTransaction transaction, Guid spaceId, Guid actorId, Guid operationId,
        IncomePlan plan, bool reverse, CancellationToken cancellation)
    {
        var amounts = Amounts(plan);
        if (amounts.Count == 0) return;
        await using var insert = Command(transaction, """
            INSERT INTO budgets.allocations (space_id, id, operation_id, actor_id, from_budget_id, to_budget_id, amount_kopecks)
            SELECT $1, gen_random_uuid(), $2, $3, CASE WHEN $4 THEN budget END, CASE WHEN NOT $4 THEN budget END, amount
            FROM unnest($5::uuid[], $6::bigint[]) AS lines(budget, amount)
            """, spaceId, operationId, actorId, reverse, amounts.Keys.ToArray(), amounts.Values.ToArray());
        await insert.ExecuteNonQueryAsync(cancellation);
    }
}
