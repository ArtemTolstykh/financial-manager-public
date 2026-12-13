using System.Security.Claims;
using System.Security.Cryptography;
using System.Text;
using Microsoft.AspNetCore.WebUtilities;
using Npgsql;
using static LedgerStore;

internal sealed record CreateFamily(Guid Id, string? Name, string? Mode);
internal sealed record FamilyInvite(Guid Id, string? Login, string? Role);
internal sealed record AcceptFamilyInvite(string? Code);
internal sealed record FamilyMember(Guid Id, string Login, string Role);
internal sealed record FamilyMemberChange(Guid UserId);
internal sealed record FamilyAccess(string Role, string Mode)
{
    public bool Manages => Role is "owner" or "admin";
}

internal static class FamilyEndpoints
{
    public static void Map(WebApplication app)
    {
        var families = app.MapGroup("/api/v1/families").RequireAuthorization();
        families.AddEndpointFilter(async (context, next) =>
        {
            context.HttpContext.Response.Headers.CacheControl = "no-store";
            return await next(context);
        });
        families.MapPost("", CreateAsync);
        families.MapPost("/accept", AcceptAsync);
        var family = families.MapGroup("/{spaceId:guid}");
        family.MapGet("/members", MembersAsync);
        family.MapPost("/invitations", InviteAsync);
        family.MapGet("/invitations", InvitationsAsync);
        family.MapPost("/invitations/{id:guid}/revoke", RevokeInviteAsync);
        family.MapPost("/leave", LeaveAsync);
        family.MapPost("/transfer-owner", TransferOwnerAsync);
        family.MapPost("/members/revoke", RevokeMemberAsync);
        family.MapPost("/members/approve-revocation", ApproveRevocationAsync);
        FamilyMoney.Map(family);
        SharedPurchases.Map(family);
    }

    internal static async Task<FamilyAccess?> AccessAsync(NpgsqlTransaction transaction, Guid spaceId, Guid actor,
        CancellationToken cancellation, bool locked = true)
    {
        if (locked)
        {
            await using var takeLock = Command(transaction, "SELECT 1 FROM identity.spaces WHERE id = $1 AND kind = 'family' FOR UPDATE", spaceId);
            if (await takeLock.ExecuteScalarAsync(cancellation) is null) return null;
        }
        await using var query = Command(transaction, """
            SELECT a.role, s.mode FROM identity.spaces s JOIN identity.space_access a ON a.space_id = s.id
            WHERE s.id = $1 AND s.kind = 'family' AND a.user_id = $2
            """, spaceId, actor);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        return await reader.ReadAsync(cancellation) ? new(reader.GetString(0), reader.GetString(1)) : null;
    }

    private static async Task<IResult> CreateAsync(CreateFamily input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        var name = input.Name?.Trim();
        if (input.Id == Guid.Empty || name is not { Length: > 0 and <= 120 } || name.Contains('\0') ||
            input.Mode is not ("bank" or "virtual")) return Results.BadRequest();

        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        await using var insert = Command(transaction, """
            INSERT INTO identity.spaces(id, owner_id, kind, name, mode) VALUES ($1, $2, 'family', $3, $4)
            ON CONFLICT (id) DO NOTHING RETURNING id
            """, input.Id, actor, name, input.Mode);
        if (await insert.ExecuteScalarAsync(cancellation) is null)
        {
            await using var replay = Command(transaction, """
                SELECT 1 FROM identity.spaces WHERE id = $1 AND owner_id = $2 AND kind = 'family' AND name = $3 AND mode = $4
                """, input.Id, actor, name, input.Mode);
            return await replay.ExecuteScalarAsync(cancellation) is 1 ? Results.Ok(new { input.Id }) : Results.Conflict();
        }

        await using var initialize = Command(transaction, """
            WITH added AS (INSERT INTO identity.family_members(space_id, user_id, role) VALUES ($1, $2, 'owner'))
            INSERT INTO ledger.accounts(space_id, id, name, kind, opened_on) VALUES ($1, $1, $3, 'shared', CURRENT_DATE);
            """, input.Id, actor, name);
        await initialize.ExecuteNonQueryAsync(cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Json(new { input.Id }, statusCode: 201);
    }

    private static async Task<IResult> MembersAsync(Guid spaceId, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        var actor = MobileIdentity.UserId(principal);
        if (await AccessAsync(transaction, spaceId, actor, cancellation) is null)
            return Results.NotFound();
        var members = await ListMembersAsync(transaction, spaceId, cancellation);
        return Results.Ok(members.Select(m => new { m.Id, m.Login, m.Role, isCurrent = m.Id == actor }));
    }

    internal static async Task<List<FamilyMember>> ListMembersAsync(NpgsqlTransaction transaction, Guid spaceId,
        CancellationToken cancellation)
    {
        await using var query = Command(transaction, """
            SELECT m.user_id, u.login, m.role FROM identity.family_members m
            JOIN identity.users u ON u.id = m.user_id WHERE m.space_id = $1 AND m.revoked_at IS NULL
            ORDER BY u.login
            """, spaceId);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        var members = new List<FamilyMember>();
        while (await reader.ReadAsync(cancellation))
            members.Add(new(reader.GetGuid(0), reader.GetString(1), reader.GetString(2)));
        return members;
    }

    private static async Task<IResult> InviteAsync(Guid spaceId, FamilyInvite input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        var login = IdentityStore.NormalizeLogin(input.Login);
        if (input.Id == Guid.Empty || login is null || input.Role is not ("admin" or "member" or "observer"))
            return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await AccessAsync(transaction, spaceId, actor, cancellation) is not { Manages: true } access ||
            (input.Role == "admin" && access.Role != "owner")) return Results.NotFound();

        var code = WebEncoders.Base64UrlEncode(RandomNumberGenerator.GetBytes(32));
        await using var insert = Command(transaction, """
            INSERT INTO identity.family_invitations(space_id, id, token_hash, invitee, role, issued_by, expires_at)
            VALUES ($1, $2, $3, $4, $5, $6, now() + interval '1 day')
            ON CONFLICT (space_id, id) DO NOTHING RETURNING expires_at
            """, spaceId, input.Id, Hash(code), login, input.Role, actor);
        if (await insert.ExecuteScalarAsync(cancellation) is not DateTime expiry) return Results.Conflict();
        await transaction.CommitAsync(cancellation);
        return Results.Json(new { input.Id, code, expiresAt = expiry }, statusCode: 201);
    }

    private static async Task<IResult> InvitationsAsync(Guid spaceId, ClaimsPrincipal principal, NpgsqlDataSource data,
        CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await AccessAsync(transaction, spaceId, actor, cancellation) is not { Manages: true }) return Results.NotFound();
        await using var query = Command(transaction, """
            SELECT id, invitee, role FROM identity.family_invitations
            WHERE space_id = $1 AND expires_at > now() AND consumed_at IS NULL AND revoked_at IS NULL
            """, spaceId);
        await using var reader = await query.ExecuteReaderAsync(cancellation);
        var invitations = new List<object>();
        while (await reader.ReadAsync(cancellation))
            invitations.Add(new { id = reader.GetGuid(0), login = reader.GetString(1), role = reader.GetString(2) });
        return Results.Ok(invitations);
    }

    private static async Task<IResult> RevokeInviteAsync(Guid spaceId, Guid id, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await AccessAsync(transaction, spaceId, MobileIdentity.UserId(principal), cancellation) is not { Manages: true } access)
            return Results.NotFound();
        await using var revoke = Command(transaction, """
            UPDATE identity.family_invitations SET revoked_at = COALESCE(revoked_at, now())
            WHERE space_id = $1 AND id = $2 AND consumed_at IS NULL AND (role <> 'admin' OR $3 = 'owner')
            """, spaceId, id, access.Role);
        if (await revoke.ExecuteNonQueryAsync(cancellation) == 0) return Results.NotFound();
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { id });
    }

    private static async Task<IResult> AcceptAsync(AcceptFamilyInvite input, ClaimsPrincipal principal, NpgsqlDataSource data,
        CancellationToken cancellation)
    {
        if (!IdentityStore.IsToken(input.Code)) return Results.BadRequest();
        var actor = MobileIdentity.UserId(principal);
        var hash = Hash(input.Code!);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        await using var locate = Command(transaction, """
            SELECT s.id FROM identity.family_invitations i JOIN identity.spaces s ON s.id = i.space_id
            JOIN identity.users u ON u.id = $2 AND u.login = i.invitee WHERE i.token_hash = $1 FOR UPDATE OF s
            """, hash, actor);
        if (await locate.ExecuteScalarAsync(cancellation) is not Guid spaceId) return Results.NotFound();
        var members = await ListMembersAsync(transaction, spaceId, cancellation);
        if (members.Count >= 5 || members.Any(member => member.Id == actor)) return Results.Conflict();

        await using var consume = Command(transaction, """
            UPDATE identity.family_invitations i SET consumed_at = now()
            WHERE i.token_hash = $1 AND i.expires_at > now() AND i.consumed_at IS NULL AND i.revoked_at IS NULL
              AND EXISTS (SELECT 1 FROM identity.space_access a WHERE a.space_id = i.space_id
                  AND a.user_id = i.issued_by AND (a.role = 'owner' OR (a.role = 'admin' AND i.role <> 'admin')))
            RETURNING role
            """, hash);
        if (await consume.ExecuteScalarAsync(cancellation) is not string role) return Results.NotFound();
        await using var add = Command(transaction, """
            INSERT INTO identity.family_members(space_id, user_id, role) VALUES ($1, $2, $3)
            ON CONFLICT (space_id, user_id) DO UPDATE SET role = EXCLUDED.role, joined_at = now(), revoked_at = NULL
            """, spaceId, actor, role);
        await add.ExecuteNonQueryAsync(cancellation);
        await ClearApprovalsAsync(transaction, spaceId, cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { id = spaceId });
    }

    private static async Task<IResult> LeaveAsync(Guid spaceId, ClaimsPrincipal principal, NpgsqlDataSource data,
        CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        var access = await AccessAsync(transaction, spaceId, actor, cancellation);
        if (access is null) return Results.NotFound();
        if (access.Role == "owner") return Results.Conflict(new { code = "transfer_ownership_first" });
        await RevokeAsync(transaction, spaceId, actor, cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { id = spaceId });
    }

    private static async Task<IResult> TransferOwnerAsync(Guid spaceId, FamilyMemberChange input, ClaimsPrincipal principal,
        NpgsqlDataSource data, CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: "owner" }) return Results.NotFound();
        var members = await ListMembersAsync(transaction, spaceId, cancellation);
        if (!members.Exists(m => m.Id == input.UserId && m.Role is "member" or "admin")) return Results.BadRequest();
        await using var update = Command(transaction, """
            WITH members AS (
                UPDATE identity.family_members SET role = CASE WHEN user_id = $2 THEN 'admin' ELSE 'owner' END
                WHERE space_id = $1 AND user_id IN ($2, $3)
            ), space AS (UPDATE identity.spaces SET owner_id = $3 WHERE id = $1)
            UPDATE identity.family_invitations SET revoked_at = now()
            WHERE space_id = $1 AND role = 'admin' AND consumed_at IS NULL AND revoked_at IS NULL;
            """, spaceId, actor, input.UserId);
        await update.ExecuteNonQueryAsync(cancellation);
        await ClearApprovalsAsync(transaction, spaceId, cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { id = input.UserId });
    }

    private static async Task<IResult> ApproveRevocationAsync(Guid spaceId, FamilyMemberChange input,
        ClaimsPrincipal principal, NpgsqlDataSource data, CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await AccessAsync(transaction, spaceId, actor, cancellation) is not { Role: not "observer" } ||
            input.UserId == actor) return Results.NotFound();
        var members = await ListMembersAsync(transaction, spaceId, cancellation);
        if (!members.Exists(m => m.Id == input.UserId && m.Role is "admin" or "member")) return Results.NotFound();
        await using var approve = Command(transaction, """
            INSERT INTO identity.family_revocation_approvals(space_id, target_id, voter_id) VALUES ($1, $2, $3)
            ON CONFLICT DO NOTHING
            """, spaceId, input.UserId, actor);
        await approve.ExecuteNonQueryAsync(cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { id = input.UserId });
    }

    private static async Task<IResult> RevokeMemberAsync(Guid spaceId, FamilyMemberChange input,
        ClaimsPrincipal principal, NpgsqlDataSource data, CancellationToken cancellation)
    {
        var actor = MobileIdentity.UserId(principal);
        await using var connection = await data.OpenConnectionAsync(cancellation);
        await using var transaction = await connection.BeginTransactionAsync(cancellation);
        if (await AccessAsync(transaction, spaceId, actor, cancellation) is not { Manages: true } access)
            return Results.NotFound();
        var members = await ListMembersAsync(transaction, spaceId, cancellation);
        var target = members.Find(m => m.Id == input.UserId);
        if (target is null || target.Id == actor || target.Role == "owner" ||
            (target.Role == "admin" && access.Role != "owner")) return Results.NotFound();
        if (target.Role != "observer")
        {
            await using var count = Command(transaction, """
                SELECT count(*) FROM identity.family_revocation_approvals
                WHERE space_id = $1 AND target_id = $2 AND voter_id <> $3
                """, spaceId, target.Id, actor);
            var required = members.Count(m => m.Role != "observer" && m.Id != target.Id && m.Id != actor);
            if ((long)(await count.ExecuteScalarAsync(cancellation))! != required)
                return Results.Conflict(new { code = "revocation_needs_approval" });
        }
        await RevokeAsync(transaction, spaceId, target.Id, cancellation);
        await transaction.CommitAsync(cancellation);
        return Results.Ok(new { id = target.Id });
    }

    private static async Task RevokeAsync(NpgsqlTransaction transaction, Guid spaceId, Guid userId, CancellationToken cancellation)
    {
        await using var revoke = Command(transaction, """
            WITH revoked AS (UPDATE identity.family_members SET revoked_at = now() WHERE space_id = $1 AND user_id = $2)
            UPDATE identity.family_invitations SET revoked_at = now()
            WHERE space_id = $1 AND consumed_at IS NULL AND revoked_at IS NULL AND
                (issued_by = $2 OR invitee = (SELECT login FROM identity.users WHERE id = $2));
            """, spaceId, userId);
        await revoke.ExecuteNonQueryAsync(cancellation);
        await ClearApprovalsAsync(transaction, spaceId, cancellation);
    }

    private static async Task ClearApprovalsAsync(NpgsqlTransaction transaction, Guid spaceId, CancellationToken cancellation)
    {
        await using var clear = Command(transaction, """
            WITH approvals AS (DELETE FROM identity.family_revocation_approvals WHERE space_id = $1)
            DELETE FROM budgets.family_close_votes WHERE space_id = $1;
            """, spaceId);
        await clear.ExecuteNonQueryAsync(cancellation);
    }

    private static byte[] Hash(string code) => SHA256.HashData(Encoding.ASCII.GetBytes(code));
}
