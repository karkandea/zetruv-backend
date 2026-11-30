using System.Net;
using System.Text;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Configuration;
using Zetruv.Api.Features.Shipping;

var settings = new ConfigurationBuilder().AddInMemoryCollection(
    new Dictionary<string, string?>
    {
        ["RajaOngkir:ShippingCost:ApiKey"] = "synthetic-komerce-key",
        ["RajaOngkir:ShippingCost:OriginId"] = "31555",
        ["RajaOngkir:ShippingCost:Couriers"] = "jne:jnt"
    }).Build();

var handler = new FakeHandler();
var provider = new KomerceShippingCostProvider(
    new FakeClientFactory(handler), settings, new MemoryCache(new MemoryCacheOptions()));
var passed = 0;
void Check(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException("FAIL: " + message);
    passed++;
    Console.WriteLine("PASS: " + message);
}

var calls = 0;
handler.Reply = async request =>
{
    calls++;
    Check(request.Headers.Contains("key"), "API key is sent only in the key header");
    if (request.Method == HttpMethod.Get)
    {
        Check(request.RequestUri?.AbsolutePath.EndsWith(
            "/destination/domestic-destination", StringComparison.Ordinal) == true,
            "destination search uses Shipping Cost API endpoint");
        return Json(200, """
        {
          "meta":{"code":200,"status":"success"},
          "data":[{
            "id":68423,"label":"Dago, Coblong, Kota Bandung, Jawa Barat, 40135",
            "province_name":"Jawa Barat","city_name":"Kota Bandung",
            "district_name":"Coblong","subdistrict_name":"Dago","zip_code":"40135"
          }]
        }
        """);
    }

    Check(request.RequestUri?.AbsolutePath.EndsWith(
        "/calculate/domestic-cost", StringComparison.Ordinal) == true,
        "shipping calculation uses domestic-cost endpoint");
    var form = await request.Content!.ReadAsStringAsync();
    Check(form.Contains("origin=31555") && form.Contains("destination=68423") &&
        form.Contains("weight=1000") && form.Contains("courier=jne%3Ajnt"),
        "origin, resolved destination, grams and courier list are form-encoded");
    return Json(200, """
    {
      "meta":{"code":200,"status":"success"},
      "data":[
        {"name":"JNE","code":"jne","service":"REG","description":"Regular",
         "cost":18000,"etd":"2-3 day"},
        {"name":"J&T","code":"jnt","service":"EZ","description":"Regular",
         "cost":19000,"etd":"3 day"}
      ]
    }
    """);
};

var rates = await provider.QuoteAsync(new ShippingProviderQuoteRequest(
    1000, "Bandung", "Jawa Barat", "40135", "Coblong", "Dago"));
Check(calls == 2, "one destination lookup and one rate calculation");
Check(rates.Count == 2, "both returned courier services are retained");
Check(rates[0].ServiceCode == "JNE:REG" && rates[0].Amount == 18000m &&
    rates[0].EtaMinDays == 2 && rates[0].EtaMaxDays == 3,
    "rate, service code and ETA are mapped accurately");
Check(rates[1].ServiceCode == "JNT:EZ" && rates[1].Amount == 19000m &&
    rates[1].EtaMinDays == 3 && rates[1].EtaMaxDays == 3,
    "single-value ETA is normalized");

var noKey = new ConfigurationBuilder().AddInMemoryCollection(
    new Dictionary<string, string?> { ["RajaOngkir:ShippingCost:OriginId"] = "31555" }).Build();
var missingKey = new KomerceShippingCostProvider(
    new FakeClientFactory(new FakeHandler()), noKey,
    new MemoryCache(new MemoryCacheOptions()));
try
{
    await missingKey.QuoteAsync(new ShippingProviderQuoteRequest(
        500, "Bandung", "Jawa Barat", "40135", "Coblong", "Dago"));
    throw new InvalidOperationException("FAIL: missing API key must fail closed");
}
catch (ShippingProviderException exception)
{
    Check(exception.IsConfigurationError, "missing API key is reported as configuration failure");
}

var noOrigin = new ConfigurationBuilder().AddInMemoryCollection(
    new Dictionary<string, string?> { ["RajaOngkir:ShippingCost:ApiKey"] = "synthetic-key" }).Build();
var missingOrigin = new KomerceShippingCostProvider(
    new FakeClientFactory(new FakeHandler()), noOrigin,
    new MemoryCache(new MemoryCacheOptions()));
try
{
    await missingOrigin.QuoteAsync(new ShippingProviderQuoteRequest(
        500, "Bandung", "Jawa Barat", "40135", "Coblong", "Dago"));
    throw new InvalidOperationException("FAIL: missing origin must fail closed");
}
catch (ShippingProviderException exception)
{
    Check(exception.IsConfigurationError, "missing shipping origin is reported as configuration failure");
}

Console.WriteLine($"PASS: {passed} Komerce shipping contract checks.");

static HttpResponseMessage Json(HttpStatusCode status, string json) =>
    new(status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };

static HttpResponseMessage Json(int status, string json) => Json((HttpStatusCode)status, json);

sealed class FakeHandler : HttpMessageHandler
{
    public Func<HttpRequestMessage, Task<HttpResponseMessage>> Reply { get; set; } =
        _ => throw new InvalidOperationException("Unexpected HTTP request.");

    protected override Task<HttpResponseMessage> SendAsync(
        HttpRequestMessage request, CancellationToken cancellationToken) => Reply(request);
}

sealed class FakeClientFactory(HttpMessageHandler handler) : IHttpClientFactory
{
    public HttpClient CreateClient(string name) =>
        new(handler, disposeHandler: false)
        {
            BaseAddress = new Uri("https://rajaongkir.komerce.id/api/v1/")
        };
}
