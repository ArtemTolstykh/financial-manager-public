using System.Text.Json;
using Npgsql;
using static LedgerStore;

internal sealed class ReceiptWorker(NpgsqlDataSource data, IConfiguration configuration, IWebHostEnvironment environment,
    ILogger<ReceiptWorker> log) : BackgroundService
{
    private static readonly Uri Endpoint = new("https://proverkacheka.com/api/v1/check/get");
    private readonly HttpClient http = new(new HttpClientHandler { AllowAutoRedirect = false })
        { Timeout = TimeSpan.FromSeconds(15), MaxResponseContentBufferSize = 512 * 1024 };

    private sealed record Work(Guid Id, ReceiptQr Qr, int Attempt);
    private sealed record Outcome(string State, string? Issue = null, ReceiptItem[]? Items = null, TimeSpan? RetryAfter = null);

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var fixture = environment.IsDevelopment() && configuration.GetValue<bool>("ReceiptProvider:UseFixture");
        var token = configuration["ReceiptProvider:Token"];
        if (!fixture && string.IsNullOrWhiteSpace(token)) return;
        while (!stoppingToken.IsCancellationRequested)
        {
            try
            {
                var work = await ClaimAsync(fixture, stoppingToken);
                if (work is null)
                {
                    await Task.Delay(TimeSpan.FromSeconds(2), stoppingToken);
                    continue;
                }
                var outcome = await FetchAsync(work, token, fixture, stoppingToken);
                await SaveAsync(work, outcome, fixture, stoppingToken);
            }
            catch (Exception exception) when (exception is NpgsqlException or TimeoutException)
            {
                log.LogWarning("Receipt queue temporarily unavailable.");
                await Task.Delay(TimeSpan.FromSeconds(5), stoppingToken);
            }
        }
    }

    private async Task<Work?> ClaimAsync(bool fixture, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        await using var due = Command(transaction, """
            SELECT 1 FROM receipts.drafts
            WHERE state IN ('queued', 'fetching', 'waiting') AND next_attempt <= now() AND qr IS NOT NULL LIMIT 1
            """);
        if (await due.ExecuteScalarAsync(cancellation) is null) return null;
        await using var gate = Command(transaction, "SELECT pg_try_advisory_xact_lock(194870514)");
        if (await gate.ExecuteScalarAsync(cancellation) is not true) return null;
        await using var paused = Command(transaction, "SELECT 1 FROM receipts.provider_pause WHERE until_at > now()");
        if (!fixture && await paused.ExecuteScalarAsync(cancellation) is not null) return null;
        await using var trim = Command(transaction, "DELETE FROM receipts.provider_attempts WHERE started_at <= now() - interval '24 hours'");
        await trim.ExecuteNonQueryAsync(cancellation);
        await using var quota = Command(transaction, "SELECT count(*) FROM receipts.provider_attempts");
        if (!fixture && (long)(await quota.ExecuteScalarAsync(cancellation))! >= 15) return null;
        await using var claim = Command(transaction, """
            UPDATE receipts.drafts AS d SET state = 'fetching', attempts = attempts + 1,
                next_attempt = now() + interval '2 minutes'
            WHERE d.id = (
                SELECT id FROM receipts.drafts
                WHERE state IN ('queued', 'fetching', 'waiting') AND next_attempt <= now() AND qr IS NOT NULL
                ORDER BY next_attempt, created_at FOR UPDATE SKIP LOCKED LIMIT 1
            ) RETURNING id, qr, attempts
            """);
        Work? work = null;
        await using (var row = await claim.ExecuteReaderAsync(cancellation))
            if (await row.ReadAsync(cancellation) && ReceiptQr.Parse(row.GetString(1)) is { } qr)
                work = new(row.GetGuid(0), qr, row.GetInt32(2));
        if (work is null) return null;
        await using var insert = Command(transaction, "INSERT INTO receipts.provider_attempts DEFAULT VALUES");
        await insert.ExecuteNonQueryAsync(cancellation);
        await transaction.CommitAsync(cancellation);
        return work;
    }

    private async Task<Outcome> FetchAsync(Work work, string? token, bool fixture, CancellationToken cancellation)
    {
        try
        {
            if (fixture)
            {
                using var example = JsonDocument.Parse(Fixture(work));
                return Interpret(work.Qr, example.RootElement);
            }
            using var form = new FormUrlEncodedContent([new("token", token!), new("qrraw", work.Qr.Raw)]);
            using var response = await http.PostAsync(Endpoint, form, cancellation);
            if ((int)response.StatusCode == 429) return new("waiting", "limit", RetryAfter: TimeSpan.FromHours(24));
            if (response.StatusCode is System.Net.HttpStatusCode.Forbidden or System.Net.HttpStatusCode.Unauthorized)
                return new("waiting", "provider_configuration", RetryAfter: TimeSpan.FromHours(24));
            if (!response.IsSuccessStatusCode) return new("waiting", "provider_unavailable");
            await using var stream = await response.Content.ReadAsStreamAsync(cancellation);
            using var json = await JsonDocument.ParseAsync(stream, cancellationToken: cancellation);
            return Interpret(work.Qr, json.RootElement);
        }
        catch (Exception exception) when (exception is HttpRequestException or JsonException ||
            exception is OperationCanceledException && !cancellation.IsCancellationRequested)
        {
            return new("waiting", "provider_unavailable");
        }
    }

    private static Outcome Interpret(ReceiptQr qr, JsonElement root)
    {
        if (!Number(root, "code", out var code)) return new("waiting", "provider_response");
        if (code != 1)
            return code switch
            {
                0 => new("review", "invalid_receipt"),
                2 => new("waiting", "not_found_yet"),
                3 => new("waiting", "limit", RetryAfter: TimeSpan.FromHours(24)),
                4 => new("waiting", "try_later", RetryAfter: TimeSpan.FromMinutes(15)),
                _ => new("waiting", "provider_unavailable")
            };
        if (!Property(root, "data", out var data) || !Property(data, "json", out var receipt) ||
            !Number(receipt, "totalSum", out var total) || total != qr.Amount ||
            !Number(receipt, "operationType", out var operation) || operation != qr.Operation ||
            FiscalIdentity(receipt) != qr.Key || !Property(receipt, "items", out var items) ||
            items.ValueKind != JsonValueKind.Array || items.GetArrayLength() is < 1 or > 1000)
            return new("review", "details_mismatch");
        var result = new List<ReceiptItem>();
        decimal sum = 0;
        foreach (var item in items.EnumerateArray())
        {
            if (!Property(item, "name", out var name) || name.ValueKind != JsonValueKind.String ||
                name.GetString()?.Trim() is not { Length: > 0 and <= 240 } product || product.Contains('\0') ||
                !Number(item, "sum", out var amount) || amount < 0 ||
                !Property(item, "quantity", out var count) || count.ValueKind != JsonValueKind.Number ||
                !count.TryGetDecimal(out var quantity) || quantity <= 0)
                return new("review", "details_mismatch");
            sum += amount;
            result.Add(new(product, quantity, amount));
        }
        return sum == qr.Amount ? new("ready", Items: result.ToArray()) : new("review", "details_mismatch");
    }

    private static string? FiscalIdentity(JsonElement json)
    {
        var keys = new List<string>();
        foreach (var name in new[] { "fiscalDriveNumber", "fiscalDocumentNumber", "fiscalSign" })
        {
            if (!Property(json, name, out var value)) return null;
            var text = value.ValueKind == JsonValueKind.String ? value.GetString() : value.GetRawText();
            if (text is not { Length: > 0 and <= 20 } || !text.All(char.IsAsciiDigit)) return null;
            keys.Add(text);
        }
        return ReceiptQr.KeyOf(keys.ToArray());
    }

    private static bool Property(JsonElement source, string name, out JsonElement value)
    {
        value = default;
        return source.ValueKind == JsonValueKind.Object && source.TryGetProperty(name, out value);
    }

    private static bool Number(JsonElement source, string name, out long value)
    {
        value = 0;
        if (!Property(source, name, out var element)) return false;
        return element.ValueKind == JsonValueKind.Number && element.TryGetInt64(out value);
    }

    private async Task SaveAsync(Work work, Outcome outcome, bool fixture, CancellationToken cancellation)
    {
        var retry = outcome.RetryAfter ?? TimeSpan.FromMinutes(Math.Min(360, Math.Pow(2, Math.Min(work.Attempt, 9))));
        if (fixture) retry = TimeSpan.FromSeconds(2);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        await using var save = Command(transaction, """
            UPDATE receipts.drafts SET state = $2, issue = $3::text, items = $4::jsonb,
                next_attempt = now() + $5, qr = CASE WHEN $2 IN ('ready', 'review') THEN NULL ELSE qr END
            WHERE id = $1 AND attempts = $6 AND state = 'fetching'
            """, work.Id, outcome.State, outcome.Issue,
            outcome.Items is null ? null : JsonSerializer.Serialize(outcome.Items, ReceiptEndpoints.Json), retry, work.Attempt);
        await save.ExecuteNonQueryAsync(cancellation);
        if (!fixture && outcome.Issue is ("limit" or "provider_configuration"))
        {
            await using var pause = Command(transaction, """
                INSERT INTO receipts.provider_pause(singleton, until_at) VALUES (true, now() + $1)
                ON CONFLICT (singleton) DO UPDATE SET until_at = GREATEST(
                    receipts.provider_pause.until_at, EXCLUDED.until_at)
                """, retry);
            await pause.ExecuteNonQueryAsync(cancellation);
        }
        await transaction.CommitAsync(cancellation);
    }

    private static string Fixture(Work work)
    {
        var parts = work.Qr.Key.Split(':');
        if (parts[0] != "9999999999999999") return """{"code":0}""";
        if (parts[1] == "42" && work.Attempt == 1) return """{"code":2}""";
        if (parts[1] == "43") return """{"code":0}""";
        ReceiptItem[] fixtureItems = parts[1] == "50" && work.Qr.Amount == 100000
            ? [new("Молоко", 1, 70000), new("Энергетик", 2, 30000)]
            : [new(parts[1] is "51" or "52" ? "Тестовый чай" : "Тестовый товар", 1,
                parts[1] == "44" ? work.Qr.Amount - 1 : work.Qr.Amount)];
        var receipt = new { totalSum = work.Qr.Amount, operationType = work.Qr.Operation,
            fiscalDriveNumber = parts[0], fiscalDocumentNumber = parts[1], fiscalSign = parts[2],
            items = fixtureItems.Select(item => new { name = item.Name, quantity = item.Quantity, sum = item.TotalKopecks }) };
        return JsonSerializer.Serialize(new { code = 1, data = new { json = receipt } });
    }

    public override void Dispose()
    {
        http.Dispose();
        base.Dispose();
    }
}
