using System.Security.Claims;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Npgsql;
using static LedgerStore;

internal sealed record PurchasePart(decimal Quantity, Guid? MemberId);
internal sealed record PurchaseLine(string? Name, decimal Quantity, long TotalKopecks, string? Category, PurchasePart[]? Parts, Guid? BudgetId);
internal sealed record SharedPurchase(Guid Id, Guid AccountId, Guid PayerId, bool PaidFromFamily, DateOnly BookedOn,
    long TotalKopecks, string? FiscalKey, PurchaseLine[]? Lines, bool RememberRules,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] Guid? ReceiptId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] Guid? ExistingPaymentId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool SeparatePayment = false);
internal sealed record PurchaseSettlement(Guid Id, Guid PurchaseId, Guid MemberId, string? Direction,
    Guid AccountId, DateOnly BookedOn, long AmountKopecks);
internal sealed record AssignedPart(decimal Quantity, Guid? MemberId, long AmountKopecks);
internal sealed record AssignedLine(int Row, string Name, string? Category, AssignedPart[] Parts, Guid? BudgetId);
internal sealed record PurchaseView(Guid Id, Guid PayerId, bool PaidFromFamily, DateOnly BookedOn,
    long TotalKopecks, long FamilyKopecks, AssignedLine[] Lines);

internal static partial class SharedPurchases
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    public static void Map(RouteGroupBuilder family)
    {
        family.MapPost("/purchases", RecordAsync);
        family.MapPost("/purchases/preview", PreviewAsync);
        family.MapGet("/purchases", ListAsync);
        family.MapGet("/purchases/rules", RulesAsync);
        family.MapPost("/purchases/settlements", SettleAsync);
        family.MapPost("/purchases/refunds", RefundAsync);
    }

    private static PurchaseView? Allocate(SharedPurchase purchase)
    {
        if (purchase.Id == Guid.Empty || purchase.AccountId == Guid.Empty || purchase.PayerId == Guid.Empty ||
            purchase.BookedOn == default || purchase.BookedOn > FamilyMoney.Today || purchase.TotalKopecks <= 0 ||
            purchase.FiscalKey is { } key && !Regex.IsMatch(key, @"\A[0-9]{1,20}:[0-9]{1,20}:[0-9]{1,20}\z") ||
            purchase.Lines is not { Length: > 0 and <= 1000 } lines) return null;

        var result = new List<AssignedLine>();
        decimal total = 0;
        decimal family = 0;
        foreach (var line in lines)
        {
            if (line?.Name?.Trim() is not { Length: > 0 and <= 240 } name || name.Contains('\0') ||
                line.Category is { Length: > 100 } || line.Category?.Contains('\0') == true ||
                line.TotalKopecks < 0 || !ValidQuantity(line.Quantity) ||
                line.Parts is not { Length: > 0 and <= 6 } parts ||
                parts.Any(p => p is null || p.MemberId == Guid.Empty || !ValidQuantity(p.Quantity)) ||
                line.BudgetId == Guid.Empty || line.BudgetId != null && !parts.Any(p => p.MemberId is null) ||
                parts.Select(p => p.MemberId).Distinct().Count() != parts.Length ||
                parts.Sum(p => p.Quantity) != line.Quantity) return null;

            var denominator = new BigInteger(line.Quantity * 1_000_000);
            var amounts = new long[parts.Length];
            var remainders = new BigInteger[parts.Length];
            for (var index = 0; index < parts.Length; index++)
            {
                var weight = new BigInteger(parts[index].Quantity * 1_000_000);
                amounts[index] = (long)BigInteger.DivRem(line.TotalKopecks * weight, denominator, out remainders[index]);
            }
            var left = (int)(line.TotalKopecks - amounts.Sum());
            foreach (var index in Enumerable.Range(0, parts.Length).OrderByDescending(i => remainders[i]).Take(left))
                amounts[index]++;
            var assigned = parts.Select((p, i) => new AssignedPart(p.Quantity, p.MemberId, amounts[i])).ToArray();
            result.Add(new(result.Count, name, line.Category?.Trim(), assigned, line.BudgetId));
            total += line.TotalKopecks;
            family += assigned.Where(p => p.MemberId is null).Sum(p => (decimal)p.AmountKopecks);
        }
        return total == purchase.TotalKopecks && family > 0
            ? new(purchase.Id, purchase.PayerId, purchase.PaidFromFamily, purchase.BookedOn, purchase.TotalKopecks,
                (long)family, result.ToArray()) : null;
    }

    private static bool ValidQuantity(decimal quantity) =>
        quantity is > 0 and <= 1_000_000 && decimal.Round(quantity, 6) == quantity;

    private static async Task<IResult> PreviewAsync(Guid spaceId, SharedPurchase input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" })
            return Results.NotFound();
        return Allocate(input) is { } allocation ? Results.Ok(allocation) : Results.BadRequest();
    }

    private static async Task<IResult> RecordAsync(Guid spaceId, SharedPurchase input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.ReceiptId == Guid.Empty || input.ExistingPaymentId == Guid.Empty ||
            (input.ExistingPaymentId != null && input.ReceiptId == null)) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" } access)
            return Results.NotFound();
        if (input.PaidFromFamily && access.Mode != "bank") return Results.BadRequest();
        if (!input.PaidFromFamily && input.PayerId != actor) return Results.NotFound();
        var personalSpace = !input.PaidFromFamily || input.ReceiptId != null
            ? await LockPersonalAsync(transaction, actor, cancellation) : Guid.Empty;
        var paymentSpace = input.PaidFromFamily ? spaceId : personalSpace;
        ReceiptSource? source = null;
        if (input.ReceiptId is Guid receiptId)
        {
            source = await ReceiptItems.LoadAsync(transaction, personalSpace, receiptId, cancellation);
            if (source is null) return Results.NotFound();
            if (source.Draft.OperationType != 1 || !MatchesReceipt(input, source.Draft))
                return Results.BadRequest(new { code = "receipt_line_mismatch" });
            input = input with { Id = input.ExistingPaymentId ?? receiptId, FiscalKey = source.FiscalKey };
        }
        if (Allocate(input) is not { } view) return Results.BadRequest(new { code = "invalid_purchase_split" });
        var definition = JsonSerializer.Serialize(input, Json);
        await using var replay = Command(transaction, """
            SELECT actor_id = $3 AND definition = $4::jsonb FROM budgets.shared_purchases WHERE space_id = $1 AND id = $2
            """, spaceId, input.Id, actor, definition);
        if (await replay.ExecuteScalarAsync(cancellation) is bool matches)
            return matches ? Results.Ok(new { input.Id }) : Results.Conflict();
        if (source is not null && source.Draft.State != "ready") return Results.Conflict();
        if (await FamilyMoney.IsClosedAsync(transaction, spaceId, input.BookedOn, cancellation)) return Results.Conflict();

        var members = await FamilyEndpoints.ListMembersAsync(transaction, spaceId, cancellation);
        var writers = members.Where(m => m.Role != "observer").Select(m => m.Id).ToHashSet();
        if (!writers.Contains(input.PayerId) || view.Lines.SelectMany(line => line.Parts).Any(p =>
                p.MemberId is Guid id && !writers.Contains(id))) return Results.BadRequest();
        if (paymentSpace == Guid.Empty || !await OwnsAccountAsync(transaction, paymentSpace, input.AccountId, cancellation))
            return Results.NotFound();
        if (source is not null)
        {
            if (input.ExistingPaymentId is Guid existing && (await ReceiptItems.CandidatesAsync(transaction,
                    paymentSpace, input.AccountId, source.Draft, cancellation, existing,
                    input.PaidFromFamily && !access.Manages ? actor : null)).Count != 1)
                return Results.Conflict(new { code = "receipt_match_changed" });
            if (input.ExistingPaymentId == null && !input.SeparatePayment && await ReceiptItems.HasSimilarPaymentAsync(
                    transaction, paymentSpace, input.AccountId, source.Draft, cancellation))
                return Results.Conflict(new { code = "possible_receipt_duplicate" });
        }

        var projected = input.PaidFromFamily ? view : view with
        {
            TotalKopecks = view.FamilyKopecks,
            Lines = view.Lines.Where(l => l.Parts.Any(p => p.MemberId is null))
                .Select((l, index) => l with { Row = index, Parts = l.Parts.Where(p => p.MemberId is null).ToArray() }).ToArray()
        };
        try
        {
            if (input.ExistingPaymentId == null)
                await InsertAsync(transaction, paymentSpace, input.Id, actor,
                    new("expense", input.TotalKopecks, null, input.AccountId, "expense", input.BookedOn, null, null), cancellation);
            if (source is not null)
                await ReceiptItems.LinkAsync(transaction, source, paymentSpace, input.AccountId, input.Id, definition, cancellation);
            await using var add = Command(transaction, """
                INSERT INTO budgets.shared_purchases(space_id, id, actor_id, payment_space_id, booked_on, paid_from_family,
                    family_kopecks, fiscal_key, definition, family_view)
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8::text, $9::jsonb, $10::jsonb)
                """, spaceId, input.Id, actor, paymentSpace, input.BookedOn, input.PaidFromFamily, view.FamilyKopecks,
                input.FiscalKey, definition, JsonSerializer.Serialize(projected, Json));
            await add.ExecuteNonQueryAsync(cancellation);

            foreach (var budget in view.Lines.Where(l => l.BudgetId.HasValue).GroupBy(l => l.BudgetId!.Value))
            {
                var amount = budget.SelectMany(l => l.Parts).Where(p => p.MemberId is null).Sum(p => p.AmountKopecks);
                if (amount == 0) continue;
                await using var take = Command(transaction, """
                    INSERT INTO budgets.shared_purchase_budgets(space_id, purchase_id, budget_id, amount_kopecks)
                    VALUES ($1, $2, $3, $4)
                    """, spaceId, input.Id, budget.Key, amount);
                await take.ExecuteNonQueryAsync(cancellation);
            }

            if (input.PaidFromFamily)
            {
                var personal = view.Lines.SelectMany(l => l.Parts)
                    .Where(p => p.MemberId != null && p.AmountKopecks > 0).GroupBy(p => p.MemberId!.Value);
                foreach (var member in personal)
                    await AddDebtAsync(transaction, spaceId, input.Id, member.Key, "to_family",
                        member.Sum(p => p.AmountKopecks), cancellation);
            }
            else
            {
                await AddDebtAsync(transaction, spaceId, input.Id, actor, "from_family", view.FamilyKopecks, cancellation);
            }

            if (input.RememberRules)
                foreach (var line in view.Lines.Where(l => l.Parts.Length == 1))
                {
                    await using var rule = Command(transaction, """
                        INSERT INTO budgets.purchase_rules(space_id, user_id, product_key, family, category, budget_id)
                        VALUES ($1, $2, $3, $4, $5::text, $6::uuid)
                        ON CONFLICT (space_id, user_id, product_key) DO UPDATE
                        SET family = EXCLUDED.family, category = EXCLUDED.category, budget_id = EXCLUDED.budget_id
                        """, spaceId, actor, ProductKey(line.Name), line.Parts[0].MemberId is null, line.Category, line.BudgetId);
                    await rule.ExecuteNonQueryAsync(cancellation);
                }
            await transaction.CommitAsync(cancellation);
            return Results.Json(new { input.Id }, statusCode: 201);
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.UniqueViolation
            or PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "purchase_conflict" });
        }
    }

    private static bool MatchesReceipt(SharedPurchase purchase, ReceiptDraft draft)
    {
        if (purchase.TotalKopecks != draft.AmountKopecks || purchase.BookedOn != draft.BookedOn || purchase.Lines == null ||
            draft.Items == null || purchase.Lines.Length != draft.Items.Length) return false;
        return purchase.Lines.Zip(draft.Items).All(pair => pair.First is not null && pair.First.Name == pair.Second.Name &&
            pair.First.Quantity == pair.Second.Quantity && pair.First.TotalKopecks == pair.Second.TotalKopecks);
    }

    internal static string ProductKey(string name) => Regex.Replace(name.Trim().ToLowerInvariant(), @"\s+", " ");

    private static async Task AddDebtAsync(NpgsqlTransaction transaction, Guid spaceId, Guid purchaseId, Guid member,
        string direction, long amount, CancellationToken cancellation)
    {
        await using var command = Command(transaction, """
            INSERT INTO budgets.purchase_obligations(space_id, purchase_id, member_id, direction, original_kopecks, remaining_kopecks)
            VALUES ($1, $2, $3, $4, $5, $5)
            """, spaceId, purchaseId, member, direction, amount);
        await command.ExecuteNonQueryAsync(cancellation);
    }

    private static async Task<IResult> ListAsync(Guid spaceId, ClaimsPrincipal principal, NpgsqlDataSource data,
        CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { } access) return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT p.family_view, CASE WHEN p.actor_id = $2 AND NOT p.paid_from_family THEN p.definition ELSE NULL END,
                COALESCE((SELECT jsonb_agg(jsonb_build_object('memberId', d.member_id, 'direction', d.direction,
                    'originalKopecks', d.original_kopecks, 'remainingKopecks', d.remaining_kopecks) ORDER BY d.member_id)
                    FROM budgets.purchase_obligations d WHERE d.space_id = p.space_id AND d.purchase_id = p.id), '[]'::jsonb),
                COALESCE((SELECT sum(CASE WHEN p.paid_from_family OR p.actor_id = $2 THEN r.amount_kopecks ELSE r.family_kopecks END)
                    FROM budgets.shared_purchase_refunds r WHERE r.space_id = p.space_id AND r.purchase_id = p.id), 0),
                p.actor_id = $2 OR (p.paid_from_family AND $3)
            FROM budgets.shared_purchases p WHERE p.space_id = $1
            ORDER BY p.booked_on DESC, p.id DESC LIMIT 50
            """, spaceId, actor, access.Manages);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        var result = new List<object>();
        while (await reader.ReadAsync(cancellation))
            result.Add(new { purchase = JsonSerializer.Deserialize<PurchaseView>(reader.GetString(0), Json),
                ownPurchase = reader.IsDBNull(1) ? null : Allocate(JsonSerializer.Deserialize<SharedPurchase>(reader.GetString(1), Json)!),
                obligations = JsonSerializer.Deserialize<JsonElement>(reader.GetString(2)), refundedKopecks = reader.GetDecimal(3),
                canRefund = access.Role != "observer" && reader.GetBoolean(4) });
        return Results.Ok(result);
    }

    private static async Task<IResult> RulesAsync(Guid spaceId, ClaimsPrincipal principal, NpgsqlDataSource data,
        CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" })
            return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT product_key, family, category, budget_id FROM budgets.purchase_rules WHERE space_id = $1 AND user_id = $2
            """, spaceId, actor);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        var result = new List<object>();
        while (await reader.ReadAsync(cancellation))
            result.Add(new { productKey = reader.GetString(0), family = reader.GetBoolean(1), category = NullableText(reader, 2),
                budgetId = NullableId(reader, 3) });
        return Results.Ok(result);
    }

    private static async Task<Guid> LockPersonalAsync(NpgsqlTransaction transaction, Guid actor, CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT id FROM identity.spaces WHERE kind = 'personal' AND owner_id = $1 FOR UPDATE
            """, actor);
        return await query.ExecuteScalarAsync(cancellation) is Guid id ? id : Guid.Empty;
    }

    private static async Task<bool> OwnsAccountAsync(NpgsqlTransaction transaction, Guid spaceId, Guid accountId,
        CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT 1 FROM ledger.accounts WHERE space_id = $1 AND id = $2
            """, spaceId, accountId);
        return await query.ExecuteScalarAsync(cancellation) is 1;
    }

    private static async Task<IResult> SettleAsync(Guid spaceId, PurchaseSettlement input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (input.Id == Guid.Empty || input.PurchaseId == Guid.Empty || input.MemberId == Guid.Empty ||
            input.AccountId == Guid.Empty || input.AmountKopecks <= 0 || input.BookedOn == default ||
            input.BookedOn > FamilyMoney.Today || input.Direction is not ("to_family" or "from_family"))
            return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await FamilyEndpoints.AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer", Mode: "bank" })
            return Results.NotFound();
        var incoming = input.Direction == "to_family";
        if (!incoming && actor != input.MemberId) return Results.NotFound();
        var json = JsonSerializer.Serialize(input, Json);
        await using var replay = Command(transaction, """
            SELECT actor_id = $3 AND definition = $4::jsonb FROM budgets.purchase_settlements WHERE space_id = $1 AND id = $2
            """, spaceId, input.Id, actor, json);
        if (await replay.ExecuteScalarAsync(cancellation) is bool matches)
            return matches ? Results.Ok(new { input.Id }) : Results.Conflict();
        if (await FamilyMoney.IsClosedAsync(transaction, spaceId, input.BookedOn, cancellation)) return Results.Conflict();
        var personal = await LockPersonalAsync(transaction, actor, cancellation);
        if (personal == Guid.Empty || !await OwnsAccountAsync(transaction, personal, input.AccountId, cancellation))
            return Results.NotFound();

        await using var adjust = Command(transaction, """
            UPDATE budgets.purchase_obligations d SET remaining_kopecks = remaining_kopecks - $5
            FROM budgets.shared_purchases p
            WHERE d.space_id = $1 AND d.purchase_id = $2 AND d.member_id = $3 AND d.direction = $4
                AND d.remaining_kopecks >= $5 AND p.space_id = d.space_id AND p.id = d.purchase_id AND p.booked_on <= $6
            RETURNING CASE WHEN p.paid_from_family THEN (p.definition->>'accountId')::uuid ELSE p.space_id END
            """, spaceId, input.PurchaseId, input.MemberId, input.Direction, input.AmountKopecks, input.BookedOn);
        if (await adjust.ExecuteScalarAsync(cancellation) is not Guid familyAccount)
            return Results.Conflict(new { code = "settlement_exceeds_remaining" });
        try
        {
            await InsertAsync(transaction, spaceId, input.Id, actor, SettlementEntry(familyAccount, input, incoming), cancellation);
            await InsertAsync(transaction, personal, input.Id, actor, SettlementEntry(input.AccountId, input, !incoming), cancellation);
            await using var save = Command(transaction, """
                INSERT INTO budgets.purchase_settlements(space_id, id, purchase_id, actor_id, member_id, direction,
                    private_space_id, definition) VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb)
                """, spaceId, input.Id, input.PurchaseId, actor, input.MemberId, input.Direction, personal, json);
            await save.ExecuteNonQueryAsync(cancellation);
            await transaction.CommitAsync(cancellation);
            return Results.Json(new { input.Id }, statusCode: 201);
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.UniqueViolation
            or PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "settlement_conflict" });
        }
    }

    private static JournalEntry SettlementEntry(Guid account, PurchaseSettlement input, bool incoming) =>
        new("family-movement", input.AmountKopecks, incoming ? account : null, incoming ? null : account,
            "family", input.BookedOn, null, null);
}
