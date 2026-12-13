using System.Globalization;
using System.Security.Claims;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using HtmlAgilityPack;
using MailKit;
using MailKit.Net.Imap;
using MailKit.Search;
using MailKit.Security;
using MimeKit;
using Npgsql;
using ReceiptImport;
using static LedgerStore;

internal sealed class MailReceiptSync(NpgsqlDataSource data, IConfiguration configuration, IWebHostEnvironment environment,
    ILogger<MailReceiptSync> log) : BackgroundService
{
    private const int ParserVersion = 1;
    private const int BatchSize = 50;
    private readonly SemaphoreSlim signal = new(0, 1);
    private readonly string? ownerLogin = IdentityStore.NormalizeLogin(configuration["MailReceipts:OwnerLogin"]);
    private readonly string? login = configuration["MailReceipts:Login"];
    private readonly string? password = configuration["MailReceipts:Password"];
    private readonly string folderName = configuration["MailReceipts:Folder"] ?? "Чеки";
    private readonly string host = configuration["MailReceipts:Host"] ?? "imap.yandex.ru";
    private readonly bool fixture = environment.IsDevelopment() && configuration.GetValue<bool>("MailReceipts:UseFixture");
    private volatile bool running;
    private volatile string? failure;
    private bool Enabled => ownerLogin is not null && (fixture ||
        host is ("imap.yandex.ru" or "imap.ya.ru") && !string.IsNullOrWhiteSpace(login) &&
        !string.IsNullOrWhiteSpace(password) && !string.IsNullOrWhiteSpace(folderName));

    private string MailboxKey => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(
        $"{host}\n{(fixture ? "fixture" : login?.Trim().ToLowerInvariant())}\n{folderName}")));

    private sealed record Scope(Guid Space, Guid User);
    private sealed record Progress(uint Validity, uint Cursor);
    private sealed record MailDraft(string Key, DateOnly Date, long Total, int Operation, ReceiptItem[]? Items, string? Qr);
    private sealed record Parsed(MailDraft? Draft, string Status);

    public static void Map(WebApplication app)
    {
        var mail = app.MapGroup("/api/v1/spaces/{spaceId:guid}/receipts/mail").RequireAuthorization();
        mail.MapGet("", (Guid spaceId, ClaimsPrincipal principal, MailReceiptSync sync, CancellationToken token) =>
            sync.StatusAsync(spaceId, MobileIdentity.UserId(principal), token));
        mail.MapPost("/sync", (Guid spaceId, ClaimsPrincipal principal, MailReceiptSync sync, CancellationToken token) =>
            sync.RequestAsync(spaceId, MobileIdentity.UserId(principal), token));
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        if (!Enabled) return;
        if (fixture) await signal.WaitAsync(stoppingToken);
        while (!stoppingToken.IsCancellationRequested)
        {
            running = true;
            failure = null;
            try
            {
                using var limit = CancellationTokenSource.CreateLinkedTokenSource(stoppingToken);
                limit.CancelAfter(TimeSpan.FromMinutes(3));
                await PullAsync(limit.Token);
            }
            catch (Exception exception) when (exception is not OutOfMemoryException && !stoppingToken.IsCancellationRequested)
            {
                failure = exception is MailKit.Security.AuthenticationException ? "authentication" :
                    exception is FolderNotFoundException ? "folder_not_found" : "sync_failed";
                // MailKit errors may contain private mailbox metadata.
                log.LogWarning("Receipt mail synchronization failed ({FailureKind}).", failure);
            }
            finally { running = false; }
            if (fixture) await signal.WaitAsync(stoppingToken);
            else await signal.WaitAsync(TimeSpan.FromMinutes(5), stoppingToken);
        }
    }

    private async Task PullAsync(CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        if (await FindScopeAsync(connection, cancellation) is not { } scope) return;
        // A session lock prevents parallel polls across API processes. No transaction spans IMAP.
        await using var gate = new NpgsqlCommand("SELECT pg_try_advisory_lock(hashtextextended(@key, 0))", connection);
        gate.Parameters.AddWithValue("key", "receipt-mail/" + scope.Space + "/" + MailboxKey);
        if (await gate.ExecuteScalarAsync(cancellation) is not true) return;
        try
        {
            if (fixture)
            {
                await RunFixtureAsync(connection, scope, cancellation);
                return;
            }
            using var client = new ImapClient { Timeout = 15000 };
            await client.ConnectAsync(host, 993, SecureSocketOptions.SslOnConnect, cancellation);
            await client.AuthenticateAsync(login!, password!, cancellation);
            var folder = await client.GetFolderAsync(folderName, cancellation);
            await folder.OpenAsync(FolderAccess.ReadOnly, cancellation);
            if (folder.Access != FolderAccess.ReadOnly) throw new InvalidDataException();
            var validity = folder.UidValidity;
            var progress = await OpenProgressAsync(connection, scope, validity, cancellation);
            if (progress.Cursor < uint.MaxValue)
            {
                var range = new UniqueIdRange(new UniqueId(progress.Cursor + 1), UniqueId.MaxValue);
                var available = await folder.SearchAsync(SearchQuery.Uids(range), cancellation);
                var ids = available.Where(id => id.Id > progress.Cursor).OrderBy(id => id.Id).Take(BatchSize);
                await ProcessAsync(connection, scope, folder, validity, ids, cancellation);
            }
            var review = await OutdatedReviewsAsync(connection, scope, validity, cancellation);
            if (review.Count > 0)
            {
                var available = await folder.SearchAsync(SearchQuery.Uids(review), cancellation);
                var present = available.ToHashSet();
                await ProcessAsync(connection, scope, folder, validity, review.Where(present.Contains), cancellation);
                foreach (var missing in review.Where(id => !present.Contains(id)))
                    await CommitAsync(connection, scope, validity, missing.Id, new(null, "message-gone"), cancellation);
            }
            await client.DisconnectAsync(true, cancellation);
        }
        finally
        {
            gate.CommandText = "SELECT pg_advisory_unlock(hashtextextended(@key, 0))";
            await gate.ExecuteScalarAsync(CancellationToken.None);
        }
    }

    private async Task ProcessAsync(NpgsqlConnection connection, Scope scope, IMailFolder folder, uint validity,
        IEnumerable<UniqueId> ids, CancellationToken cancellation)
    {
        foreach (var chunk in ids.Chunk(5))
        {
            var summaries = await folder.FetchAsync(chunk, MessageSummaryItems.UniqueId | MessageSummaryItems.Size, cancellation);
            if (summaries.Count != chunk.Length || !summaries.Select(item => item.UniqueId).ToHashSet().SetEquals(chunk))
                throw new InvalidDataException();
            foreach (var item in summaries.OrderBy(item => item.UniqueId.Id))
            {
                var parsed = await ReadMessageAsync(folder, item, cancellation);
                if (folder.UidValidity != validity) throw new InvalidDataException();
                await CommitAsync(connection, scope, validity, item.UniqueId.Id, parsed, cancellation);
            }
        }
    }

    private async Task<List<UniqueId>> OutdatedReviewsAsync(NpgsqlConnection connection, Scope scope, uint validity,
        CancellationToken cancellation)
    {
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        await using var query = Command(transaction, """
            SELECT uid FROM receipts.mail_messages WHERE space_id = $1 AND mailbox_key = $2 AND uid_validity = $3
                AND parser_version < $4 AND draft_id IS NULL AND status <> 'message-gone'
            ORDER BY uid LIMIT 10
            """, scope.Space, MailboxKey, (long)validity, ParserVersion);
        await using var rows = await query.ExecuteReaderAsync(cancellation);
        var result = new List<UniqueId>();
        while (await rows.ReadAsync(cancellation)) result.Add(new UniqueId((uint)rows.GetInt64(0)));
        return result;
    }

    private async Task<Scope?> FindScopeAsync(NpgsqlConnection connection, CancellationToken cancellation)
    {
        await using var query = new NpgsqlCommand("""
            SELECT s.id, u.id FROM identity.users u JOIN identity.spaces s ON s.owner_id = u.id
            WHERE u.login = @login AND s.kind = 'personal'
            """, connection);
        query.Parameters.AddWithValue("login", ownerLogin!);
        await using var row = await query.ExecuteReaderAsync(cancellation);
        return await row.ReadAsync(cancellation) ? new(row.GetGuid(0), row.GetGuid(1)) : null;
    }

    private async Task<Progress> OpenProgressAsync(NpgsqlConnection connection, Scope scope, uint validity, CancellationToken cancellation)
    {
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        await using var upsert = Command(transaction, """
            INSERT INTO receipts.mailboxes (space_id, mailbox_key, uid_validity) VALUES ($1, $2, $3)
            ON CONFLICT (space_id, mailbox_key) DO UPDATE SET
                last_uid = CASE WHEN receipts.mailboxes.uid_validity = EXCLUDED.uid_validity THEN receipts.mailboxes.last_uid ELSE 0 END,
                uid_validity = EXCLUDED.uid_validity, updated_at = now()
            RETURNING last_uid
            """, scope.Space, MailboxKey, (long)validity);
        var cursor = (uint)(long)(await upsert.ExecuteScalarAsync(cancellation))!;
        await transaction.CommitAsync(cancellation);
        return new(validity, cursor);
    }

    private static async Task<Parsed> ReadMessageAsync(IMailFolder folder, IMessageSummary item, CancellationToken cancellation)
    {
        if (item.Size is not > 0 or > ReceiptParser.MaxBytes) return new(null, "size-limit");
        var size = (int)item.Size.Value;
        using var content = await folder.GetStreamAsync(item.UniqueId, 0, size + 1, cancellation, new DownloadLimit(size + 1L));
        using var buffer = new MemoryStream(size);
        var bytes = new byte[8192];
        int read;
        while ((read = await content.ReadAsync(bytes, cancellation)) > 0)
        {
            if (buffer.Length + read > size) throw new InvalidDataException();
            buffer.Write(bytes, 0, read);
        }
        if (buffer.Length != size) throw new InvalidDataException();
        buffer.Position = 0;
        return Parse(buffer);
    }

    private static Parsed Parse(Stream stream)
    {
        var result = ReceiptParser.ParseEmail(stream);
        if (result.Receipt is { } receipt)
            return new(new(ReceiptQr.KeyOf(receipt.Fn, receipt.Fd, receipt.Fp),
                DateOnly.FromDateTime(DateTime.ParseExact(receipt.PurchasedAt, "yyyy-MM-dd'T'HH:mm", CultureInfo.InvariantCulture)),
                receipt.Total, receipt.Operation, receipt.Items.Select(i => new ReceiptItem(i.Name, i.Quantity, i.Sum)).ToArray(), null), "parsed");
        // New formats can still carry an unambiguous fiscal QR. No link is ever opened.
        if (result.Status is not ("unsupported-mime" or "unsupported-format")) return new(null, result.Status);
        stream.Position = 0;
        try
        {
            var message = MimeMessage.Load(new ParserOptions { MaxMimeDepth = 20 }, stream);
            var candidates = new List<string>();
            if (message.TextBody is { } text) candidates.Add(text);
            if (message.HtmlBody is { } html)
            {
                var doc = new HtmlDocument { OptionMaxNestedChildNodes = 100 };
                try { doc.LoadHtml(html); }
                catch (Exception error) when (error.GetType() == typeof(Exception)) { return new(null, "unsupported-format"); }
                candidates.AddRange(doc.DocumentNode.Descendants().Where(n => n.Name == "a")
                    .Take(100).Select(n => Uri.UnescapeDataString(HtmlEntity.DeEntitize(n.GetAttributeValue("href", "")))));
                candidates.AddRange(doc.DocumentNode.Descendants().Where(n => n.NodeType == HtmlNodeType.Text &&
                    !n.Ancestors().Any(a => a.Name is "script" or "style")).Take(1000)
                    .Select(n => HtmlEntity.DeEntitize(n.InnerText)));
            }
            var matches = candidates.SelectMany(value => Regex.Matches(value, @"(?:[a-z]{1,2}=[0-9T.]+&){5}[a-z]{1,2}=[0-9T.]+",
                    RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1)).Select(m => ReceiptQr.Parse(m.Value)))
                .OfType<ReceiptQr>().DistinctBy(qr => (qr.Key, qr.Amount, qr.Date, qr.Operation)).Take(2).ToArray();
            return matches.Length == 1
                ? new(new(matches[0].Key, matches[0].Date, matches[0].Amount, matches[0].Operation, null, matches[0].Raw), "fiscal_qr")
                : new(null, matches.Length > 1 ? "ambiguous-fiscal" : result.Status);
        }
        catch (Exception error) when (error is FormatException or ArgumentException or RegexMatchTimeoutException)
        { return new(null, "format-review"); }
    }

    private async Task CommitAsync(NpgsqlConnection connection, Scope scope, uint validity, uint uid, Parsed parsed,
        CancellationToken cancellation)
    {
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (!await LockOwnedSpaceAsync(transaction, scope.Space, scope.User, cancellation)) return;
        var status = parsed.Status;
        Guid? draftId = null;
        if (parsed.Draft is { } receipt)
        {
            var id = Guid.NewGuid();
            await using var write = Command(transaction, """
                INSERT INTO receipts.drafts(id, space_id, actor_id, fiscal_key, amount_kopecks, booked_on, operation_type, state, items, qr)
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9::jsonb, $10::text)
                ON CONFLICT (space_id, fiscal_key) DO UPDATE SET
                    items = COALESCE(receipts.drafts.items, EXCLUDED.items),
                    state = CASE WHEN receipts.drafts.state <> 'posted' AND receipts.drafts.items IS NULL AND EXCLUDED.items IS NOT NULL
                                 THEN 'ready' ELSE receipts.drafts.state END,
                    qr = CASE WHEN EXCLUDED.items IS NOT NULL THEN NULL ELSE receipts.drafts.qr END,
                    issue = CASE WHEN EXCLUDED.items IS NOT NULL THEN NULL ELSE receipts.drafts.issue END
                WHERE receipts.drafts.amount_kopecks = EXCLUDED.amount_kopecks
                  AND receipts.drafts.booked_on = EXCLUDED.booked_on AND receipts.drafts.operation_type = EXCLUDED.operation_type
                RETURNING receipts.drafts.id
                """, id, scope.Space, scope.User, receipt.Key, receipt.Total, receipt.Date, receipt.Operation,
                receipt.Items is null ? "queued" : "ready",
                receipt.Items is null ? null : JsonSerializer.Serialize(receipt.Items, ReceiptEndpoints.Json), receipt.Qr);
            if (await write.ExecuteScalarAsync(cancellation) is Guid result)
            {
                draftId = result;
                status = result == id ? "imported" : "matched";
            }
            else status = "fiscal-conflict";
        }
        await using var record = Command(transaction, """
            WITH recorded AS (
                INSERT INTO receipts.mail_messages(space_id, mailbox_key, uid_validity, uid, draft_id, status, parser_version)
                VALUES ($1, $2, $3, $4, $5::uuid, $6, $7)
                ON CONFLICT (space_id, mailbox_key, uid_validity, uid) DO UPDATE SET
                    draft_id = EXCLUDED.draft_id, status = EXCLUDED.status, parser_version = EXCLUDED.parser_version
                WHERE receipts.mail_messages.draft_id IS NULL AND receipts.mail_messages.parser_version < EXCLUDED.parser_version
            )
            UPDATE receipts.mailboxes SET last_uid = GREATEST(last_uid, $4), updated_at = now()
            WHERE space_id = $1 AND mailbox_key = $2 AND uid_validity = $3
            """, scope.Space, MailboxKey, (long)validity, (long)uid, draftId, status, ParserVersion);
        await record.ExecuteNonQueryAsync(cancellation);
        await transaction.CommitAsync(cancellation);
    }

    private async Task<IResult> StatusAsync(Guid spaceId, Guid actor, CancellationToken cancellation)
    {
        if (!Enabled) return Results.NotFound();
        await using var connection = await data.OpenConnectionAsync(cancellation);
        if (await FindScopeAsync(connection, cancellation) is not { } scope || scope.Space != spaceId || scope.User != actor)
            return Results.NotFound();
        await using var query = new NpgsqlCommand("""
            SELECT b.updated_at, count(m.uid) FILTER (WHERE m.status = 'imported'),
                count(m.uid) FILTER (WHERE m.status = 'matched'),
                count(m.uid) FILTER (WHERE m.status NOT IN ('imported', 'matched'))
            FROM receipts.mailboxes b LEFT JOIN receipts.mail_messages m ON m.space_id = b.space_id AND m.mailbox_key = b.mailbox_key
                AND m.uid_validity = b.uid_validity
            WHERE b.space_id = @space AND b.mailbox_key = @mailbox GROUP BY b.updated_at
            """, connection);
        query.Parameters.AddWithValue("space", spaceId);
        query.Parameters.AddWithValue("mailbox", MailboxKey);
        await using var row = await query.ExecuteReaderAsync(cancellation);
        return await row.ReadAsync(cancellation)
            ? Results.Ok(new { folder = folderName, running, error = failure, updatedAt = (DateTime?)row.GetDateTime(0),
                imported = row.GetInt64(1), matched = row.GetInt64(2), review = row.GetInt64(3) })
            : Results.Ok(new { folder = folderName, running, error = failure, updatedAt = (DateTime?)null, imported = 0, matched = 0, review = 0 });
    }

    private async Task<IResult> RequestAsync(Guid spaceId, Guid actor, CancellationToken cancellation)
    {
        if (!Enabled) return Results.NotFound();
        await using var connection = await data.OpenConnectionAsync(cancellation);
        if (await FindScopeAsync(connection, cancellation) is not { } scope || scope.Space != spaceId || scope.User != actor)
            return Results.NotFound();
        try { signal.Release(); } catch (SemaphoreFullException) { }
        return Results.Ok(new { queued = true });
    }

    private async Task RunFixtureAsync(NpgsqlConnection connection, Scope scope, CancellationToken cancellation)
    {
        const uint validity = 17;
        var progress = await OpenProgressAsync(connection, scope, validity, cancellation);
        static string Html(params string[] values) => "<html><body>" + string.Concat(values.Select(v => $"<div>{v}</div>")) + "</body></html>";
        var fromQr = Html("ПРИХОД", "01.12.2026 13:00", "НАИМ. ПР.", "СУММА ПР.", "Молоко", "1",
            "12,34", "12,34", "НДС 10%", "ИТОГО:", "12,34", "N ФН:", "9999999999999999", "N ФД:", "42", "ФП", "2");
        var newReceipt = Html("Приход", "02.12.2026 | 18:19", "Тестовый товар", "Цена * Кол", "10.00 * 1 шт = 10.00",
            "Итог", "10.00", "ФН", "9999999999999999", "ФД", "805", "ФПД", "2");
        var generic = Html("Новый поставщик", "t=20261201T1300&amp;s=5.00&amp;fn=9999999999999999&amp;i=807&amp;fp=2&amp;n=1");
        var bodies = new[] { fromQr, newReceipt, newReceipt, Html("Неизвестный формат"), generic };
        for (var index = (int)progress.Cursor; index < bodies.Length; index++)
        {
            var encoded = "MIME-Version: 1.0\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
                + Convert.ToBase64String(Encoding.UTF8.GetBytes(bodies[index]));
            using var stream = new MemoryStream(Encoding.ASCII.GetBytes(encoded));
            await CommitAsync(connection, scope, validity, (uint)index + 1, Parse(stream), cancellation);
        }
    }

    private sealed class DownloadLimit(long limit) : ITransferProgress
    {
        public void Report(long transferred, long totalSize) => Report(transferred);
        public void Report(long transferred) { if (transferred > limit) throw new InvalidDataException(); }
    }
}
