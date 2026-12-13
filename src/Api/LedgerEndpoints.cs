using System.Globalization;
using System.Security.Claims;
using System.Text.Json.Serialization;

internal static class LedgerEndpoints
{
    public static void Map(WebApplication app)
    {
        var space = app.MapGroup("/api/v1/spaces/{spaceId:guid}").RequireAuthorization();
        space.MapGet("/overview", async (Guid spaceId, ClaimsPrincipal principal, LedgerStore store, CancellationToken cancellation) =>
            await store.ReadPersonalOverviewAsync(spaceId, MobileIdentity.UserId(principal), cancellation) is { } overview
                ? (IResult)Results.Ok(overview) : Results.NotFound());
        space.MapGet("/statistics", LedgerStatistics.ReadAsync);
        space.MapGet("/accounts", ListAccountsAsync);
        space.MapPost("/accounts", CreateAccountAsync);
        space.MapGet("/operations", ListOperationsAsync);
        space.MapPost("/operations", PostOperationAsync);
        space.MapGet("/income/{id:guid}/reversal-preview", async (Guid spaceId, Guid id, ClaimsPrincipal principal,
            LedgerStore store, CancellationToken cancellation) =>
            ToResponse(await store.ReversalPreviewAsync(spaceId, MobileIdentity.UserId(principal), id, cancellation)));
        space.MapGet("/accounts/{accountId:guid}/reconciliation", PreviewReconciliationAsync);
        space.MapPost("/accounts/{accountId:guid}/reconciliation", ReconcileAsync);
    }

    private static async Task<IResult> ListOperationsAsync(Guid spaceId, [AsParameters] LedgerJournalQuery query,
        ClaimsPrincipal principal, LedgerStore store, CancellationToken cancellation)
    {
        var limit = query.Limit ?? 50;
        if (limit is < 1 or > 100 || query.From > query.To || query.AccountId == Guid.Empty ||
            query.Kind is not (null or "opening" or "income" or "expense" or "transfer" or "adjustment" or "reversal" or "family-movement") ||
            !LedgerCursor.TryParse(query.Cursor, out var cursor))
        {
            return InvalidCommand();
        }

        var page = await store.ListOperationsAsync(spaceId, MobileIdentity.UserId(principal), query, cursor, limit, cancellation);
        return page is null ? Results.NotFound() : Results.Ok(page);
    }

    private static async Task<IResult> PreviewReconciliationAsync(Guid spaceId, Guid accountId, long? actualBalanceKopecks,
        ClaimsPrincipal principal, LedgerStore store, CancellationToken cancellation)
    {
        var balance = await store.ReadReconciliationAsync(spaceId, MobileIdentity.UserId(principal), accountId, cancellation);
        return balance is null ? Results.NotFound() : Results.Ok(new
        {
            accountId,
            currency = "RUB",
            balance.BookBalanceKopecks,
            balance.JournalBalanceKopecks,
            balancesMatch = balance.BookBalanceKopecks == balance.JournalBalanceKopecks,
            actualBalanceKopecks,
            differenceKopecks = (decimal?)actualBalanceKopecks - balance.BookBalanceKopecks
        });
    }

    private static async Task<IResult> ReconcileAsync(Guid spaceId, Guid accountId, ReconcileLedgerAccount request,
        ClaimsPrincipal principal, LedgerStore store, CancellationToken cancellation)
    {
        var reason = request.Reason?.Trim();
        var comment = request.Comment?.Trim();
        if (request.Id == Guid.Empty || request.BookedOn == default || request.ExpectedBalanceKopecks is null ||
            request.ActualBalanceKopecks is null || reason is not { Length: > 0 and <= 240 } || reason.Contains('\0') ||
            comment is { Length: > 500 } || comment?.Contains('\0') == true)
        {
            return InvalidCommand();
        }

        return ToResponse(await store.ReconcileAsync(spaceId, MobileIdentity.UserId(principal), accountId,
            request with { Reason = reason, Comment = string.IsNullOrEmpty(comment) ? null : comment }, cancellation));
    }

    private static async Task<IResult> ListAccountsAsync(Guid spaceId, ClaimsPrincipal principal,
        LedgerStore store, CancellationToken cancellation)
    {
        var accounts = await store.ListAccountsAsync(spaceId, MobileIdentity.UserId(principal), cancellation);
        return accounts is null ? Results.NotFound() : Results.Ok(new { currency = "RUB", accounts });
    }

    private static async Task<IResult> CreateAccountAsync(Guid spaceId, ClaimsPrincipal principal,
        CreateLedgerAccount request, LedgerStore store, CancellationToken cancellation)
    {
        var name = request.Name?.Trim();
        if (request.Id == Guid.Empty || name is not { Length: > 0 and <= 120 } || name.Contains('\0') ||
            request.Kind is not ("bank" or "cash" or "savings" or "deposit" or "shared" or "custom") ||
            request.OpenedOn == default || request.OpeningKopecks is null or long.MinValue)
        {
            return InvalidCommand();
        }

        return ToResponse(await store.CreateAccountAsync(spaceId, MobileIdentity.UserId(principal),
            request with { Name = name }, cancellation));
    }

    private static async Task<IResult> PostOperationAsync(Guid spaceId, ClaimsPrincipal principal,
        PostLedgerOperation request, LedgerStore store, CancellationToken cancellation)
    {
        var reason = request.Reason?.Trim();
        var valid = request.Kind switch
        {
            "income" => request.FromAccountId is null && IsId(request.ToAccountId),
            "expense" => IsId(request.FromAccountId) && request.ToAccountId is null,
            "transfer" => IsId(request.FromAccountId) && IsId(request.ToAccountId) &&
                          request.FromAccountId != request.ToAccountId,
            "reversal" => request.AmountKopecks is null && request.FromAccountId is null &&
                          request.ToAccountId is null && IsId(request.ReversesId) &&
                          request.ReversesId != request.Id && reason is { Length: > 0 and <= 240 } &&
                          !reason.Contains('\0'),
            _ => false
        };
        if (!valid || request.Id == Guid.Empty || request.BookedOn == default ||
            (request.Kind != "income" && request.IncomePlan != null) ||
            (request.Kind != "reversal" && request.ReversalPreview != null) ||
            request.BudgetId == Guid.Empty || request.CategoryId == Guid.Empty ||
            (request.Kind != "expense" && (request.BudgetId is not null || request.CategoryId is not null)) ||
            (request.Kind != "reversal" &&
             (request.ReversesId is not null || request.Reason is not null || request.AmountKopecks is not > 0)))
        {
            return InvalidCommand();
        }

        return ToResponse(await store.PostOperationAsync(spaceId, MobileIdentity.UserId(principal),
            request with { Reason = reason }, cancellation));
    }

    private static bool IsId(Guid? id) => id.HasValue && id.Value != Guid.Empty;

    private static IResult InvalidCommand() => Results.BadRequest(new { code = "invalid_ledger_command" });

    internal static IResult ToResponse<T>(LedgerWrite<T> write) => write.Status switch
    {
        StatusCodes.Status201Created => Results.Json(write.Value, statusCode: write.Status),
        StatusCodes.Status200OK => Results.Ok(write.Value),
        StatusCodes.Status400BadRequest => InvalidCommand(),
        StatusCodes.Status404NotFound => Results.NotFound(),
        _ => Results.Conflict(new { code = write.Code })
    };
}

internal sealed record CreateLedgerAccount(Guid Id, string? Name, string? Kind, DateOnly OpenedOn,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long? OpeningKopecks);
internal sealed record PostLedgerOperation(Guid Id, string? Kind, DateOnly BookedOn,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long? AmountKopecks,
    Guid? FromAccountId, Guid? ToAccountId, Guid? ReversesId, string? Reason, Guid? BudgetId, Guid? CategoryId,
    IncomePlan? IncomePlan, ReversalImpact[]? ReversalPreview);

internal sealed record ReconcileLedgerAccount(Guid Id, DateOnly BookedOn,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long? ExpectedBalanceKopecks,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long? ActualBalanceKopecks,
    string? Reason, string? Comment);

internal sealed record LedgerJournalQuery(DateOnly? From, DateOnly? To, Guid? AccountId, string? Kind, int? Limit, string? Cursor);

internal sealed record LedgerCursor(DateOnly BookedOn, Guid Id)
{
    public override string ToString() => FormattableString.Invariant($"{BookedOn:yyyy-MM-dd}/{Id:D}");

    public static bool TryParse(string? value, out LedgerCursor? cursor)
    {
        cursor = null;
        if (value is null)
        {
            return true;
        }

        if (value.Length != 47 || value[10] != '/' ||
            !DateOnly.TryParseExact(value.AsSpan(0, 10), "yyyy-MM-dd", CultureInfo.InvariantCulture,
                DateTimeStyles.None, out var date) || !Guid.TryParseExact(value.AsSpan(11), "D", out var id))
        {
            return false;
        }

        cursor = new(date, id);
        return true;
    }
}
