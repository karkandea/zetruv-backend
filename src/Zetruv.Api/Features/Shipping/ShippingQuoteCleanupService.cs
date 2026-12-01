using Microsoft.EntityFrameworkCore;
using Zetruv.Api.Persistence;

namespace Zetruv.Api.Features.Shipping;

public sealed class ShippingQuoteCleanupService(
    IServiceScopeFactory scopeFactory,
    ILogger<ShippingQuoteCleanupService> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromMinutes(1));
        while (!stoppingToken.IsCancellationRequested)
        {
            try
            {
                await using var scope = scopeFactory.CreateAsyncScope();
                var db = scope.ServiceProvider.GetRequiredService<ZetruvDbContext>();
                var now = DateTimeOffset.UtcNow;
                await db.Set<ShippingQuote>()
                    .Where(x => (x.ExpiresAt <= now || x.ConsumedAt != null) &&
                        (x.RecipientName != "" || x.Phone != "" || x.AddressLine1 != "" ||
                        x.AddressLine2 != null || x.District != "" || x.City != "" ||
                        x.Province != "" || x.PostalCode != ""))
                    .ExecuteUpdateAsync(s => s
                        .SetProperty(x => x.RecipientName, "")
                        .SetProperty(x => x.Phone, "")
                        .SetProperty(x => x.AddressLine1, "")
                        .SetProperty(x => x.AddressLine2, (string?)null)
                        .SetProperty(x => x.District, "")
                        .SetProperty(x => x.City, "")
                        .SetProperty(x => x.Province, "")
                        .SetProperty(x => x.PostalCode, ""), stoppingToken);
            }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { break; }
            catch (Exception exception) { logger.LogError(exception, "Failed to scrub expired shipping quotes."); }
            if (!await timer.WaitForNextTickAsync(stoppingToken)) break;
        }
    }
}
