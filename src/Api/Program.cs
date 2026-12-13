using Microsoft.AspNetCore.Diagnostics.HealthChecks;
using Microsoft.AspNetCore.Http.HttpResults;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Npgsql;

if (args is ["--healthcheck"])
{
    using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(3) };
    try
    {
        using var response = await client.GetAsync("http://127.0.0.1:8080/health/ready");
        return response.IsSuccessStatusCode ? 0 : 1;
    }
    catch (Exception exception) when (exception is HttpRequestException or OperationCanceledException)
    {
        return 1;
    }
}

var operatorCommand = args is ["--apply-identity-schema"] or ["--apply-ledger-schema"] or ["--issue-invitation", _];
var builder = WebApplication.CreateBuilder(operatorCommand ? [] : args);
builder.Services.AddOpenApi();
builder.Services.AddProblemDetails();
builder.Services.Configure<RouteHandlerOptions>(options => options.ThrowOnBadRequest = false);
MobileIdentity.AddServices(builder.Services);
builder.Services.AddSingleton<LedgerStore>();
builder.Services.AddSingleton<BudgetStore>();
builder.Services.AddHostedService<ReceiptWorker>();
builder.Services.AddSingleton<MailReceiptSync>();
builder.Services.AddHostedService(services => services.GetRequiredService<MailReceiptSync>());
builder.Services.AddSingleton<NpgsqlDataSource>(_ =>
{
    var configuration = builder.Configuration.GetRequiredSection("Database");
    var connection = new NpgsqlConnectionStringBuilder
    {
        Host = configuration["Host"],
        Port = configuration.GetValue("Port", 5432),
        Database = configuration["Name"],
        Username = configuration["Username"],
        Password = configuration["Password"],
        Timeout = 2,
        CommandTimeout = 2,
        MaxPoolSize = 8
    };
    if (builder.Environment.IsDevelopment())
    {
        connection.GssEncryptionMode = GssEncryptionMode.Disable;
    }
    return NpgsqlDataSource.Create(connection.ConnectionString);
});
builder.Services.AddHealthChecks().AddCheck<PostgresReadinessCheck>("postgres", timeout: TimeSpan.FromSeconds(3));

var app = builder.Build();
if (operatorCommand)
{
    if (args is ["--apply-ledger-schema"])
    {
        await app.Services.GetRequiredService<LedgerStore>().ApplySchemaAsync();
        return 0;
    }

    return await MobileIdentity.RunOperatorCommandAsync(args, app.Services);
}
app.UseExceptionHandler();
app.UseRateLimiter();
app.UseAuthentication();
app.UseAuthorization();
app.Use(async (context, next) =>
{
    if (context.Request.Path.StartsWithSegments("/api/v1/spaces") ||
        context.Request.Path.StartsWithSegments("/api/v1/families"))
        context.Response.Headers.CacheControl = "no-store";
    await next(context);
});
MobileIdentity.MapEndpoints(app);
LedgerEndpoints.Map(app);
BudgetEndpoints.Map(app);
IncomeDistribution.Map(app);
FamilyEndpoints.Map(app);
ReceiptEndpoints.Map(app);
MailReceiptSync.Map(app);
BankStatements.Map(app);
app.MapHealthChecks("/health/live", new HealthCheckOptions { Predicate = _ => false });
app.MapHealthChecks("/health/ready");

if (app.Environment.IsDevelopment())
{
    app.MapOpenApi();
    app.MapGet("/api/v1/demo/overview", ReadOverviewAsync).WithName("GetDemoOverview");
}

await app.RunAsync();
return 0;

static async Task<Ok<DemoOverview>> ReadOverviewAsync(NpgsqlDataSource data, CancellationToken cancellationToken)
{
    await using var query = data.CreateCommand("""
        SELECT id, booked_on, description, amount_kopecks
        FROM bootstrap_demo.operations
        ORDER BY booked_on DESC, id DESC
        """);
    await using var reader = await query.ExecuteReaderAsync(cancellationToken);
    var operations = new List<DemoOperation>();
    while (await reader.ReadAsync(cancellationToken))
    {
        operations.Add(new DemoOperation(
            reader.GetInt32(0), reader.GetFieldValue<DateOnly>(1), reader.GetString(2), reader.GetInt64(3)));
    }

    return TypedResults.Ok(new DemoOverview("RUB", operations.Sum(operation => operation.AmountKopecks), operations));
}

internal sealed class PostgresReadinessCheck(NpgsqlDataSource data) : IHealthCheck
{
    public async Task<HealthCheckResult> CheckHealthAsync(
        HealthCheckContext context, CancellationToken cancellationToken = default)
    {
        await using var command = data.CreateCommand("SELECT 1");
        return await command.ExecuteScalarAsync(cancellationToken) is 1
            ? HealthCheckResult.Healthy()
            : HealthCheckResult.Unhealthy();
    }
}

internal sealed record DemoOverview(string Currency, long BalanceKopecks, IReadOnlyList<DemoOperation> Operations);
internal sealed record DemoOperation(int Id, DateOnly BookedOn, string Description, long AmountKopecks);
