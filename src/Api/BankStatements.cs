using System.ComponentModel;
using System.Diagnostics;
using System.Security.Claims;
using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.AspNetCore.Mvc;
using Npgsql;
using static LedgerStore;

internal sealed record BankStatementRow(DateTime Occurred, DateTime Posted, long Kopecks, string Kind);
internal sealed record BankStatementParse(bool Reconciled, int Pages, int Unparsed, bool CreditsMatch, bool DebitsMatch, BankStatementRow[] Rows);
internal sealed record BankDecision(Guid RowId, string? Action, Guid? OperationId, Guid? CounterRowId, bool Separate = false);
internal sealed record BankConfirmation(BankDecision[]? Rows);

internal static partial class BankStatements
{
    private const int Limit = 10 * 1024 * 1024;
    private static readonly SemaphoreSlim Parser = new(1, 1);
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    public static void Map(WebApplication app)
    {
        var imports = app.MapGroup("/api/v1/spaces/{spaceId:guid}/bank-statements").RequireAuthorization();
        imports.MapPost("", PreviewAsync).WithMetadata(new RequestSizeLimitAttribute(Limit));
        imports.MapGet("", ListAsync);
        imports.MapGet("/{id:guid}", DetailAsync);
        imports.MapPost("/{id:guid}/confirm", ConfirmAsync);
    }

    private static async Task<IResult> PreviewAsync(Guid spaceId, Guid accountId, HttpRequest request,
        ClaimsPrincipal principal, NpgsqlDataSource data, IConfiguration configuration, CancellationToken cancellation)
    {
        if (accountId == Guid.Empty || request.ContentType != "application/pdf") return Results.BadRequest();
        if (request.ContentLength is > Limit) return Results.StatusCode(413);
        var actor = MobileIdentity.UserId(principal);
        await using (var verify = data.CreateCommand("""
            SELECT 1 FROM ledger.accounts a JOIN identity.spaces s ON a.space_id = s.id
            WHERE a.space_id = $1 AND s.owner_id = $2 AND s.kind = 'personal' AND a.id = $3
            """))
        {
            Bind(verify, spaceId, actor, accountId);
            if (await verify.ExecuteScalarAsync(cancellation) is null) return Results.NotFound();
        }
        if (!await Parser.WaitAsync(0, cancellation)) return Results.StatusCode(429);
        BankStatementParse? parsed;
        byte[] digest;
        try
        {
            using var document = new MemoryStream();
            var chunk = new byte[16384];
            int read;
            while ((read = await request.Body.ReadAsync(chunk, cancellation)) != 0)
            {
                if (document.Length + read > Limit) return Results.StatusCode(413);
                document.Write(chunk, 0, read);
            }
            if (document.Length < 5 || !document.GetBuffer().AsSpan(0, 5).SequenceEqual("%PDF-"u8))
                return Results.BadRequest();
            digest = SHA256.HashData(document.GetBuffer().AsSpan(0, (int)document.Length));
            await using var already = data.CreateCommand("""
                SELECT id FROM bank_import.statements WHERE space_id = $1 AND account_id = $2 AND digest = $3
                """);
            Bind(already, spaceId, accountId, digest);
            if (await already.ExecuteScalarAsync(cancellation) is Guid prior)
                return Results.Ok(new { id = prior, replay = true });
            document.Position = 0;
            parsed = await ParsePdfAsync(document, configuration["BankStatements:Python"] ?? "python3", cancellation);
        }
        catch (Win32Exception) { return Results.StatusCode(503); }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested) { return Results.StatusCode(422); }
        finally { Parser.Release(); }
        if (parsed is not { Reconciled: true, Rows.Length: > 0 and <= 2000 } || parsed.Rows.Any(row => row.Kopecks == long.MinValue))
            return Results.UnprocessableEntity(new { code = "statement_totals_or_format", parsed?.Unparsed, parsed?.CreditsMatch, parsed?.DebitsMatch });

        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        var id = Guid.NewGuid();
        await using var insert = Command(transaction, """
            INSERT INTO bank_import.statements(space_id, id, account_id, digest, pages)
            VALUES ($1, $2, $3, $4, $5) ON CONFLICT (space_id, account_id, digest) DO NOTHING RETURNING id
            """, spaceId, id, accountId, digest, parsed.Pages);
        if (await insert.ExecuteScalarAsync(cancellation) is null)
        {
            await using var prior = Command(transaction, """
                SELECT id FROM bank_import.statements WHERE space_id = $1 AND account_id = $2 AND digest = $3
                """, spaceId, accountId, digest);
            return Results.Ok(new { id = (Guid)(await prior.ExecuteScalarAsync(cancellation))!, replay = true });
        }
        await using var rows = Command(transaction, """
            INSERT INTO bank_import.rows(space_id, statement_id, id, ordinal, occurred, posted, kopecks, kind)
            SELECT $1, $2, gen_random_uuid(), position::int, occurred, posted, amount, kind
            FROM unnest($3::timestamp[], $4::timestamp[], $5::bigint[], $6::text[]) WITH ORDINALITY
                AS lines(occurred, posted, amount, kind, position)
            """, spaceId, id, parsed.Rows.Select(row => row.Occurred).ToArray(), parsed.Rows.Select(row => row.Posted).ToArray(),
            parsed.Rows.Select(row => row.Kopecks).ToArray(), parsed.Rows.Select(row => row.Kind).ToArray());
        await rows.ExecuteNonQueryAsync(cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Json(new { id, replay = false }, statusCode: 201);
    }

    private static async Task<BankStatementParse?> ParsePdfAsync(Stream input, string python, CancellationToken cancellation)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        limit.CancelAfter(TimeSpan.FromSeconds(18));
        var token = limit.Token;
        var settings = new ProcessStartInfo(python)
        {
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            UseShellExecute = false, CreateNoWindow = true
        };
        settings.Environment.Clear();
        if (Environment.GetEnvironmentVariable("PATH") is { } path) settings.Environment["PATH"] = path;
        if (OperatingSystem.IsWindows() && Environment.GetEnvironmentVariable("SystemRoot") is { } root)
            settings.Environment["SystemRoot"] = root;
        settings.ArgumentList.Add(Path.Combine(AppContext.BaseDirectory, "statement_parser.py"));
        using var process = Process.Start(settings) ?? throw new InvalidOperationException();
        try
        {
            var output = process.StandardOutput.ReadToEndAsync(token);
            var errors = process.StandardError.ReadToEndAsync(token);
            try { await input.CopyToAsync(process.StandardInput.BaseStream, token); }
            catch (IOException) { }
            finally { process.StandardInput.Close(); }
            await process.WaitForExitAsync(token);
            _ = await errors;
            return process.ExitCode == 0 ? JsonSerializer.Deserialize<BankStatementParse>(await output, Json) : null;
        }
        finally
        {
            if (!process.HasExited) { process.Kill(entireProcessTree: true); await process.WaitForExitAsync(); }
        }
    }

    private static async Task<IResult> ListAsync(Guid spaceId, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, MobileIdentity.UserId(principal), cancellation))
            return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT s.id, s.account_id, a.name, s.created_at, count(r.id), count(r.id) FILTER (WHERE r.decision IS NULL)
            FROM bank_import.statements s JOIN ledger.accounts a ON a.space_id = s.space_id AND a.id = s.account_id
            LEFT JOIN bank_import.rows r ON r.space_id = s.space_id AND r.statement_id = s.id
            WHERE s.space_id = $1 GROUP BY s.id, s.account_id, a.name, s.created_at
            ORDER BY s.created_at DESC, s.id LIMIT 30
            """, spaceId);
        var results = new List<object>();
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        while (await rows.ReadAsync(cancellation))
            results.Add(new { id = rows.GetGuid(0), accountId = rows.GetGuid(1), accountName = rows.GetString(2),
                createdAt = rows.GetDateTime(3), rowCount = rows.GetInt64(4), pending = rows.GetInt64(5) });
        return Results.Ok(results);
    }

    private static async Task<IResult> DetailAsync(Guid spaceId, Guid id, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, MobileIdentity.UserId(principal), cancellation))
            return Results.NotFound();
        await using var statement = Command(transaction, """
            SELECT s.account_id, s.pages, a.opened_on FROM bank_import.statements s
            JOIN ledger.accounts a ON a.space_id = s.space_id AND a.id = s.account_id
            WHERE s.space_id = $1 AND s.id = $2
            """, spaceId, id);
        Guid accountId;
        int pages;
        DateOnly openedOn;
        await using (var row = await statement.ExecuteReaderAsync(cancellation))
        {
            if (!await row.ReadAsync(cancellation)) return Results.NotFound();
            accountId = row.GetGuid(0); pages = row.GetInt32(1); openedOn = row.GetFieldValue<DateOnly>(2);
        }
        await using var query = Command(transaction, DetailSql, spaceId, id, accountId);
        var results = new List<object>();
        decimal credits = 0, debits = 0;
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        while (await rows.ReadAsync(cancellation))
        {
            var amount = rows.GetInt64(4);
            if (amount > 0) credits += amount; else debits -= amount;
            results.Add(new { id = rows.GetGuid(0), ordinal = rows.GetInt32(1), occurred = rows.GetDateTime(2),
                posted = rows.GetDateTime(3), kopecks = amount, kind = rows.GetString(5),
                decision = rows.IsDBNull(6) ? null : JsonSerializer.Deserialize<BankDecision>(rows.GetString(6), Json),
                operationId = NullableId(rows, 7), matches = JsonSerializer.Deserialize<JsonElement>(rows.GetString(8)),
                transferMatches = JsonSerializer.Deserialize<JsonElement>(rows.GetString(9)), overlap = rows.GetBoolean(10) });
        }
        return Results.Ok(new { id, accountId, pages, openedOn, creditsKopecks = credits, debitsKopecks = debits, rows = results });
    }

    private const string DetailSql = """
        SELECT r.id, r.ordinal, r.occurred, r.posted, r.kopecks, r.kind, r.decision, r.operation_id,
            COALESCE((SELECT jsonb_agg(x) FROM (
                SELECT o.id, o.booked_on AS "bookedOn", o.kind, o.created_at AS "createdAt"
                FROM ledger.operations o WHERE o.space_id = r.space_id
                    AND o.booked_on IN (r.occurred::date, r.posted::date)
                    AND o.amount_kopecks = abs(r.kopecks) AND
                    CASE WHEN r.kopecks > 0 THEN o.debit_account_id = $3 ELSE o.credit_account_id = $3 END
                    AND o.kind IN ('income','expense','transfer','family-movement','reversal')
                    AND NOT EXISTS (SELECT 1 FROM ledger.operations u WHERE u.space_id = o.space_id AND u.reverses_id = o.id)
                    AND NOT EXISTS (SELECT 1 FROM bank_import.rows used WHERE used.space_id = r.space_id
                        AND used.statement_id = r.statement_id AND used.operation_id = o.id)
                ORDER BY o.created_at DESC, o.id LIMIT 12) x), '[]'::jsonb),
            COALESCE((SELECT jsonb_agg(x) FROM (
                SELECT other.id, a.name AS "accountName", other.occurred FROM bank_import.rows other
                JOIN bank_import.statements s ON s.space_id = other.space_id AND s.id = other.statement_id
                JOIN ledger.accounts a ON a.space_id = s.space_id AND a.id = s.account_id
                WHERE other.space_id = r.space_id AND r.kind = 'internal_transfer' AND other.kind = 'internal_transfer'
                    AND other.kopecks = -r.kopecks AND other.decision IS NULL AND s.account_id <> $3
                    AND other.occurred BETWEEN r.occurred - interval '2 minutes' AND r.occurred + interval '2 minutes'
                ORDER BY other.occurred, other.id LIMIT 12) x), '[]'::jsonb),
            EXISTS (SELECT 1 FROM bank_import.rows other JOIN bank_import.statements s ON s.space_id = other.space_id
                    AND s.id = other.statement_id WHERE other.space_id = r.space_id AND s.account_id = $3
                    AND other.statement_id <> r.statement_id AND other.kopecks = r.kopecks
                    AND other.occurred::date = r.occurred::date
                    AND (other.operation_id IS NOT NULL OR (other.decision IS NULL AND s.created_at <=
                        (SELECT created_at FROM bank_import.statements WHERE space_id = $1 AND id = $2))))
        FROM bank_import.rows r WHERE r.space_id = $1 AND r.statement_id = $2 ORDER BY r.ordinal
        """;
}
