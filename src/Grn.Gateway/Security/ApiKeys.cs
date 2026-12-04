using System.Security.Cryptography;
using System.Text;

namespace Grn.Gateway.Security;

public enum CallerRole { None, Device, Supervisor }

/// <summary>Marks an endpoint that only supervisors may call (approve, reject, browse receipts and photos).</summary>
public sealed class SupervisorOnlyAttribute : Attribute;

public static class SupervisorOnlyExtensions
{
    public static TBuilder RequireSupervisor<TBuilder>(this TBuilder builder) where TBuilder : IEndpointConventionBuilder =>
        builder.WithMetadata(new SupervisorOnlyAttribute());
}

/// <summary>
/// Access keys sent by the app in the X-Api-Key header. Device keys go in the phones' settings; supervisor keys
/// also allow review. Keys are compared as SHA-256 hashes in constant time.
/// </summary>
public sealed class ApiKeyValidator
{
    public const string Header = "X-Api-Key";

    private readonly byte[][] _device;
    private readonly byte[][] _supervisor;

    public ApiKeyValidator(IEnumerable<string>? deviceKeys, IEnumerable<string>? supervisorKeys)
    {
        _device = Hashes(deviceKeys);
        _supervisor = Hashes(supervisorKeys);
    }

    /// <summary>False when no key is configured: every caller is let through (development only).</summary>
    public bool Enabled => _device.Length + _supervisor.Length > 0;

    public CallerRole Classify(string? key)
    {
        if (string.IsNullOrEmpty(key)) return CallerRole.None;
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(key));
        // Check every key, so the time taken does not reveal which list (if any) matched.
        var supervisor = _supervisor.Aggregate(false, (found, k) => CryptographicOperations.FixedTimeEquals(k, hash) | found);
        var device = _device.Aggregate(false, (found, k) => CryptographicOperations.FixedTimeEquals(k, hash) | found);
        return supervisor ? CallerRole.Supervisor : device ? CallerRole.Device : CallerRole.None;
    }

    private static byte[][] Hashes(IEnumerable<string>? keys)
    {
        var list = (keys ?? []).Where(k => !string.IsNullOrWhiteSpace(k)).Select(k => k.Trim()).ToList();
        var weak = list.FirstOrDefault(k => k.Length < 24);
        if (weak is not null)
            throw new InvalidOperationException(
                "Access keys must be at least 24 characters; generate them with deploy\\new-key.ps1.");
        return list.Select(k => SHA256.HashData(Encoding.UTF8.GetBytes(k))).ToArray();
    }
}

public static class ApiKeyMiddleware
{
    /// <summary>Requires a valid key on every /api request; supervisor-only endpoints need a supervisor key.</summary>
    public static IApplicationBuilder UseApiKeys(this IApplicationBuilder app, ApiKeyValidator keys)
    {
        return app.Use(async (ctx, next) =>
        {
            if (!keys.Enabled || !ctx.Request.Path.StartsWithSegments("/api") || HttpMethods.IsOptions(ctx.Request.Method))
            {
                await next();
                return;
            }

            var role = keys.Classify(ctx.Request.Headers[ApiKeyValidator.Header].FirstOrDefault());
            if (role == CallerRole.None)
            {
                ctx.Response.StatusCode = StatusCodes.Status401Unauthorized;
                await ctx.Response.WriteAsJsonAsync(new ApiError("UNAUTHORIZED",
                    "Missing or wrong access key. Enter the key in the app's settings."));
                return;
            }

            var supervisorOnly = ctx.GetEndpoint()?.Metadata.GetMetadata<SupervisorOnlyAttribute>() is not null;
            if (supervisorOnly && role != CallerRole.Supervisor)
            {
                ctx.Response.StatusCode = StatusCodes.Status403Forbidden;
                await ctx.Response.WriteAsJsonAsync(new ApiError("FORBIDDEN", "This needs a supervisor key."));
                return;
            }

            ctx.Items[nameof(CallerRole)] = role;
            await next();
        });
    }
}
