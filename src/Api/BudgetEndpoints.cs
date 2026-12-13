using System.Security.Claims;
using System.Text.Json.Serialization;

internal static class BudgetEndpoints
{
    public static void Map(WebApplication app)
    {
        var space = app.MapGroup("/api/v1/spaces/{spaceId:guid}").RequireAuthorization();
        space.MapGet("/budgets", ListAsync);
        space.MapGet("/budgets/{budgetId:guid}/coverage", PreviewCoverageAsync);
        space.MapPost("/budgets", async (Guid spaceId, CreateBudget request, ClaimsPrincipal principal,
            BudgetStore store, CancellationToken cancellation) =>
        {
            var name = request.Name?.Trim();
            return ValidName(request.Id, name)
                ? LedgerEndpoints.ToResponse(await store.CreateBudgetAsync(spaceId, MobileIdentity.UserId(principal),
                    new(request.Id, name!), cancellation))
                : InvalidCommand();
        });
        space.MapPost("/budgets/allocations", AllocateAsync);
        space.MapGet("/categories", async (Guid spaceId, ClaimsPrincipal principal, BudgetStore store,
            CancellationToken cancellation) =>
        {
            var categories = await store.ListCategoriesAsync(spaceId, MobileIdentity.UserId(principal), cancellation);
            return categories is null ? Results.NotFound() : Results.Ok(categories);
        });
        space.MapPost("/categories", async (Guid spaceId, CreateCategory request, ClaimsPrincipal principal,
            BudgetStore store, CancellationToken cancellation) =>
        {
            var name = request.Name?.Trim();
            return ValidName(request.Id, name) && request.ParentId != Guid.Empty && request.ParentId != request.Id
                ? LedgerEndpoints.ToResponse(await store.CreateCategoryAsync(spaceId, MobileIdentity.UserId(principal),
                    new(request.Id, name!, request.ParentId), cancellation))
                : InvalidCommand();
        });
    }

    private static async Task<IResult> ListAsync(Guid spaceId, ClaimsPrincipal principal, BudgetStore store,
        CancellationToken cancellation)
    {
        var overview = await store.ReadOverviewAsync(spaceId, MobileIdentity.UserId(principal), cancellation);
        return overview is null ? Results.NotFound() : Results.Ok(overview);
    }

    private static async Task<IResult> PreviewCoverageAsync(Guid spaceId, Guid budgetId, ClaimsPrincipal principal,
        BudgetStore store, CancellationToken cancellation)
    {
        var overview = await store.ReadOverviewAsync(spaceId, MobileIdentity.UserId(principal), cancellation);
        var target = overview?.Budgets.Find(budget => budget.Id == budgetId);
        if (overview is null || target is null)
        {
            return Results.NotFound();
        }

        var sources = new List<BudgetCoverageSource>();
        if (target.DeficitKopecks > 0)
        {
            if (overview.AvailableToAllocateKopecks > 0)
            {
                sources.Add(new(null, Math.Min(target.DeficitKopecks, overview.AvailableToAllocateKopecks)));
            }

            foreach (var source in overview.Budgets.Where(budget => budget.Id != target.Id && budget.BalanceKopecks > 0))
            {
                sources.Add(new(source.Id, Math.Min(target.DeficitKopecks, source.BalanceKopecks)));
            }
        }

        return Results.Ok(new { budgetId, target.DeficitKopecks, sources });
    }

    private static async Task<IResult> AllocateAsync(Guid spaceId, AllocateBudget request, ClaimsPrincipal principal,
        BudgetStore store, CancellationToken cancellation)
    {
        if (request.Id == Guid.Empty || request.AmountKopecks is not > 0 ||
            request.FromBudgetId == Guid.Empty || request.ToBudgetId == Guid.Empty || request.FromBudgetId == request.ToBudgetId)
        {
            return InvalidCommand();
        }

        return LedgerEndpoints.ToResponse(await store.AllocateAsync(spaceId, MobileIdentity.UserId(principal), request, cancellation));
    }

    private static bool ValidName(Guid id, string? name) =>
        id != Guid.Empty && name is { Length: > 0 and <= 120 } && !name.Contains('\0');

    private static IResult InvalidCommand() => Results.BadRequest(new { code = "invalid_budget_command" });
}

internal sealed record CreateBudget(Guid Id, string? Name);
internal sealed record CreateCategory(Guid Id, string? Name, Guid? ParentId);
internal sealed record AllocateBudget(Guid Id, Guid? FromBudgetId, Guid? ToBudgetId,
    [property: JsonNumberHandling(JsonNumberHandling.Strict)] long? AmountKopecks);
internal sealed record BudgetCoverageSource(Guid? FromBudgetId, decimal UpToKopecks);
