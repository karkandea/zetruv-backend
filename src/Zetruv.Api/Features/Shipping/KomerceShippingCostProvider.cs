using System.Globalization;
using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Extensions.Caching.Memory;

namespace Zetruv.Api.Features.Shipping;

public sealed class ShippingProviderException(
    string message,
    bool isConfigurationError = false) : Exception(message)
{
    public bool IsConfigurationError { get; } = isConfigurationError;
}

public sealed class KomerceShippingCostProvider(
    IHttpClientFactory httpClients,
    IConfiguration configuration,
    IMemoryCache cache) : IShippingProvider
{
    private const string ClientName = "zetruv-rajaongkir-cost";
    private static readonly TimeSpan DestinationCacheLifetime = TimeSpan.FromHours(12);
    private const string DefaultCouriers = "jne:jnt:sicepat:ninja:tiki:pos:anteraja";

    public string Name => "komerce";

    public async Task<IReadOnlyList<ShippingProviderRate>> QuoteAsync(
        ShippingProviderQuoteRequest request,
        CancellationToken cancellationToken = default)
    {
        var apiKey = configuration["RajaOngkir:ShippingCost:ApiKey"]?.Trim();
        if (string.IsNullOrWhiteSpace(apiKey))
            throw new ShippingProviderException(
                "RajaOngkir Shipping Cost API key is not configured.", isConfigurationError: true);

        if (!int.TryParse(configuration["RajaOngkir:ShippingCost:OriginId"],
                NumberStyles.None, CultureInfo.InvariantCulture, out var originId) || originId <= 0)
            throw new ShippingProviderException(
                "RajaOngkir shipping origin is not configured. Set the verified origin destination ID.",
                isConfigurationError: true);

        var destinationId = await ResolveDestinationIdAsync(request, apiKey, cancellationToken);
        if (!destinationId.HasValue)
            return [];

        var couriers = configuration["RajaOngkir:ShippingCost:Couriers"]?.Trim();
        if (string.IsNullOrWhiteSpace(couriers)) couriers = DefaultCouriers;

        var body = new Dictionary<string, string>
        {
            ["origin"] = originId.ToString(CultureInfo.InvariantCulture),
            ["destination"] = destinationId.Value.ToString(CultureInfo.InvariantCulture),
            ["weight"] = request.TotalWeightGrams.ToString(CultureInfo.InvariantCulture),
            ["courier"] = couriers,
            ["price"] = "lowest"
        };

        try
        {
            using var message = new HttpRequestMessage(HttpMethod.Post, "calculate/domestic-cost")
            {
                Content = new FormUrlEncodedContent(body)
            };
            message.Headers.TryAddWithoutValidation("key", apiKey);
            using var response = await httpClients.CreateClient(ClientName)
                .SendAsync(message, HttpCompletionOption.ResponseHeadersRead, cancellationToken);

            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
                throw new ShippingProviderException(
                    "RajaOngkir rejected the Shipping Cost API key. Check the DEV secret.",
                    isConfigurationError: true);
            if (response.StatusCode == HttpStatusCode.UnprocessableEntity)
                throw new ShippingProviderException(
                    "RajaOngkir rejected the configured courier list. Check ShippingCost:Couriers.",
                    isConfigurationError: true);
            if (response.StatusCode == HttpStatusCode.BadRequest)
                return [];
            if (!response.IsSuccessStatusCode)
                throw new ShippingProviderException(
                    "RajaOngkir is temporarily unavailable. Please request the shipping rate again.");

            await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken);
            using var document = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken);
            if (!document.RootElement.TryGetProperty("data", out var data) ||
                data.ValueKind != JsonValueKind.Array)
                return [];

            var rates = new List<ShippingProviderRate>();
            foreach (var item in data.EnumerateArray())
            {
                var courierCode = ReadString(item, "code");
                var courierName = ReadString(item, "name");
                var service = ReadString(item, "service");
                var amount = ReadDecimal(item, "cost");
                if (string.IsNullOrWhiteSpace(courierCode) ||
                    string.IsNullOrWhiteSpace(service) ||
                    !amount.HasValue || amount.Value < 0)
                    continue;

                var description = ReadString(item, "description");
                var serviceName = string.Join(" · ",
                    new[] { courierName, service, description }
                        .Where(value => !string.IsNullOrWhiteSpace(value)));
                if (serviceName.Length > 120) serviceName = serviceName[..120];
                var (etaMin, etaMax) = ParseEta(ReadString(item, "etd"));

                rates.Add(new ShippingProviderRate(
                    $"{courierCode.Trim().ToUpperInvariant()}:{service.Trim().ToUpperInvariant()}",
                    serviceName,
                    amount.Value,
                    etaMin,
                    etaMax));
            }

            return rates.OrderBy(rate => rate.Amount)
                .ThenBy(rate => rate.ServiceName, StringComparer.OrdinalIgnoreCase)
                .ToList();
        }
        catch (ShippingProviderException)
        {
            throw;
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new ShippingProviderException(
                "RajaOngkir request timed out. Please request the shipping rate again.");
        }
        catch (HttpRequestException)
        {
            throw new ShippingProviderException(
                "RajaOngkir is temporarily unavailable. Please request the shipping rate again.");
        }
        catch (JsonException)
        {
            throw new ShippingProviderException(
                "RajaOngkir returned an invalid shipping-rate response.");
        }
    }

    private async Task<int?> ResolveDestinationIdAsync(
        ShippingProviderQuoteRequest address,
        string apiKey,
        CancellationToken cancellationToken)
    {
        var queryParts = new[]
        {
            address.Subdistrict,
            address.District,
            address.City,
            address.Province,
            address.PostalCode
        }.Where(value => !string.IsNullOrWhiteSpace(value));
        var search = string.Join(" ", queryParts);
        if (string.IsNullOrWhiteSpace(search)) return null;

        var cacheKey = "komerce-shipping-destination:" + NormalizeLocation(search);
        if (cache.TryGetValue<int>(cacheKey, out var cachedId)) return cachedId;

        try
        {
            var url = "destination/domestic-destination?search=" +
                      Uri.EscapeDataString(search) + "&limit=50&offset=0";
            using var message = new HttpRequestMessage(HttpMethod.Get, url);
            message.Headers.TryAddWithoutValidation("key", apiKey);
            using var response = await httpClients.CreateClient(ClientName)
                .SendAsync(message, HttpCompletionOption.ResponseHeadersRead, cancellationToken);

            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
                throw new ShippingProviderException(
                    "RajaOngkir rejected the Shipping Cost API key. Check the DEV secret.",
                    isConfigurationError: true);
            if (response.StatusCode == HttpStatusCode.NotFound ||
                response.StatusCode == HttpStatusCode.BadRequest)
                return null;
            if (!response.IsSuccessStatusCode)
                throw new ShippingProviderException(
                    "RajaOngkir destination search is temporarily unavailable.");

            await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken);
            using var document = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken);
            if (!document.RootElement.TryGetProperty("data", out var data) ||
                data.ValueKind != JsonValueKind.Array)
                return null;

            var matches = data.EnumerateArray()
                .Where(item =>
                    Matches(item, "province_name", address.Province) &&
                    Matches(item, "city_name", address.City) &&
                    Matches(item, "district_name", address.District) &&
                    (string.IsNullOrWhiteSpace(address.Subdistrict) ||
                     Matches(item, "subdistrict_name", address.Subdistrict)) &&
                    Matches(item, "zip_code", address.PostalCode))
                .Select(item => ReadInt(item, "id"))
                .Where(id => id > 0)
                .Distinct()
                .ToArray();

            if (matches.Length != 1) return null;

            cache.Set(cacheKey, matches[0], DestinationCacheLifetime);
            return matches[0];
        }
        catch (ShippingProviderException)
        {
            throw;
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new ShippingProviderException(
                "RajaOngkir destination search timed out. Please try again.");
        }
        catch (HttpRequestException)
        {
            throw new ShippingProviderException(
                "RajaOngkir destination search is temporarily unavailable.");
        }
        catch (JsonException)
        {
            throw new ShippingProviderException(
                "RajaOngkir returned an invalid destination response.");
        }
    }

    private static bool Matches(JsonElement item, string property, string? expected)
    {
        if (string.IsNullOrWhiteSpace(expected)) return true;
        return NormalizeLocation(ReadString(item, property)) == NormalizeLocation(expected);
    }

    private static string NormalizeLocation(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return string.Empty;
        var normalized = value.Trim().ToLowerInvariant();
        normalized = Regex.Replace(normalized,
            @"\b(kota administrasi|kabupaten administrasi|kabupaten|kecamatan|kelurahan|desa|kota|kab|kec|kel)\b\.? ",
            " ");
        normalized = Regex.Replace(normalized, @"[^a-z0-9]+", " ");
        return Regex.Replace(normalized, @"\s+", " ").Trim();
    }

    private static (int? Min, int? Max) ParseEta(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return (null, null);
        var numbers = Regex.Matches(value, @"\d+")
            .Select(match => int.TryParse(match.Value, NumberStyles.None,
                CultureInfo.InvariantCulture, out var number) ? number : 0)
            .Where(number => number > 0)
            .Take(2)
            .ToArray();
        return numbers.Length switch
        {
            0 => (null, null),
            1 => (numbers[0], numbers[0]),
            _ => (Math.Min(numbers[0], numbers[1]), Math.Max(numbers[0], numbers[1]))
        };
    }

    private static string? ReadString(JsonElement element, string property)
    {
        if (!element.TryGetProperty(property, out var value)) return null;
        return value.ValueKind switch
        {
            JsonValueKind.String => value.GetString(),
            JsonValueKind.Number => value.GetRawText(),
            _ => null
        };
    }

    private static int ReadInt(JsonElement element, string property)
    {
        if (!element.TryGetProperty(property, out var value)) return 0;
        if (value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var number)) return number;
        return value.ValueKind == JsonValueKind.String &&
               int.TryParse(value.GetString(), NumberStyles.None,
                   CultureInfo.InvariantCulture, out number) ? number : 0;
    }

    private static decimal? ReadDecimal(JsonElement element, string property)
    {
        if (!element.TryGetProperty(property, out var value)) return null;
        if (value.ValueKind == JsonValueKind.Number && value.TryGetDecimal(out var number))
            return number;
        return value.ValueKind == JsonValueKind.String &&
               decimal.TryParse(value.GetString(), NumberStyles.Number,
                   CultureInfo.InvariantCulture, out number) ? number : null;
    }
}
