using System.Security.Claims;
using System.Text.Encodings.Web;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Identity;
using Microsoft.AspNetCore.RateLimiting;
using Microsoft.Extensions.Options;
using Microsoft.AspNetCore.Mvc;
using Npgsql;

internal static class MobileIdentity
{
    internal const string Scheme = "MobileBearer";

    public static void AddServices(IServiceCollection services)
    {
        services.AddSingleton<IPasswordHasher<IdentityAccount>, PasswordHasher<IdentityAccount>>();
        services.AddSingleton<IdentityStore>();
        services.AddAuthentication(Scheme).AddScheme<AuthenticationSchemeOptions, MobileBearerHandler>(Scheme, _ => { });
        services.AddAuthorization();
        services.AddRateLimiter(options =>
        {
            options.RejectionStatusCode = StatusCodes.Status429TooManyRequests;
            options.AddFixedWindowLimiter("mobile-credentials", limit =>
            {
                limit.PermitLimit = 30;
                limit.Window = TimeSpan.FromMinutes(1);
            });
        });
    }

    public static void MapEndpoints(WebApplication app)
    {
        var credentials = app.MapGroup("/api/v1/mobile")
            .WithMetadata(new RequestSizeLimitAttribute(4096));
        credentials.AddEndpointFilter(PreventCachingAsync);
        credentials.MapPost("/invitations/accept", AcceptAsync).RequireRateLimiting("mobile-credentials");
        credentials.MapPost("/sessions", LoginAsync).RequireRateLimiting("mobile-credentials");
        credentials.MapPost("/sessions/refresh", RefreshAsync).RequireRateLimiting("mobile-credentials");
        credentials.MapPost("/sessions/logout", LogoutAsync);

        var spaces = app.MapGroup("/api/v1/spaces").RequireAuthorization();
        spaces.AddEndpointFilter(PreventCachingAsync);
        spaces.MapGet("", async (ClaimsPrincipal principal, IdentityStore store, CancellationToken cancellation) =>
            Results.Ok(await store.ReadSpacesAsync(UserId(principal), cancellation)));
        spaces.MapGet("/{id:guid}", async (Guid id, ClaimsPrincipal principal, IdentityStore store, CancellationToken cancellation) =>
        {
            var spaces = await store.ReadSpacesAsync(UserId(principal), cancellation);
            return spaces.SingleOrDefault(space => space.Id == id) is { } space
                ? Results.Ok(space)
                : Results.NotFound();
        });
    }

    public static async Task<int> RunOperatorCommandAsync(string[] args, IServiceProvider services)
    {
        var store = services.GetRequiredService<IdentityStore>();
        if (args is ["--apply-identity-schema"])
        {
            await store.ApplySchemaAsync();
            return 0;
        }

        var login = IdentityStore.NormalizeLogin(args[1]);
        if (login is null || await store.IssueInvitationAsync(login) is not { } code)
        {
            Console.Error.WriteLine("Invalid login or invitation already accepted.");
            return 1;
        }
        Console.WriteLine(code);
        return 0;
    }

    private static async Task<IResult> AcceptAsync(AcceptInvitation request, IdentityStore store, CancellationToken cancellation)
    {
        if (!IdentityStore.IsToken(request.Code) || request.Password is not { Length: >= 12 and <= 128 })
            return Results.BadRequest();

        var session = await store.AcceptAsync(request.Code!, request.Password, cancellation);
        return session is null ? Results.Unauthorized() : Results.Json(session, statusCode: 201);
    }

    private static async Task<IResult> LoginAsync(LoginRequest request, IdentityStore store, CancellationToken cancellation)
    {
        var login = IdentityStore.NormalizeLogin(request.Login);
        if (login is null || request.Password is not { Length: >= 1 and <= 128 })
            return Results.BadRequest();

        var session = await store.LoginAsync(login, request.Password, cancellation);
        return session is null ? Results.Unauthorized() : Results.Ok(session);
    }

    private static async Task<IResult> RefreshAsync(Refresh request, IdentityStore store, CancellationToken cancellation)
    {
        var session = IdentityStore.IsToken(request.RefreshToken)
            ? await store.RefreshAsync(request.RefreshToken!, cancellation)
            : null;
        return session is null ? Results.Unauthorized() : Results.Ok(session);
    }

    private static async Task<IResult> LogoutAsync(Refresh request, IdentityStore store, CancellationToken cancellation)
    {
        if (IdentityStore.IsToken(request.RefreshToken))
            await store.LogoutAsync(request.RefreshToken!, cancellation);
        return Results.NoContent();
    }

    internal static Guid UserId(ClaimsPrincipal principal) => Guid.Parse(principal.FindFirstValue(ClaimTypes.NameIdentifier)!);

    private static ValueTask<object?> PreventCachingAsync(EndpointFilterInvocationContext context, EndpointFilterDelegate next)
    {
        context.HttpContext.Response.Headers.CacheControl = "no-store";
        return next(context);
    }

    internal sealed record AcceptInvitation(string? Code, string? Password);
    internal sealed record LoginRequest(string? Login, string? Password);
    internal sealed record Refresh(string? RefreshToken);
}

internal sealed class MobileBearerHandler(
    IOptionsMonitor<AuthenticationSchemeOptions> options, ILoggerFactory logger, UrlEncoder encoder, IdentityStore store)
    : AuthenticationHandler<AuthenticationSchemeOptions>(options, logger, encoder)
{
    protected override async Task<AuthenticateResult> HandleAuthenticateAsync()
    {
        var header = Request.Headers.Authorization.ToString();
        const string prefix = "Bearer ";
        if (!header.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            return AuthenticateResult.NoResult();

        var token = header[prefix.Length..];
        if (!IdentityStore.IsToken(token) || await store.FindUserAsync(token, Context.RequestAborted) is not { } userId)
            return AuthenticateResult.Fail("Invalid mobile session.");

        var identity = new ClaimsIdentity([new Claim(ClaimTypes.NameIdentifier, userId.ToString())], Scheme.Name);
        return AuthenticateResult.Success(new AuthenticationTicket(new ClaimsPrincipal(identity), Scheme.Name));
    }

    protected override Task HandleChallengeAsync(AuthenticationProperties properties)
    {
        Response.Headers.WWWAuthenticate = "Bearer";
        return base.HandleChallengeAsync(properties);
    }
}
