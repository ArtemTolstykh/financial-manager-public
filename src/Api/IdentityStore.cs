using System.Security.Cryptography;
using System.Text;
using Microsoft.AspNetCore.Identity;
using Microsoft.AspNetCore.WebUtilities;
using Npgsql;

internal sealed class IdentityStore(NpgsqlDataSource data, IPasswordHasher<IdentityAccount> passwords)
{
    private static readonly TimeSpan AccessLifetime = TimeSpan.FromMinutes(15);
    private static readonly TimeSpan SessionLifetime = TimeSpan.FromDays(30);
    private static readonly IdentityAccount UnknownAccount = new(Guid.Empty);
    private readonly string unknownHash = passwords.HashPassword(UnknownAccount, NewToken());

    public async Task ApplySchemaAsync()
    {
        await using var schema = typeof(IdentityStore).Assembly.GetManifestResourceStream("identity.sql")!;
        using var reader = new StreamReader(schema);
        await using var command = data.CreateCommand(await reader.ReadToEndAsync());
        command.CommandTimeout = 30;
        await command.ExecuteNonQueryAsync();
    }

    public async Task<string?> IssueInvitationAsync(string login)
    {
        var code = NewToken();
        await using var command = data.CreateCommand("""
            INSERT INTO identity.invitations (login, token_hash, expires_at)
            VALUES ($1, $2, now() + interval '24 hours')
            ON CONFLICT (login) DO UPDATE
              SET token_hash = excluded.token_hash, expires_at = excluded.expires_at
              WHERE identity.invitations.accepted_at IS NULL
            """);
        Add(command, login, Hash(code));
        return await command.ExecuteNonQueryAsync() == 1 ? code : null;
    }

    public async Task<MobileSession?> AcceptAsync(string code, string password, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        await using var consume = new NpgsqlCommand("""
            UPDATE identity.invitations SET accepted_at = now()
            WHERE token_hash = $1 AND accepted_at IS NULL AND expires_at > now()
            RETURNING login
            """, connection, transaction);
        Add(consume, Hash(code));
        if (await consume.ExecuteScalarAsync(cancellation) is not string login)
            return null;

        var account = new IdentityAccount(Guid.NewGuid());
        await using var create = new NpgsqlCommand("""
            WITH new_user AS (
                INSERT INTO identity.users (id, login, password_hash) VALUES ($1, $2, $3)
                RETURNING id
            )
            INSERT INTO identity.spaces (id, owner_id) SELECT $4, id FROM new_user
            """, connection, transaction);
        Add(create, account.Id, login, passwords.HashPassword(account, password), Guid.NewGuid());
        await create.ExecuteNonQueryAsync(cancellation);

        var session = await CreateSessionAsync(account.Id, connection, transaction, cancellation);
        await transaction.CommitAsync(cancellation);
        return session;
    }

    public async Task<MobileSession?> LoginAsync(string login, string password, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var command = new NpgsqlCommand(
            "SELECT id, password_hash FROM identity.users WHERE login = $1", connection);
        Add(command, login);
        (IdentityAccount Account, string Hash)? credentials = null;
        await using (var reader = await command.ExecuteReaderAsync(cancellation))
        {
            if (await reader.ReadAsync(cancellation))
                credentials = (new IdentityAccount(reader.GetGuid(0)), reader.GetString(1));
        }

        var verification = passwords.VerifyHashedPassword(
            credentials?.Account ?? UnknownAccount, credentials?.Hash ?? unknownHash, password);
        return credentials is { } known && verification != PasswordVerificationResult.Failed
            ? await CreateSessionAsync(known.Account.Id, connection, null, cancellation)
            : null;
    }

    public async Task<MobileSession?> RefreshAsync(string token, CancellationToken cancellation)
    {
        var access = NewToken();
        var refresh = NewToken();
        await using var command = data.CreateCommand("""
            UPDATE identity.mobile_sessions
            SET access_hash = $1, refresh_hash = $2, access_expires_at = LEAST($3, refresh_expires_at)
            WHERE refresh_hash = $4 AND refresh_expires_at > now()
            RETURNING access_expires_at, refresh_expires_at
            """);
        Add(command, Hash(access), Hash(refresh), DateTime.UtcNow.Add(AccessLifetime), Hash(token));
        await using var reader = await command.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation)
            ? new MobileSession(access, refresh, reader.GetDateTime(0), reader.GetDateTime(1))
            : null;
    }

    public async Task LogoutAsync(string token, CancellationToken cancellation)
    {
        await using var command = data.CreateCommand("DELETE FROM identity.mobile_sessions WHERE refresh_hash = $1");
        Add(command, Hash(token));
        await command.ExecuteNonQueryAsync(cancellation);
    }

    public async Task<Guid?> FindUserAsync(string token, CancellationToken cancellation)
    {
        await using var command = data.CreateCommand("""
            SELECT user_id FROM identity.mobile_sessions
            WHERE access_hash = $1 AND access_expires_at > now()
            """);
        Add(command, Hash(token));
        return (Guid?)await command.ExecuteScalarAsync(cancellation);
    }

    public async Task<PersonalSpace[]> ReadSpacesAsync(Guid userId, CancellationToken cancellation)
    {
        await using var command = data.CreateCommand("""
            SELECT s.id, s.kind, s.name, s.mode, a.role FROM identity.space_access a
            JOIN identity.spaces s ON s.id = a.space_id WHERE a.user_id = $1
            ORDER BY (s.kind = 'personal') DESC, s.name, s.id
            """);
        Add(command, userId);
        await using var reader = await command.ExecuteReaderAsync(cancellation);
        var spaces = new List<PersonalSpace>();
        while (await reader.ReadAsync(cancellation))
            spaces.Add(new(reader.GetGuid(0), reader.GetString(1), LedgerStore.NullableText(reader, 2),
                LedgerStore.NullableText(reader, 3), reader.GetString(4)));
        return spaces.ToArray();
    }

    public static string? NormalizeLogin(string? login)
    {
        var value = login?.Trim();
        return value is { Length: >= 3 and <= 64 } && value.All(IsLoginCharacter)
            ? value.ToLowerInvariant()
            : null;
    }

    public static bool IsToken(string? token) =>
        token is { Length: 43 } && token.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_');

    private static async Task<MobileSession> CreateSessionAsync(
        Guid userId, NpgsqlConnection connection, NpgsqlTransaction? transaction, CancellationToken cancellation)
    {
        var now = DateTime.UtcNow;
        var session = new MobileSession(NewToken(), NewToken(), now.Add(AccessLifetime), now.Add(SessionLifetime));
        await using var command = new NpgsqlCommand("""
            INSERT INTO identity.mobile_sessions (id, user_id, access_hash, refresh_hash, access_expires_at, refresh_expires_at)
            VALUES ($1, $2, $3, $4, $5, $6)
            """, connection, transaction);
        Add(command, Guid.NewGuid(), userId, Hash(session.AccessToken), Hash(session.RefreshToken),
            session.AccessExpiresAt, session.RefreshExpiresAt);
        await command.ExecuteNonQueryAsync(cancellation);
        return session;
    }

    private static bool IsLoginCharacter(char c) => char.IsAsciiLetterOrDigit(c) || c is '.' or '_' or '-';
    private static string NewToken() => WebEncoders.Base64UrlEncode(RandomNumberGenerator.GetBytes(32));
    private static byte[] Hash(string token) => SHA256.HashData(Encoding.ASCII.GetBytes(token));

    private static void Add(NpgsqlCommand command, params object[] values)
    {
        foreach (var value in values)
            command.Parameters.Add(new NpgsqlParameter { Value = value });
    }
}

internal sealed record IdentityAccount(Guid Id);
internal sealed record PersonalSpace(Guid Id, string Kind, string? Name, string? Mode, string Role);
internal sealed record MobileSession(string AccessToken, string RefreshToken, DateTime AccessExpiresAt, DateTime RefreshExpiresAt);
