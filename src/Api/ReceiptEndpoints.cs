using System.Globalization;
using System.Security.Claims;
using System.Text.Json;
using Microsoft.AspNetCore.Mvc;
using Npgsql;
using static LedgerStore;

internal sealed record ReceiptQr(string Raw, string Key, long Amount, DateOnly Date, int Operation)
{
    public static ReceiptQr? Parse(string? raw)
    {
        if (raw is not { Length: > 0 and <= 256 }) return null;
        var fields = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var field in raw.Split('&'))
        {
            var pair = field.Split('=', 2);
            if (pair.Length != 2 || !fields.TryAdd(pair[0], pair[1])) return null;
        }
        if (fields.Count != 6 || !fields.TryGetValue("t", out var date) ||
            !DateTime.TryParseExact(date, ["yyyyMMdd'T'HHmm", "yyyyMMdd'T'HHmmss"], CultureInfo.InvariantCulture,
                DateTimeStyles.None, out var time) ||
            !fields.TryGetValue("s", out var sum) || !TryAmount(sum, out var amount) ||
            !fields.TryGetValue("fn", out var fn) || fn.Length != 16 || !Digits(fn) ||
            !fields.TryGetValue("i", out var fd) || fd.Length > 20 || !Digits(fd) ||
            !fields.TryGetValue("fp", out var fp) || fp.Length > 20 || !Digits(fp) ||
            !fields.TryGetValue("n", out var n) || n.Length != 1 || n[0] is < '1' or > '4')
            return null;
        return new(raw, KeyOf(fn, fd, fp), amount, DateOnly.FromDateTime(time), n[0] - '0');
    }

    internal static string KeyOf(params string[] values) =>
        string.Join(':', values.Select(v => v.TrimStart('0') is { Length: > 0 } digits ? digits : "0"));

    private static bool Digits(string value) => value.Length > 0 && value.All(char.IsAsciiDigit);

    private static bool TryAmount(string value, out long amount)
    {
        amount = 0;
        var parts = value.Split('.');
        if (parts.Length > 2 || parts[0].Length > 12 || !parts.All(Digits) || (parts.Length == 2 && parts[1].Length > 2))
            return false;
        if (!decimal.TryParse(value, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var rubles)) return false;
        amount = (long)(rubles * 100);
        return amount > 0;
    }
}

internal sealed record ReceiptItem(string Name, decimal Quantity, long TotalKopecks);
internal sealed record ReceiptInput(string? Qr);
internal sealed record ReceiptConfirmation(Guid AccountId, Guid? ExistingPaymentId, ReceiptAllocation[]? Items,
    bool RememberRules = false, bool SeparatePayment = false);
internal sealed record ReceiptDraft(Guid Id, long AmountKopecks, DateOnly BookedOn, int OperationType, string State,
    string? Issue, ReceiptItem[]? Items, Guid? AccountId, bool FromMail = false);

internal static class ReceiptEndpoints
{
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    public static void Map(WebApplication app)
    {
        var group = app.MapGroup("/api/v1/spaces/{spaceId:guid}/receipts").RequireAuthorization()
            .WithMetadata(new RequestSizeLimitAttribute(4096));
        group.MapPost("", SubmitAsync);
        group.MapGet("", ListAsync);
        group.MapPost("/{id:guid}/confirm", ConfirmAsync);
        ReceiptItems.Map(group);
    }

    private static async Task<IResult> SubmitAsync(Guid spaceId, ReceiptInput input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (ReceiptQr.Parse(input.Qr) is not { } parsed) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        await using var insert = Command(transaction, """
            INSERT INTO receipts.drafts(id, space_id, actor_id, fiscal_key, amount_kopecks, booked_on, operation_type, qr)
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8) ON CONFLICT (space_id, fiscal_key) DO NOTHING
            """, Guid.NewGuid(), spaceId, actor, parsed.Key, parsed.Amount, parsed.Date, parsed.Operation, parsed.Raw);
        var added = await insert.ExecuteNonQueryAsync(cancellation) == 1;
        await using var query = Command(transaction, """
            SELECT id, amount_kopecks, booked_on, operation_type, state, issue, items, account_id
            FROM receipts.drafts WHERE space_id = $1 AND fiscal_key = $2
            """, spaceId, parsed.Key);
        ReceiptDraft draft;
        await using (var row = await query.ExecuteReaderAsync(cancellation))
        {
            await row.ReadAsync(cancellation);
            draft = Read(row);
        }
        if (draft.AmountKopecks != parsed.Amount || draft.BookedOn != parsed.Date || draft.OperationType != parsed.Operation)
            return Results.Conflict();
        await transaction.CommitAsync(cancellation);
        return Results.Json(draft, statusCode: added ? 201 : 200);
    }

    private static async Task<IResult> ListAsync(Guid spaceId, DateTime? before, Guid? cursor,
        ClaimsPrincipal principal, NpgsqlDataSource data, CancellationToken cancellation)
    {
        if ((before == null) != (cursor == null) || (before != null && before.Value.Kind != DateTimeKind.Utc))
            return Results.BadRequest();
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, MobileIdentity.UserId(principal), cancellation))
            return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT d.id, d.amount_kopecks, d.booked_on, d.operation_type, d.state, d.issue, d.items, d.account_id, d.created_at,
                EXISTS (SELECT 1 FROM receipts.mail_messages m WHERE m.space_id = d.space_id AND m.draft_id = d.id)
            FROM receipts.drafts d WHERE d.space_id = $1 AND ($2::timestamptz IS NULL OR (d.created_at, d.id) < ($2, $3::uuid))
            ORDER BY created_at DESC, id DESC LIMIT 25
            """, spaceId, before, cursor);
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        var drafts = new List<ReceiptDraft>();
        DateTime? nextBefore = null;
        while (await rows.ReadAsync(cancellation)) { drafts.Add(Read(rows) with { FromMail = rows.GetBoolean(9) }); nextBefore = rows.GetDateTime(8); }
        return Results.Ok(new { drafts, nextBefore = drafts.Count == 25 ? nextBefore : null,
            nextCursor = drafts.Count == 25 ? (Guid?)drafts[^1].Id : null });
    }

    private static async Task<IResult> ConfirmAsync(Guid spaceId, Guid id, ReceiptConfirmation input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        if (id == Guid.Empty || input.AccountId == Guid.Empty) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, spaceId, actor, cancellation)) return Results.NotFound();
        var source = await ReceiptItems.LoadAsync(transaction, spaceId, id, cancellation);
        if (source is null) return Results.NotFound();
        var draft = source.Draft;
        var assignment = JsonSerializer.Serialize(input, Json);
        if (draft.State == "posted")
            return draft.AccountId == input.AccountId && source.PaymentSpace == spaceId &&
                (source.Assignment == null
                    ? input.ExistingPaymentId == null && (input.Items == null || input.Items.Length == 0)
                    : JsonSerializer.Deserialize<ReceiptConfirmation>(source.Assignment, Json) is { } stored &&
                        JsonSerializer.Serialize(stored, Json) == assignment)
                ? Results.Ok(draft) : Results.Conflict();
        if (draft.State != "ready" || draft.OperationType != 1 || draft.Items is null)
            return Results.Conflict(new { code = "receipt_not_ready_for_expense" });
        var rows = input.Items ?? [];
        if (input.ExistingPaymentId == Guid.Empty || rows.Any(row => row is null || row.Row < 0 ||
            row.Row >= draft.Items.Length || row.BudgetId == Guid.Empty || row.Category?.Length > 100 ||
            row.Category?.Contains('\0') == true) || rows.Select(row => row.Row).Distinct().Count() != rows.Length)
            return Results.BadRequest();

        await using var account = Command(transaction, "SELECT 1 FROM ledger.accounts WHERE space_id = $1 AND id = $2", spaceId, input.AccountId);
        if (await account.ExecuteScalarAsync(cancellation) is null) return Results.NotFound();
        var candidates = await ReceiptItems.CandidatesAsync(transaction, spaceId, input.AccountId, draft, cancellation, input.ExistingPaymentId);
        if (input.ExistingPaymentId != null && candidates.Count != 1 ||
            input.ExistingPaymentId == null && !input.SeparatePayment && candidates.Count != 0)
            return Results.Conflict(new { code = "possible_receipt_duplicate" });
        // A previously linked payment with the same amount still needs an explicit separate-purchase decision.
        if (input.ExistingPaymentId == null && !input.SeparatePayment &&
            await ReceiptItems.HasSimilarPaymentAsync(transaction, spaceId, input.AccountId, draft, cancellation))
            return Results.Conflict(new { code = "possible_receipt_duplicate" });
        try
        {
            var operation = input.ExistingPaymentId ?? id;
            if (input.ExistingPaymentId is null)
                await InsertAsync(transaction, spaceId, operation, actor,
                    new("expense", draft.AmountKopecks, null, input.AccountId, "expense", draft.BookedOn, null, null), cancellation);
            await ReceiptItems.LinkAsync(transaction, source, spaceId, input.AccountId, operation, assignment, cancellation);
            await ReceiptItems.SavePersonalAsync(transaction, source, spaceId, actor, rows, input.RememberRules, cancellation);
            await transaction.CommitAsync(cancellation);
            return Results.Ok(draft with { State = "posted", AccountId = input.AccountId });
        }
        catch (PostgresException exception) when (exception.SqlState is PostgresErrorCodes.UniqueViolation or PostgresErrorCodes.NumericValueOutOfRange or PostgresErrorCodes.ForeignKeyViolation)
        {
            return Results.Conflict(new { code = "receipt_ledger_conflict" });
        }
    }

    internal static ReceiptDraft Read(NpgsqlDataReader row) => new(row.GetGuid(0), row.GetInt64(1), row.GetFieldValue<DateOnly>(2),
        row.GetInt32(3), row.GetString(4), NullableText(row, 5),
        row.IsDBNull(6) ? null : JsonSerializer.Deserialize<ReceiptItem[]>(row.GetString(6), Json), NullableId(row, 7));
}
