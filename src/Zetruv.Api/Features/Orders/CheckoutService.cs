using System.Text.Json;
using Microsoft.EntityFrameworkCore;
using Zetruv.Api.Features.Catalog;
using Zetruv.Api.Features.GameAccounts;
using Zetruv.Api.Features.Shipping;
using Zetruv.Api.Persistence;

namespace Zetruv.Api.Features.Orders;

public sealed class CheckoutService(
    ZetruvDbContext db,
    ShippingService shippingService,
    ManualLoginCredentialService manualLoginCredentials,
    ManualLoginCredentialProtector deliveryProtector,
    ManualLoginReadinessService manualLoginReadiness,
    DiscountVoucherService discountVouchers)
{
    public async Task<CreateCheckoutOrderResult> CreateOrderAsync(
        CreateCheckoutOrderRequest request,
        Guid? customerUserId = null,
        CancellationToken cancellationToken = default,
        string? idempotencyKeyHash = null,
        string? idempotencyRequestHash = null)
    {
        var items = request.Items;
        if (items is null || items.Count == 0)
        {
            return CreateCheckoutOrderResult.Failure("At least one checkout item is required.");
        }

        if (string.IsNullOrWhiteSpace(request.CustomerEmail) &&
            string.IsNullOrWhiteSpace(request.CustomerPhone))
        {
            return CreateCheckoutOrderResult.Failure(
                "Customer email or phone is required.");
        }

        if (request.CartRevision is not null && (!customerUserId.HasValue || idempotencyKeyHash is null))
            return CreateCheckoutOrderResult.Failure("Verified idempotent checkout is required for cart purchases.");
        if (request.CartRevision is null && items.Any(x => x.CartLineId.HasValue))
            return CreateCheckoutOrderResult.Failure("Cart revision is required for cart lines.");

        var groupedItems = items
            .GroupBy(x => new
            {
                x.ProductVariantId,
                x.GameAccountValidationId,
                LoginCredentialsJson = CanonicalizeCredentials(x.LoginCredentials),
                DeliveryDetailsJson = CanonicalizeCredentials(x.DeliveryDetails)
            })
            .Select(x => new
            {
                x.Key.ProductVariantId,
                x.Key.GameAccountValidationId,
                x.Key.LoginCredentialsJson,
                LoginCredentials = x.First().LoginCredentials,
                x.Key.DeliveryDetailsJson,
                DeliveryDetails = x.First().DeliveryDetails,
                Quantity = x.Sum(i => i.Quantity)
            })
            .ToList();

        if (groupedItems.Count > 50 || groupedItems.Any(x => x.Quantity is < 1 or > 99))
        {
            return CreateCheckoutOrderResult.Failure(
                "Checkout supports up to 50 distinct lines and 99 units per line.");
        }

        var duplicateValidation = groupedItems
            .Where(x => x.GameAccountValidationId.HasValue)
            .GroupBy(x => x.GameAccountValidationId!.Value)
            .Any(x => x.Count() > 1);

        if (duplicateValidation)
        {
            return CreateCheckoutOrderResult.Failure(
                "A game account validation can only be used for one checkout line.");
        }

        var variantIds = groupedItems
            .Select(x => x.ProductVariantId)
            .Distinct()
            .ToArray();

        var variants = await db.ProductVariants
            .AsNoTracking()
            .Where(x => variantIds.Contains(x.Id))
            .Select(x => new
            {
                x.Id,
                x.Name,
                x.Sku,
                x.IconUrl, x.RankFrom, x.RankTo, x.RankFromIconUrl, x.RankToIconUrl,
                x.Price,
                x.StockQuantity,
                x.IsActive,
                ProductId = x.Product.Id,
                ProductName = x.Product.Name,
                ProductSlug = x.Product.Slug,
                ProductKind = x.Product.Kind,
                ProductFulfillmentMethod = x.Product.FulfillmentMethod,
                ProductThumbnailUrl = x.Product.ThumbnailUrl,
                ProductRequiresGameAccountValidation = x.Product.RequiresGameAccountValidation,
                ProductIsActive = x.Product.IsActive,
                CategoryIsActive = x.Product.Category.IsActive,
                GameName = x.Product.Game == null ? null : x.Product.Game.Name,
                GameIsActive = x.Product.Game == null || x.Product.Game.IsActive
            })
            .ToListAsync(cancellationToken);

        if (variants.Count != variantIds.Length)
        {
            return CreateCheckoutOrderResult.Failure(
                "One or more product variants do not exist.");
        }

        if (!customerUserId.HasValue &&
            variants.Any(x => x.ProductKind == ProductKind.GameVoucher))
        {
            return CreateCheckoutOrderResult.Failure(
                "Sign in with a verified customer account to purchase Game Voucher codes.");
        }

        // Digital checkout always needs the WhatsApp contact shown in the Figma flow.
        // Email alone is insufficient for fulfillment/support; merchandise keeps its
        // separate shipping-recipient contact validation.
        if (variants.Any(x => x.ProductKind != ProductKind.Merchandise) &&
            string.IsNullOrWhiteSpace(request.CustomerPhone))
        {
            return CreateCheckoutOrderResult.Failure(
                "WhatsApp phone is required for digital checkout.");
        }

        if (variants.Any(x => x.ProductKind == ProductKind.GameItem))
        {
            var phone = request.CustomerPhone?.Trim() ?? "";
            if (!GameItemDelivery.IsWhatsAppNumber(phone))
                return CreateCheckoutOrderResult.Failure("Use a valid WhatsApp number in international format for game items.");
            if (await GameItemDelivery.GetSupportPhoneAsync(db, cancellationToken) is null)
                return CreateCheckoutOrderResult.Failure("Game item support is not configured yet.");
        }

        var variantById = variants.ToDictionary(x => x.Id);
        var productIds = variants.Select(x => x.ProductId).Distinct().ToArray();
        var inputFields = await db.ProductInputFields
            .AsNoTracking()
            .Where(x => productIds.Contains(x.ProductId))
            .OrderBy(x => x.SortOrder)
            .ThenBy(x => x.Label)
            .ToListAsync(cancellationToken);
        var inputFieldsByProduct = inputFields
            .GroupBy(x => x.ProductId)
            .ToDictionary(x => x.Key, x => (IReadOnlyList<ProductInputField>)x.ToList());

        var requestedQuantityByVariant = groupedItems
            .GroupBy(x => x.ProductVariantId)
            .ToDictionary(x => x.Key, x => x.Sum(i => i.Quantity));

        var deliveryByLine = new Dictionary<(Guid VariantId, string? DeliveryDetails), IReadOnlyDictionary<string, string>>();
        foreach (var item in groupedItems)
        {
            var variant = variantById[item.ProductVariantId];
            if (!variant.IsActive || !variant.ProductIsActive ||
                !variant.CategoryIsActive || !variant.GameIsActive)
            {
                return CreateCheckoutOrderResult.Failure(
                    $"{variant.ProductName} / {variant.Name} is not available for checkout.");
            }

            if (variant.ProductKind == ProductKind.GameAccount &&
                (item.Quantity != 1 || variant.StockQuantity != 1))
                return CreateCheckoutOrderResult.Failure(
                    "Game accounts must be unique, stock-tracked listings with quantity 1.");

            if (variant.StockQuantity.HasValue &&
                requestedQuantityByVariant[variant.Id] > variant.StockQuantity.Value)
            {
                return CreateCheckoutOrderResult.Failure(
                    $"Insufficient stock for {variant.ProductName} / {variant.Name}.");
            }

            if (variant.ProductRequiresGameAccountValidation &&
                !item.GameAccountValidationId.HasValue)
            {
                return CreateCheckoutOrderResult.Failure(
                    $"{variant.ProductName} requires game account validation before checkout.");
            }

            if (!variant.ProductRequiresGameAccountValidation &&
                item.GameAccountValidationId.HasValue)
            {
                return CreateCheckoutOrderResult.Failure(
                    $"{variant.ProductName} does not accept a game account validation.");
            }

            if (variant.ProductKind == ProductKind.GameItem)
            {
                inputFieldsByProduct.TryGetValue(variant.ProductId, out var schema);
                var deliveryFields = (schema ?? []).Where(x => x.Scope == ProductInputFieldScope.OrderDelivery).ToArray();
                if (deliveryFields.Length > 0 || item.DeliveryDetails?.Count > 0)
                {
                    var result = ProductInputFieldRules.NormalizePayload(deliveryFields, ProductInputFieldScope.OrderDelivery, item.DeliveryDetails);
                    if (result.Fields is null)
                        return CreateCheckoutOrderResult.Failure(result.Error ?? "Invalid item delivery details.");
                    if (result.Fields.Count > 0 && !deliveryProtector.IsConfigured)
                        return CreateCheckoutOrderResult.Failure("Game item delivery is temporarily unavailable.");

                    var snapshot = deliveryFields
                        .Where(field => result.Fields.ContainsKey(field.Key))
                        .ToDictionary(field => field.Key, field => JsonSerializer.Serialize(new GameItemDeliveryField(field.Label, result.Fields[field.Key])));
                    if (snapshot.Count > 0)
                        deliveryByLine[(variant.Id, item.DeliveryDetailsJson)] = snapshot;
                }
            }
            else if (item.DeliveryDetails is not null)
            {
                return CreateCheckoutOrderResult.Failure($"{variant.ProductName} does not accept game item delivery details.");
            }

            if (variant.ProductFulfillmentMethod == FulfillmentMethod.MANUAL_LOGIN)
            {
                if (!manualLoginReadiness.IsReady(variant.ProductId))
                    return CreateCheckoutOrderResult.Failure(
                        "This login-based service is not approved or ready for processing.");
                inputFieldsByProduct.TryGetValue(variant.ProductId, out var schema);
                var schemaResult = ProductInputFieldRules.NormalizePayload(
                    schema ?? [],
                    ProductInputFieldScope.LoginCredential,
                    item.LoginCredentials);
                if (schemaResult.Fields is null)
                {
                    return CreateCheckoutOrderResult.Failure(
                        schemaResult.Error ?? "Login credentials do not match the product schema.");
                }

                if (manualLoginReadiness.IsSandboxTest(variant.ProductId) &&
                    !ManualLoginReadinessService.IsSyntheticInput(schemaResult.Fields))
                    return CreateCheckoutOrderResult.Failure(
                        "Sandbox manual-login accepts only the supplied synthetic QA account. Never enter real game credentials.");

                var normalized = manualLoginCredentials.Normalize(schemaResult.Fields);
                if (normalized.Error is not null)
                {
                    return CreateCheckoutOrderResult.Failure(normalized.Error);
                }
            }
            else if (item.LoginCredentials is not null)
            {
                return CreateCheckoutOrderResult.Failure(
                    $"{variant.ProductName} does not accept login credentials.");
            }
        }

        var now = DateTimeOffset.UtcNow;
        var validationIds = groupedItems
            .Where(x => x.GameAccountValidationId.HasValue)
            .Select(x => x.GameAccountValidationId!.Value)
            .ToArray();

        var validations = await db.Set<GameAccountValidation>()
            .AsNoTracking()
            .Where(x => validationIds.Contains(x.Id))
            .Select(x => new
            {
                x.Id,
                x.ProductId,
                x.OrderItemId,
                x.ExpiresAt
            })
            .ToListAsync(cancellationToken);

        if (validations.Count != validationIds.Length)
        {
            return CreateCheckoutOrderResult.Failure(
                "One or more game account validations do not exist.");
        }

        var validationById = validations.ToDictionary(x => x.Id);
        foreach (var item in groupedItems.Where(x => x.GameAccountValidationId.HasValue))
        {
            var variant = variantById[item.ProductVariantId];
            var validation = validationById[item.GameAccountValidationId!.Value];

            if (validation.ProductId != variant.ProductId)
            {
                return CreateCheckoutOrderResult.Failure(
                    "Game account validation does not match the selected product.");
            }

            if (validation.OrderItemId.HasValue || validation.ExpiresAt <= now)
            {
                return CreateCheckoutOrderResult.Failure(
                    "Game account validation expired or was already used. Please validate again.");
            }
        }

        var merchandiseItems = groupedItems
            .Where(x => variantById[x.ProductVariantId].ProductKind == ProductKind.Merchandise)
            .Select(x => new ShippingQuoteItemRequest(x.ProductVariantId, x.Quantity))
            .ToList();

        CheckoutShippingQuote? shippingQuote = null;
        if (merchandiseItems.Count > 0)
        {
            if (!customerUserId.HasValue)
                return CreateCheckoutOrderResult.Failure("A verified customer account is required for merchandise checkout.");
            if (!request.ShippingQuoteId.HasValue)
            {
                return CreateCheckoutOrderResult.Failure(
                    "A valid shipping quote is required for merchandise checkout.");
            }

            shippingQuote = await shippingService.GetCheckoutQuoteAsync(
                request.ShippingQuoteId.Value,
                customerUserId.Value,
                merchandiseItems,
                now,
                cancellationToken);

            if (shippingQuote is null)
            {
                return CreateCheckoutOrderResult.Failure(
                    "Shipping quote expired, was already used, or does not match the merchandise items.");
            }

            if (!string.Equals(shippingQuote.Currency, "IDR", StringComparison.OrdinalIgnoreCase))
            {
                return CreateCheckoutOrderResult.Failure(
                    "Shipping quote currency is not supported by this checkout.");
            }
        }
        else if (request.ShippingQuoteId.HasValue)
        {
            return CreateCheckoutOrderResult.Failure(
                "Shipping quote is only accepted when checkout contains merchandise.");
        }

        var salePrices = await db.PromotionItems
            .AsNoTracking()
            .Where(x =>
                variantIds.Contains(x.ProductVariantId) &&
                x.Promotion.IsActive &&
                x.Promotion.IsFlashSale &&
                x.Promotion.StartsAt <= now &&
                x.Promotion.EndsAt >= now)
            .GroupBy(x => x.ProductVariantId)
            .Select(x => new
            {
                ProductVariantId = x.Key,
                SalePrice = x.Min(i => i.SalePrice)
            })
            .ToDictionaryAsync(
                x => x.ProductVariantId,
                x => x.SalePrice,
                cancellationToken);

        // Product Detail / Cart can show an earlier flash-sale or SKU price.
        // Refuse an unacknowledged change before writing orders or claiming vouchers.
        // Legacy clients without ExpectedUnitPrice keep their existing contract.
        // An acknowledgment is only valid for the latest quoted unit price.
        // Acknowledging an old quote must never silently accept a subsequent
        // increase (or any other repricing) without another PRICE_CHANGED.
        if (items.Any(item => item.AcknowledgePriceChange &&
                              !item.ExpectedUnitPrice.HasValue))
        {
            return CreateCheckoutOrderResult.Failure(
                "Price-change acknowledgment requires the latest expected unit price.");
        }

        var priceChanges = items
            .Where(item => item.ExpectedUnitPrice.HasValue)
            .Select(item =>
            {
                var variant = variantById[item.ProductVariantId];
                var current = variant.Price;
                if (salePrices.TryGetValue(variant.Id, out var sale) &&
                    sale >= 0 && sale <= current)
                    current = sale;

                return new CheckoutPriceChangeResponse(
                    item.ProductVariantId,
                    item.ExpectedUnitPrice!.Value,
                    current);
            })
            .Where(change => change.ExpectedUnitPrice != change.CurrentUnitPrice)
            .Distinct()
            .ToList();

        if (priceChanges.Count > 0)
            return CreateCheckoutOrderResult.PricesChanged(priceChanges);

        decimal subtotal = 0;
        decimal discountAmount = 0;
        var orderItems = new List<OrderItem>(groupedItems.Count);
        var responseItems = new List<CheckoutOrderItemResponse>(groupedItems.Count);
        var eligibleByKind = new Dictionary<ProductKind, decimal>();
        var validationClaims = new List<(Guid ValidationId, Guid OrderItemId)>();

        foreach (var item in groupedItems)
        {
            var variant = variantById[item.ProductVariantId];
            var regularUnitPrice = variant.Price;
            var unitPrice = regularUnitPrice;

            if (salePrices.TryGetValue(variant.Id, out var salePrice) &&
                salePrice >= 0 && salePrice <= regularUnitPrice)
            {
                unitPrice = salePrice;
            }

            var regularLineTotal = regularUnitPrice * item.Quantity;
            var lineTotal = unitPrice * item.Quantity;
            subtotal += regularLineTotal;
            discountAmount += regularLineTotal - lineTotal;
            eligibleByKind[variant.ProductKind] =
                eligibleByKind.GetValueOrDefault(variant.ProductKind) + lineTotal;

            var orderItem = new OrderItem
            {
                ProductId = variant.ProductId,
                ProductVariantId = variant.Id,
                ProductName = variant.ProductName,
                ProductSlug = variant.ProductSlug,
                ProductKind = variant.ProductKind,
                FulfillmentMethod = variant.ProductFulfillmentMethod,
                FulfillmentStatus = FulfillmentStatus.Pending,
                VariantName = variant.Name,
                VariantIconUrl = variant.IconUrl,
                RankFrom = variant.RankFrom,
                RankTo = variant.RankTo,
                RankFromIconUrl = variant.RankFromIconUrl,
                RankToIconUrl = variant.RankToIconUrl,
                Sku = variant.Sku,
                ThumbnailUrl = variant.ProductThumbnailUrl,
                GameName = variant.GameName,
                UnitPrice = unitPrice,
                Quantity = item.Quantity,
                LineTotal = lineTotal,
                CreatedAt = now
            };

            if (variant.ProductFulfillmentMethod == FulfillmentMethod.MANUAL_LOGIN)
            {
                inputFieldsByProduct.TryGetValue(variant.ProductId, out var schema);
                var schemaResult = ProductInputFieldRules.NormalizePayload(
                    schema ?? [],
                    ProductInputFieldScope.LoginCredential,
                    item.LoginCredentials);
                if (schemaResult.Fields is null)
                {
                    return CreateCheckoutOrderResult.Failure(
                        schemaResult.Error ?? "Login credentials do not match the product schema.");
                }

                var normalized = manualLoginCredentials.Normalize(schemaResult.Fields);
                if (normalized.Fields is null)
                {
                    return CreateCheckoutOrderResult.Failure(
                        normalized.Error ?? "Login credentials are invalid.");
                }

                orderItem.ManualLoginCredential = manualLoginCredentials.Create(
                    orderItem.Id,
                    normalized.Fields,
                    now);
            }

            if (deliveryByLine.TryGetValue((variant.Id, item.DeliveryDetailsJson), out var deliveryDetails))
                orderItem.EncryptedGameItemDelivery = deliveryProtector.Protect(orderItem.Id, deliveryDetails);

            orderItems.Add(orderItem);

            if (item.GameAccountValidationId.HasValue)
            {
                validationClaims.Add((item.GameAccountValidationId.Value, orderItem.Id));
            }

            responseItems.Add(new CheckoutOrderItemResponse(
                variant.Id,
                variant.ProductName,
                variant.ProductSlug,
                variant.ProductKind,
                variant.ProductFulfillmentMethod,
                FulfillmentStatus.Pending,
                variant.Name,
                variant.ProductThumbnailUrl,
                variant.GameName,
                unitPrice,
                item.Quantity,
                lineTotal, variant.IconUrl, variant.RankFrom, variant.RankTo, variant.RankFromIconUrl, variant.RankToIconUrl));
        }

        var shippingAmount = shippingQuote?.Amount ?? 0m;
        var grandTotal = subtotal - discountAmount + shippingAmount;

        var order = new Order
        {
            OrderNumber = CreateOrderNumber(now),
            IdempotencyKeyHash = idempotencyKeyHash,
            IdempotencyRequestHash = idempotencyRequestHash,
            Status = OrderStatus.Pending,
            PaymentStatus = PaymentStatus.Pending,
            CustomerName = Clean(request.CustomerName),
            CustomerEmail = Clean(request.CustomerEmail),
            CustomerPhone = Clean(request.CustomerPhone),
            CustomerUserId = customerUserId,
            Subtotal = subtotal,
            DiscountAmount = discountAmount,
            ShippingAmount = shippingAmount,
            GrandTotal = grandTotal,
            Currency = "IDR",
            CreatedAt = now,
            UpdatedAt = now,
            Items = orderItems,
            Shipment = shippingQuote is null
                ? null
                : new Shipment
                {
                    Status = ShipmentStatus.Pending,
                    Provider = shippingQuote.Provider,
                    ProviderReference = shippingQuote.ProviderReference,
                    ServiceCode = shippingQuote.ServiceCode,
                    ServiceName = shippingQuote.ServiceName,
                    Cost = shippingQuote.Amount,
                    Currency = shippingQuote.Currency,
                    TotalWeightGrams = shippingQuote.TotalWeightGrams,
                    EtaMinDays = shippingQuote.EtaMinDays,
                    EtaMaxDays = shippingQuote.EtaMaxDays,
                    RecipientName = shippingQuote.RecipientName,
                    Phone = shippingQuote.Phone,
                    AddressLine1 = shippingQuote.AddressLine1,
                    AddressLine2 = shippingQuote.AddressLine2,
                    District = shippingQuote.District,
                    City = shippingQuote.City,
                    Province = shippingQuote.Province,
                    PostalCode = shippingQuote.PostalCode,
                    CreatedAt = now,
                    UpdatedAt = now
                }
        };

        await using var transaction = await db.Database.BeginTransactionAsync(cancellationToken);

        // Cart checkout transfers the verified cart into the durable order.
        // This is atomic with the order and inventory reservation; direct purchases
        // omit CartRevision and must never modify the customer's cart.
        if (request.CartRevision is not null)
        {
            var owner = customerUserId!.Value;
            await db.Database.ExecuteSqlInterpolatedAsync(
                $"SELECT pg_advisory_xact_lock(hashtext({owner.ToString()}))", cancellationToken);
            // Row locks also serialize legacy DELETE endpoints that do not take the cart lock.
            var cart = await db.CustomerCartItems.FromSqlInterpolated(
                $"SELECT * FROM customer_cart_items WHERE \"CustomerUserId\" = {owner} FOR UPDATE")
                .ToListAsync(cancellationToken);
            var revision = CustomerStorefrontController.ComputeCartRevision(cart.Select(x => (
                x.Id, x.ProductVariantId, x.GameAccountValidationId, x.Quantity, x.UpdatedAt)));
            if (!string.Equals(request.CartRevision, revision, StringComparison.Ordinal) ||
                items.Count != cart.Count || items.Any(x => !x.CartLineId.HasValue) ||
                items.Select(x => x.CartLineId).Distinct().Count() != items.Count)
                return CreateCheckoutOrderResult.CartConflict();
            var byId = cart.ToDictionary(x => x.Id);
            foreach (var line in items)
            {
                if (!byId.TryGetValue(line.CartLineId!.Value, out var stored) ||
                    stored.ProductVariantId != line.ProductVariantId || stored.Quantity != line.Quantity)
                    return CreateCheckoutOrderResult.CartConflict();
                if (stored.GameAccountValidationId != line.GameAccountValidationId)
                {
                    // Reissued validation for the same account is permitted; never
                    // remove a line for a different destination.
                    var prior = stored.GameAccountValidationId;
                    var next = line.GameAccountValidationId;
                    if (!prior.HasValue || !next.HasValue)
                        return CreateCheckoutOrderResult.CartConflict();
                    var targets = await db.Set<GameAccountValidation>().AsNoTracking()
                        .Where(x => x.Id == prior.Value || x.Id == next.Value)
                        .Select(x => new { x.Id, x.ProductId, x.InputFingerprint })
                        .ToListAsync(cancellationToken);
                    if (targets.Count != 2 || targets[0].ProductId != targets[1].ProductId ||
                        string.IsNullOrWhiteSpace(targets[0].InputFingerprint) ||
                        targets[0].InputFingerprint != targets[1].InputFingerprint)
                        return CreateCheckoutOrderResult.CartConflict();
                }
            }
            db.CustomerCartItems.RemoveRange(cart);
        }

        db.Orders.Add(order);

        if (!string.IsNullOrWhiteSpace(request.VoucherCode))
        {
            var customerKey = DiscountVoucherService.CustomerKey(
                order.CustomerEmail, order.CustomerPhone);
            var evaluation = await discountVouchers.ClaimAsync(
                request.VoucherCode, customerKey, subtotal - discountAmount,
                eligibleByKind, order, now, cancellationToken);
            if (!evaluation.IsSuccess)
            {
                await transaction.RollbackAsync(cancellationToken);
                return CreateCheckoutOrderResult.Failure(
                    evaluation.Error ?? "Voucher cannot be applied.");
            }
            if (grandTotal - evaluation.Amount <= 0)
            {
                await transaction.RollbackAsync(cancellationToken);
                return CreateCheckoutOrderResult.Failure(
                    "Voucher would make the payment total zero. This checkout requires a positive amount.");
            }
            discountAmount += evaluation.Amount;
            grandTotal -= evaluation.Amount;
            order.DiscountAmount = discountAmount;
            order.GrandTotal = grandTotal;
        }

        await db.SaveChangesAsync(cancellationToken);

        if (shippingQuote is not null)
        {
            var claimed = await shippingService.ClaimQuoteAsync(
                shippingQuote.Id,
                order.Id,
                customerUserId!.Value,
                now,
                cancellationToken);

            if (!claimed)
            {
                await transaction.RollbackAsync(cancellationToken);
                return CreateCheckoutOrderResult.Failure(
                    "Shipping quote expired or was already used. Please request a new quote.");
            }
        }

        foreach (var claim in validationClaims)
        {
            var affected = await db.Set<GameAccountValidation>()
                .Where(x =>
                    x.Id == claim.ValidationId &&
                    x.OrderItemId == null &&
                    x.ExpiresAt > now)
                .ExecuteUpdateAsync(setters => setters
                    .SetProperty(x => x.OrderItemId, claim.OrderItemId)
                    .SetProperty(x => x.ConsumedAt, now),
                    cancellationToken);

            if (affected != 1)
            {
                await transaction.RollbackAsync(cancellationToken);
                return CreateCheckoutOrderResult.Failure(
                    "Game account validation expired or was already used. Please validate again.");
            }
        }

        await transaction.CommitAsync(cancellationToken);

        return CreateCheckoutOrderResult.Success(
            new CreateCheckoutOrderResponse(
                order.Id,
                order.OrderNumber,
                order.Status,
                order.PaymentStatus,
                order.Subtotal,
                order.DiscountAmount,
                order.ShippingAmount,
                order.GrandTotal,
                order.Currency,
                responseItems,
                order.CreatedAt)
            {
                VoucherCode = order.VoucherCode,
                VoucherDiscountAmount = order.VoucherDiscountAmount
            });
    }

    private static string CreateOrderNumber(DateTimeOffset now)
    {
        var suffix = Guid.NewGuid().ToString("N")[..8].ToUpperInvariant();
        return $"ZTR-{now:yyyyMMdd}-{suffix}";
    }

    private static string? CanonicalizeCredentials(
        IReadOnlyDictionary<string, string>? fields)
    {
        if (fields is null)
        {
            return null;
        }

        return JsonSerializer.Serialize(
            fields
                .OrderBy(x => x.Key, StringComparer.Ordinal)
                .ToDictionary(x => x.Key, x => x.Value, StringComparer.Ordinal));
    }

    private static string? Clean(string? value) =>
        string.IsNullOrWhiteSpace(value) ? null : value.Trim();
}
