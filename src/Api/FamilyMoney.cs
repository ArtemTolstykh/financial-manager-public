using System.Security.Claims;
using System.Text.Json.Serialization;
using Npgsql;
using static LedgerStore;

internal sealed record FamilyMovement(Guid Id, string? Kind, Guid AccountId, DateOnly BookedOn,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long AmountKopecks, Guid? BudgetId);
internal sealed record FamilyMovementReversal(Guid Id, Guid ReversesId, DateOnly BookedOn, string? Reason);
internal sealed record FamilyRule(Guid MemberId,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long? FixedKopecks, int? BasisPoints);
internal sealed record FamilyPlan(DateOnly Month, int Version,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long GoalKopecks, FamilyRule[]? Rules);

internal static partial class FamilyMoney
{
    public static void Map(RouteGroupBuilder family)
    {
        family.MapPost("/movements", MoveAsync);
        family.MapPost("/movements/reverse", ReverseMovementAsync);
        family.MapPost("/plans", SavePlanAsync);
        family.MapGet("/summary", SummaryAsync);
        family.MapGet("/closures", ReadClosuresAsync);
        family.MapPost("/closures", ProposeClosureAsync);
        family.MapPost("/closures/{id:guid}/approve", ApproveClosureAsync);
        family.MapPost("/closures/{id:guid}/confirm", ConfirmClosureAsync);
    }

    private static async Task<IResult> MoveAsync(Guid spaceId, FamilyMovement input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.Id == Guid.Empty || input.AccountId == Guid.Empty || input.BookedOn == default || input.BookedOn > Today ||
            input.AmountKopecks <= 0 || input.Kind is not ("contribution" or "release" or "spend") ||
            input.BudgetId == Guid.Empty || (input.BudgetId != null && input.Kind != "spend"))
            return Results.BadRequest();

        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" } access)
            return Results.NotFound();
        if (access.Mode == "bank" && input.Kind != "contribution") return Results.BadRequest();

        await using var replay = Command(transaction, """
            SELECT m.actor_id = $3 AND m.account_id = $4 AND m.kind = $5
                   AND o.booked_on = $6 AND o.amount_kopecks = $7 AND o.reverses_id IS NULL
                   AND o.budget_id IS NOT DISTINCT FROM $8::uuid
            FROM budgets.family_movements m JOIN ledger.operations o USING (space_id, id)
            WHERE m.space_id = $1 AND m.id = $2
            """, spaceId, input.Id, actor, input.AccountId, input.Kind, input.BookedOn, input.AmountKopecks, input.BudgetId);
        if (await replay.ExecuteScalarAsync(cancellation) is bool matches)
            return matches ? Results.Ok(new { input.Id }) : Results.Conflict();
        if (await IsClosedAsync(transaction, spaceId, input.BookedOn, cancellation))
            return Results.Conflict(new { code = "family_month_closed" });

        await using var personal = Command(transaction, """
            SELECT id FROM identity.spaces WHERE kind = 'personal' AND owner_id = $1 FOR UPDATE
            """, actor);
        if (await personal.ExecuteScalarAsync(cancellation) is not Guid personalId) return Results.NotFound();
        await using var balanceQuery = Command(transaction, """
            SELECT balance_kopecks FROM ledger.accounts WHERE space_id = $1 AND id = $2
            """, personalId, input.AccountId);
        if (await balanceQuery.ExecuteScalarAsync(cancellation) is not long balance) return Results.NotFound();

        var amount = input.AmountKopecks;
        var adding = input.Kind == "contribution";
        if (adding && !await CanReserveAsync(transaction, personalId, input.AccountId, actor, balance, amount, cancellation))
            return Results.Conflict(new { code = "family_funds_unavailable" });
        if (input.Kind == "spend" && balance < amount)
            return Results.Conflict(new { code = "family_funds_unavailable" });

        try
        {
            if (access.Mode == "virtual")
            {
                if (!await ChangeCustodyAsync(transaction, spaceId, personalId, input.AccountId, actor,
                    adding ? amount : -amount, cancellation))
                    return Results.Conflict(new { code = "family_reserve_unavailable" });
            }

            if (access.Mode == "bank" || input.Kind == "spend")
                await InsertAsync(transaction, personalId, input.Id, actor,
                    input.Kind == "spend"
                        ? new("expense", amount, null, input.AccountId, "expense", input.BookedOn, null, null)
                        : Entry(input.AccountId, amount, false, input.BookedOn), cancellation);
            await RecordMovementAsync(transaction, spaceId, input.Id, actor, personalId, input.AccountId, input.Kind,
                amount, adding, input.BookedOn, cancellation, input.BudgetId);
            await transaction.CommitAsync(cancellation);
            return Results.Json(new { input.Id }, statusCode: 201);
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.NumericValueOutOfRange
            or PostgresErrorCodes.UniqueViolation or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "family_movement_conflict" });
        }
    }

    private static JournalEntry Entry(Guid account, long amount, bool incoming, DateOnly date) =>
        new("family-movement", amount, incoming ? account : null, incoming ? null : account, "family", date, null, null);

    private static async Task RecordMovementAsync(NpgsqlTransaction transaction, Guid spaceId, Guid id, Guid actor,
        Guid personalId, Guid accountId, string kind, long amount, bool incoming, DateOnly date, CancellationToken cancellation,
        Guid? budgetId = null)
    {
        var entry = kind == "spend"
            ? new JournalEntry("expense", amount, null, spaceId, "expense", date, null, null, BudgetId: budgetId)
            : Entry(spaceId, amount, incoming, date);
        await InsertAsync(transaction, spaceId, id, actor, entry, cancellation);
        await MarkMovementAsync(transaction, spaceId, id, actor, personalId, accountId, kind, cancellation);
    }

    private static async Task MarkMovementAsync(NpgsqlTransaction transaction, Guid spaceId, Guid id, Guid contributor,
        Guid personalId, Guid accountId, string kind, CancellationToken cancellation)
    {
        await using var mark = Command(transaction, """
            INSERT INTO budgets.family_movements(space_id, id, actor_id, personal_space_id, account_id, kind)
            VALUES ($1, $2, $3, $4, $5, $6)
            """, spaceId, id, contributor, personalId, accountId, kind);
        await mark.ExecuteNonQueryAsync(cancellation);
    }

    private static async Task<bool> CanReserveAsync(NpgsqlTransaction transaction, Guid personalId, Guid account,
        Guid user, long balance, long amount, CancellationToken cancellation)
    {
        await using var reserves = Command(transaction, """
            SELECT COALESCE(sum(amount_kopecks), 0) FROM budgets.family_custody
            WHERE personal_space_id = $1 AND account_id = $2
            """, personalId, account);
        var reserved = (decimal)(await reserves.ExecuteScalarAsync(cancellation))!;
        var personalBudget = (await BudgetStore.ReadOverviewAsync(transaction, personalId, user, cancellation))!;
        return balance - reserved >= amount && personalBudget.AvailableToAllocateKopecks >= amount;
    }

    private static async Task<bool> ChangeCustodyAsync(NpgsqlTransaction transaction, Guid spaceId, Guid personalId,
        Guid account, Guid custodian, long change, CancellationToken cancellation)
    {
        await using var command = change > 0
            ? Command(transaction, """
                INSERT INTO budgets.family_custody(space_id, personal_space_id, account_id, user_id, amount_kopecks)
                VALUES ($1, $2, $3, $4, $5)
                ON CONFLICT (space_id, personal_space_id, account_id)
                DO UPDATE SET amount_kopecks = budgets.family_custody.amount_kopecks + EXCLUDED.amount_kopecks
                """, spaceId, personalId, account, custodian, change)
            : Command(transaction, """
                UPDATE budgets.family_custody SET amount_kopecks = amount_kopecks + $4
                WHERE space_id = $1 AND personal_space_id = $2 AND account_id = $3 AND amount_kopecks >= -$4
                """, spaceId, personalId, account, change);
        return await command.ExecuteNonQueryAsync(cancellation) == 1;
    }

    internal static async Task<bool> IsClosedAsync(NpgsqlTransaction transaction, Guid spaceId, DateOnly date,
        CancellationToken cancellation)
    {
        await using var closed = Command(transaction, """
            SELECT 1 FROM budgets.family_closures WHERE space_id = $1 AND month = $2 AND closed_at IS NOT NULL
            """, spaceId, Month(date));
        return await closed.ExecuteScalarAsync(cancellation) is not null;
    }

    private static DateOnly Month(DateOnly date) => new(date.Year, date.Month, 1);
    internal static DateOnly Today => DateOnly.FromDateTime(DateTime.UtcNow.AddHours(3));

    private static async Task<IResult> SavePlanAsync(Guid spaceId, FamilyPlan input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.Month.Day != 1 || input.Month < Month(Today) || input.Month.Year >= 9999 ||
            input.Version < 1 || input.GoalKopecks <= 0 || input.Rules is not { Length: >= 1 and <= 5 } rules ||
            rules.Any(r => r is null || (r.FixedKopecks is null) == (r.BasisPoints is null) ||
                r.FixedKopecks < 0 || r.BasisPoints is < 0 or > 10000)) return Results.BadRequest();

        var fixedSum = rules.Sum(r => (decimal)(r.FixedKopecks ?? 0));
        if (fixedSum > input.GoalKopecks || (rules.All(r => r.FixedKopecks != null) && fixedSum != input.GoalKopecks))
            return Results.BadRequest(new { code = "fixed_rules_must_match_goal" });

        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Manages: true })
            return Results.NotFound();
        var members = await FamilyEndpoints.ListMembersAsync(transaction, spaceId, cancellation);
        if (!rules.Select(r => r.MemberId).Order().SequenceEqual(members.Where(m => m.Role != "observer").Select(m => m.Id).Order()))
            return Results.BadRequest(new { code = "family_plan_needs_all_writers" });

        await using var prior = Command(transaction, """
            SELECT COALESCE(max(version), 0) FROM budgets.family_plans WHERE space_id = $1 AND month = $2
            """, spaceId, input.Month);
        if (await prior.ExecuteScalarAsync(cancellation) is not int version || version + 1 != input.Version)
            return Results.Conflict(new { code = "family_plan_changed" });
        await using var contributions = Command(transaction, """
            SELECT 1 FROM budgets.family_movements m JOIN ledger.operations o USING (space_id, id)
            WHERE m.space_id = $1 AND m.kind = 'contribution' AND o.booked_on >= $2 AND o.booked_on < $3 LIMIT 1
            """, spaceId, input.Month, input.Month.AddMonths(1));
        if (version > 0 && await contributions.ExecuteScalarAsync(cancellation) is not null)
            return Results.Conflict(new { code = "family_plan_already_started" });

        await using var save = Command(transaction, """
            INSERT INTO budgets.family_plans(space_id, month, version, goal_kopecks, actor_id) VALUES ($1, $2, $3, $4, $5)
            """, spaceId, input.Month, input.Version, input.GoalKopecks, actor);
        await save.ExecuteNonQueryAsync(cancellation);
        foreach (var rule in rules)
        {
            await using var insert = Command(transaction, """
                INSERT INTO budgets.family_rules(space_id, month, version, member_id, fixed_kopecks, basis_points)
                VALUES ($1, $2, $3, $4, $5::bigint, $6::int)
                """, spaceId, input.Month, input.Version, rule.MemberId, rule.FixedKopecks, rule.BasisPoints);
            await insert.ExecuteNonQueryAsync(cancellation);
        }
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { input.Month, input.Version });
    }

    private static async Task<IResult> SummaryAsync(Guid spaceId, DateOnly? date, string? period, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        var reference = date ?? Today;
        if (reference.Year is < 1900 or >= 9999 || period is not (null or "week" or "month" or "quarter" or "year"))
            return Results.BadRequest();
        var from = period switch
        {
            "week" => reference.AddDays(-((int)reference.DayOfWeek + 6) % 7),
            "quarter" => new DateOnly(reference.Year, 1 + (reference.Month - 1) / 3 * 3, 1),
            "year" => new DateOnly(reference.Year, 1, 1),
            _ => Month(reference)
        };
        var until = period == "week" ? from.AddDays(7) : from.AddMonths(period switch { "quarter" => 3, "year" => 12, _ => 1 });
        var month = Month(reference);
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { } access)
            return Results.NotFound();

        await using var totals = Command(transaction, """
            SELECT COALESCE(sum(CASE WHEN o.booked_on < $2 THEN p.amount_kopecks END), 0),
                   COALESCE(sum(p.amount_kopecks), 0),
                   COALESCE(sum(CASE WHEN COALESCE(original.kind, o.kind) = 'income' AND o.booked_on >= $2 THEN p.amount_kopecks END), 0),
                   COALESCE(sum(CASE WHEN (COALESCE(original.kind, o.kind) = 'expense' OR m.kind = 'spend')
                                      AND o.booked_on >= $2 THEN COALESCE(purchase.family_kopecks, -p.amount_kopecks) END), 0)
                   + (SELECT COALESCE(sum(family_kopecks), 0) FROM budgets.shared_purchases other
                      WHERE other.space_id = $1 AND NOT other.paid_from_family AND other.booked_on >= $2 AND other.booked_on < $3)
                   - (SELECT COALESCE(sum(family_kopecks), 0) FROM budgets.shared_purchase_refunds r
                      WHERE r.space_id = $1 AND r.booked_on >= $2 AND r.booked_on < $3),
                   COALESCE(sum(CASE WHEN m.kind = 'contribution' AND o.booked_on >= $2 THEN p.amount_kopecks END), 0),
                   -COALESCE(sum(CASE WHEN m.kind IN ('release', 'payout') AND o.booked_on >= $2 THEN p.amount_kopecks END), 0),
                   COALESCE(sum(CASE WHEN COALESCE(original.kind, o.kind) IN ('adjustment', 'opening')
                                      AND o.booked_on >= $2 THEN p.amount_kopecks END), 0),
                   COALESCE(sum(CASE WHEN settlement.id IS NOT NULL AND o.booked_on >= $2 THEN p.amount_kopecks END), 0)
            FROM ledger.operations o JOIN ledger.postings p ON p.space_id = o.space_id AND p.operation_id = o.id
            LEFT JOIN ledger.operations original ON original.space_id = o.space_id AND original.id = o.reverses_id
            LEFT JOIN budgets.family_movements m ON m.space_id = o.space_id AND m.id = o.id
            LEFT JOIN budgets.shared_purchases purchase ON purchase.space_id = o.space_id AND purchase.id = o.id
            LEFT JOIN budgets.purchase_settlements settlement ON settlement.space_id = o.space_id AND settlement.id = o.id
            WHERE o.space_id = $1 AND o.booked_on < $3 AND p.account_id IS NOT NULL
            """, spaceId, from, until);
        object statistics;
        await using (var row = await totals.ExecuteReaderAsync(cancellation))
        {
            await row.ReadAsync(cancellation);
            statistics = new { from, until, openingKopecks = row.GetDecimal(0), closingKopecks = row.GetDecimal(1),
                incomeKopecks = row.GetDecimal(2), expenseKopecks = row.GetDecimal(3), contributionsKopecks = row.GetDecimal(4),
                distributedKopecks = row.GetDecimal(5), adjustmentsKopecks = row.GetDecimal(6), compensationNetKopecks = row.GetDecimal(7) };
        }

        await using var plan = Command(transaction, """
            SELECT version, goal_kopecks FROM budgets.family_plans WHERE space_id = $1 AND month = $2 ORDER BY version DESC LIMIT 1
            """, spaceId, month);
        var version = 0;
        long? goal = null;
        await using (var row = await plan.ExecuteReaderAsync(cancellation))
            if (await row.ReadAsync(cancellation)) { version = row.GetInt32(0); goal = row.GetInt64(1); }

        await using var progress = Command(transaction, """
            WITH movements AS (
                SELECT m.actor_id, sum(CASE WHEN o.debit_account_id IS NOT NULL THEN o.amount_kopecks ELSE -o.amount_kopecks END) AS actual
                FROM budgets.family_movements m JOIN ledger.operations o USING (space_id, id)
                WHERE m.space_id = $1 AND m.kind IN ('contribution', 'release') AND o.booked_on >= $2 AND o.booked_on < $3
                GROUP BY m.actor_id
            ), custody AS (
                SELECT user_id, sum(amount_kopecks) AS held FROM budgets.family_custody WHERE space_id = $1 GROUP BY user_id
            )
            SELECT m.user_id, u.login, r.fixed_kopecks, r.basis_points, COALESCE(v.actual, 0), COALESCE(c.held, 0)
            FROM identity.family_members m JOIN identity.users u ON u.id = m.user_id
            LEFT JOIN budgets.family_rules r ON r.space_id = m.space_id AND r.member_id = m.user_id AND r.month = $2 AND r.version = $4
            LEFT JOIN movements v ON v.actor_id = m.user_id
            LEFT JOIN custody c ON c.user_id = m.user_id
            WHERE m.space_id = $1 AND (v.actual IS NOT NULL OR c.held > 0 OR r.member_id IS NOT NULL
                OR (m.role <> 'observer' AND m.revoked_at IS NULL))
            ORDER BY u.login
            """, spaceId, month, month.AddMonths(1), version);
        var members = new List<object>();
        int? ownRate = null;
        decimal actual = 0;
        await using (var reader = await progress.ExecuteReaderAsync(cancellation))
            while (await reader.ReadAsync(cancellation))
            {
                var member = reader.GetGuid(0);
                var contributed = reader.GetDecimal(4);
                actual += contributed;
                var rate = reader.IsDBNull(3) ? (int?)null : reader.GetInt32(3);
                if (member == actor) ownRate = rate;
                members.Add(new { id = member, login = reader.GetString(1), fixedKopecks = reader.IsDBNull(2) ? (long?)null : reader.GetInt64(2),
                    basisPoints = rate, contributedKopecks = contributed, progressPercent = Percent(contributed, goal),
                    heldKopecks = reader.GetDecimal(5) });
            }

        decimal? ownGoal = null;
        if (ownRate is int basisPoints)
        {
            await using var income = Command(transaction, """
                SELECT COALESCE(sum(CASE WHEN o.kind = 'income' THEN o.amount_kopecks ELSE -o.amount_kopecks END), 0)
                FROM identity.spaces s JOIN ledger.operations o ON o.space_id = s.id
                LEFT JOIN ledger.operations original ON original.space_id = o.space_id AND original.id = o.reverses_id
                WHERE s.kind = 'personal' AND s.owner_id = $1 AND o.booked_on >= $2 AND o.booked_on < $3
                    AND (o.kind = 'income' OR original.kind = 'income')
                """, actor, month, month.AddMonths(1));
            var net = (decimal)(await income.ExecuteScalarAsync(cancellation))!;
            ownGoal = decimal.Round(Math.Max(0, net) * basisPoints / 10000, 0, MidpointRounding.AwayFromZero);
        }
        return Results.Ok(new { access.Mode, statistics, month, version, goalKopecks = goal, contributedKopecks = actual,
            progressPercent = Percent(actual, goal), members, ownGoalKopecks = ownGoal,
            closed = await IsClosedAsync(transaction, spaceId, month, cancellation) });
    }

    private static decimal? Percent(decimal amount, long? goal) =>
        goal is > 0 ? decimal.Round(amount / goal.Value * 100, 2, MidpointRounding.AwayFromZero) : null;
}
