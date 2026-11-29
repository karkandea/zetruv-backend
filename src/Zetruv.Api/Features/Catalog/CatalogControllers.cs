using System.Text.Json;
using System.ComponentModel.DataAnnotations;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using Zetruv.Api.Features.Auth;
using Zetruv.Api.Features.Orders;
using Zetruv.Api.Persistence;

namespace Zetruv.Api.Features.Catalog;

[ApiController]
[Route("api/v1/catalog")]
public sealed class CatalogController(CatalogService catalogService) : ControllerBase
{
    [HttpGet("categories")]
    public async Task<ActionResult<IReadOnlyList<CategoryResponse>>> GetCategories(
        CancellationToken cancellationToken) =>
        Ok(await catalogService.GetActiveCategoriesAsync(cancellationToken: cancellationToken));

    [HttpGet("games")]
    public async Task<ActionResult<IReadOnlyList<GameResponse>>> GetGames(
        [FromQuery] bool popularOnly,
        [FromQuery] int limit = 100,
        [FromQuery] ProductKind? kind = null,
        CancellationToken cancellationToken = default) =>
        Ok(await catalogService.GetGamesAsync(popularOnly, limit, cancellationToken, kind));

    [HttpGet("products")]
    public async Task<ActionResult<ProductPageResponse>> GetProducts(
        [FromQuery] string? category,
        [FromQuery] string? game,
        [FromQuery] ProductKind? kind,
        [FromQuery] string? q,
        [FromQuery] int page = 1,
        [FromQuery] int pageSize = 20,
        CancellationToken cancellationToken = default) =>
        Ok(await catalogService.GetProductsAsync(
            category,
            game,
            kind,
            q,
            page,
            pageSize,
            cancellationToken));

    [HttpGet("products/{slug}")]
    public async Task<ActionResult<ProductDetailResponse>> GetProduct(
        string slug,
        CancellationToken cancellationToken)
    {
        var product = await catalogService.GetProductBySlugAsync(slug, cancellationToken);
        return product is null ? NotFound() : Ok(product);
    }

    [HttpGet("flash-sale")]
    public async Task<ActionResult<FlashSaleResponse>> GetFlashSale(
        [FromQuery] int limit = 10,
        CancellationToken cancellationToken = default)
    {
        var flashSale = await catalogService.GetActiveFlashSaleAsync(limit, cancellationToken);
        return flashSale is null ? NoContent() : Ok(flashSale);
    }

    [HttpGet("products/{slug}/reviews")]
    public async Task<ActionResult<PublicProductReviewPage>> GetProductReviews(
        string slug,
        [FromQuery, Range(0, int.MaxValue)] int offset = 0,
        [FromQuery, Range(1, 30)] int limit = 6,
        CancellationToken ct = default)
    {
        var reviews = await catalogService.GetProductReviewsAsync(slug, offset, limit, ct);
        return reviews is null ? NotFound() : Ok(reviews);
    }
}

[ApiController]
[Authorize(Policy = AuthPolicies.CmsAdmin)]
[Route("api/v1/cms/catalog")]
public sealed class CmsCatalogController(ZetruvDbContext db, CatalogService catalogService, ProductReadinessService readiness) : ControllerBase
{
    // Snapshot for administrative confirmation only; no order mutation or customer PII.
    [HttpGet("{kind}/{id:guid}/deactivation-impact")]
    public async Task<IActionResult> DeactivationImpact(string kind, Guid id, CancellationToken ct)
    {
        var products = db.Products.AsNoTracking();
        var variants = db.ProductVariants.AsNoTracking();
        switch (kind)
        {
            case "categories":
                if (!await db.CatalogCategories.AnyAsync(x => x.Id == id, ct)) return NotFound();
                products = products.Where(x => x.CategoryId == id);
                break;
            case "games":
                if (!await db.Games.AnyAsync(x => x.Id == id, ct)) return NotFound();
                products = products.Where(x => x.GameId == id);
                break;
            case "products":
                if (!await products.AnyAsync(x => x.Id == id, ct)) return NotFound();
                products = products.Where(x => x.Id == id);
                break;
            case "variants":
                var productId = await variants.Where(x => x.Id == id).Select(x => (Guid?)x.ProductId).SingleOrDefaultAsync(ct);
                if (productId is null) return NotFound();
                products = products.Where(x => x.Id == productId.Value);
                variants = variants.Where(x => x.Id == id);
                break;
            default: return NotFound();
        }
        var productIds = products.Select(x => x.Id);
        variants = variants.Where(x => productIds.Contains(x.ProductId));
        var variantIds = variants.Select(x => x.Id);
        var items = db.OrderItems.AsNoTracking().Where(x =>
            (x.Order.Status == OrderStatus.Pending || x.Order.Status == OrderStatus.Processing) &&
            (x.Order.PaymentStatus == PaymentStatus.Pending || x.Order.PaymentStatus == PaymentStatus.Paid));
        items = kind == "variants"
            ? items.Where(x => x.ProductVariantId.HasValue && variantIds.Contains(x.ProductVariantId.Value))
            : items.Where(x => (x.ProductId.HasValue && productIds.Contains(x.ProductId.Value)) ||
                               (x.ProductVariantId.HasValue && variantIds.Contains(x.ProductVariantId.Value)));
        return Ok(new {
            productCount = await products.CountAsync(ct),
            activeProductCount = await products.CountAsync(x => x.IsActive, ct),
            activeVariantCount = await variants.CountAsync(x => x.IsActive, ct),
            openOrderCount = await items.Select(x => x.OrderId).Distinct().CountAsync(ct),
            paidOpenOrderCount = await items.Where(x => x.Order.PaymentStatus == PaymentStatus.Paid).Select(x => x.OrderId).Distinct().CountAsync(ct),
            checkedAt = DateTimeOffset.UtcNow
        });
    }

    [HttpGet("categories")]
    public async Task<IActionResult> GetCategories(CancellationToken cancellationToken) =>
        Ok(await db.CatalogCategories
            .AsNoTracking()
            .OrderBy(x => x.SortOrder)
            .ThenBy(x => x.Name)
            .Select(x => new
            {
                x.Id,
                x.Key,
                x.Name,
                x.Slug,
                x.Description,
                x.IconUrl,
                x.Kind,
                x.IsActive,
                x.SortOrder,
                x.CreatedAt,
                x.UpdatedAt
            })
            .ToListAsync(cancellationToken));

    [HttpPost("categories")]
    public async Task<IActionResult> CreateCategory(
        UpsertCategoryRequest request,
        CancellationToken cancellationToken)
    {
        var key = CatalogText.NormalizeKey(request.Key);
        var slug = CatalogText.NormalizeSlug(request.Slug);

        if (await db.CatalogCategories.AnyAsync(
                x => x.Key == key || x.Slug == slug,
                cancellationToken))
        {
            return Conflict(new { message = "Category key or slug already exists." });
        }

        var category = new CatalogCategory();
        ApplyCategory(category, request, key, slug);
        db.CatalogCategories.Add(category);
        await db.SaveChangesAsync(cancellationToken);
        return CreatedAtAction(nameof(GetCategories), new { id = category.Id }, category.Id);
    }

    [HttpPut("categories/{id:guid}")]
    public async Task<IActionResult> UpdateCategory(
        Guid id,
        UpsertCategoryRequest request,
        CancellationToken cancellationToken)
    {
        var category = await db.CatalogCategories.FindAsync([id], cancellationToken);
        if (category is null)
        {
            return NotFound();
        }

        var key = CatalogText.NormalizeKey(request.Key);
        var slug = CatalogText.NormalizeSlug(request.Slug);
        if (await db.CatalogCategories.AnyAsync(
                x => x.Id != id && (x.Key == key || x.Slug == slug),
                cancellationToken))
        {
            return Conflict(new { message = "Category key or slug already exists." });
        }

        var hasProductsWithDifferentKind = category.Kind != request.Kind &&
            await db.Products.AnyAsync(x => x.CategoryId == id, cancellationToken);
        if (hasProductsWithDifferentKind)
        {
            return Conflict(new { message = "Category kind cannot change after products exist." });
        }

        ApplyCategory(category, request, key, slug);
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpDelete("categories/{id:guid}")]
    public async Task<IActionResult> DisableCategory(Guid id, CancellationToken cancellationToken)
    {
        var category = await db.CatalogCategories.FindAsync([id], cancellationToken);
        if (category is null)
        {
            return NotFound();
        }

        category.IsActive = false;
        category.UpdatedAt = DateTimeOffset.UtcNow;
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpGet("games")]
    public async Task<IActionResult> GetGames(CancellationToken cancellationToken)
    {
        var games = await db.Games.AsNoTracking().OrderByDescending(x => x.IsPopular)
            .ThenBy(x => x.SortOrder).ThenBy(x => x.Name).ToListAsync(cancellationToken);
        var services = await catalogService.GetGameServicesAsync(ct: cancellationToken);
        return Ok(games.Select(g => new { g.Id, g.Name, g.Slug, g.Publisher, g.ImageUrl,
            g.IsActive, g.IsPopular, g.SortOrder, g.CreatedAt, g.UpdatedAt,
            AvailableCategories = services.GetValueOrDefault(g.Id) ?? [] }));
    }

    [HttpPost("games")]
    public async Task<IActionResult> CreateGame(
        UpsertGameRequest request,
        CancellationToken cancellationToken)
    {
        var slug = CatalogText.NormalizeSlug(request.Slug);
        if (await db.Games.AnyAsync(x => x.Slug == slug, cancellationToken))
        {
            return Conflict(new { message = "Game slug already exists." });
        }

        var game = new Game();
        ApplyGame(game, request, slug);
        db.Games.Add(game);
        await db.SaveChangesAsync(cancellationToken);
        return Created($"/api/v1/cms/catalog/games/{game.Id}", game.Id);
    }

    [HttpPut("games/{id:guid}")]
    public async Task<IActionResult> UpdateGame(
        Guid id,
        UpsertGameRequest request,
        CancellationToken cancellationToken)
    {
        var game = await db.Games.FindAsync([id], cancellationToken);
        if (game is null)
        {
            return NotFound();
        }

        var slug = CatalogText.NormalizeSlug(request.Slug);
        if (await db.Games.AnyAsync(x => x.Id != id && x.Slug == slug, cancellationToken))
        {
            return Conflict(new { message = "Game slug already exists." });
        }

        ApplyGame(game, request, slug);
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpDelete("games/{id:guid}")]
    public async Task<IActionResult> DisableGame(Guid id, CancellationToken cancellationToken)
    {
        var game = await db.Games.FindAsync([id], cancellationToken);
        if (game is null)
        {
            return NotFound();
        }

        game.IsActive = false;
        game.UpdatedAt = DateTimeOffset.UtcNow;
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpGet("products")]
    public async Task<IActionResult> GetProducts(CancellationToken cancellationToken) =>
        Ok(await db.Products
            .AsNoTracking()
            .OrderByDescending(x => x.IsFeatured)
            .ThenBy(x => x.SortOrder)
            .ThenBy(x => x.Name)
            .Select(x => new
            {
                x.Id,
                x.Name,
                x.Slug,
                x.Kind,
                x.FulfillmentMethod,
                x.ThumbnailUrl,
                x.ShortDescription,
                x.Description,
                x.HeroDesktopUrl,
                x.HeroMobileUrl,
                x.CategoryId,
                CategoryName = x.Category.Name,
                x.GameId,
                GameName = x.Game == null ? null : x.Game.Name,
                x.RequiresGameAccountValidation,
                x.IsActive,
                x.IsFeatured,
                x.SortOrder,
                ActiveVariantCount = x.Variants.Count(v => v.IsActive),
                MinPrice = x.Variants.Where(v => v.IsActive).Select(v => (decimal?)v.Price).Min(),
                MaxPrice = x.Variants.Where(v => v.IsActive).Select(v => (decimal?)v.Price).Max()
            })
            .ToListAsync(cancellationToken));

    [HttpGet("products/{id:guid}")]
    public async Task<ActionResult<CmsProductDetailResponse>> GetProduct(
        Guid id,
        CancellationToken cancellationToken)
    {
        var product = await db.Products
            .AsNoTracking()
            .AsSplitQuery()
            .Include(x => x.Variants)
            .Include(x => x.Images)
            .Include(x => x.InputFields)
            .SingleOrDefaultAsync(x => x.Id == id, cancellationToken);

        if (product is null)
        {
            return NotFound();
        }

        return Ok(new CmsProductDetailResponse(
            product.Id,
            product.CategoryId,
            product.GameId,
            product.Name,
            product.Slug,
            product.ShortDescription,
            product.Description,
            product.ThumbnailUrl,
            product.Kind,
            product.FulfillmentMethod,
            product.RequiresGameAccountValidation,
            product.IsActive,
            product.IsFeatured,
            product.SortOrder,
            product.CreatedAt,
            product.UpdatedAt,
            product.Variants
                .OrderBy(x => x.SortOrder)
                .ThenBy(x => x.Name)
                .Select(x => new CmsProductVariantResponse(
                    x.Id, x.Name, x.Sku, x.Price, x.CompareAtPrice, x.StockQuantity,
                    x.WeightGrams, x.IsActive, x.SortOrder, x.CreatedAt, x.UpdatedAt,
                    x.GroupName, x.IconUrl, x.RankFrom, x.RankTo, x.RankFromIconUrl, x.RankToIconUrl))
                .ToList(),
            product.Images
                .OrderBy(x => x.SortOrder)
                .Select(x => new ProductImageResponse(x.Id, x.Url, x.AltText, x.SortOrder))
                .ToList(),
            product.InputFields
                .OrderBy(x => x.SortOrder)
                .ThenBy(x => x.Label)
                .Select(ProductInputFieldRules.ToResponse)
                .ToList(), product.HeroDesktopUrl, product.HeroMobileUrl));
    }

    [HttpGet("products/{id:guid}/readiness")]
    public async Task<IActionResult> GetReadiness(Guid id, CancellationToken ct)
    {
        var product = await readiness.LoadAsync(id, ct);
        return product is null ? NotFound() : Ok(await readiness.EvaluateAsync(product, ct));
    }

    [HttpPost("products")]
    public async Task<IActionResult> CreateProduct(
        UpsertProductRequest request,
        CancellationToken cancellationToken)
    {
        var validation = await ValidateProductRequest(request, null, cancellationToken);
        if (validation is not null)
        {
            return validation;
        }

        if (request.IsActive)
            return Conflict(new { message = "Buat produk sebagai draft nonaktif terlebih dahulu, lalu lengkapi checklist penayangan.", code = "PRODUCT_DRAFT_REQUIRED" });

        var product = new Product();
        ApplyProduct(product, request, CatalogText.NormalizeSlug(request.Slug));
        db.Products.Add(product);
        await db.SaveChangesAsync(cancellationToken);
        return Created($"/api/v1/cms/catalog/products/{product.Id}", product.Id);
    }

    [HttpPut("products/{id:guid}")]
    public async Task<IActionResult> UpdateProduct(
        Guid id,
        UpsertProductRequest request,
        CancellationToken cancellationToken)
    {
        var product = await db.Products.FindAsync([id], cancellationToken);
        if (product is null)
        {
            return NotFound();
        }

        var validation = await ValidateProductRequest(request, id, cancellationToken);
        if (validation is not null)
        {
            return validation;
        }

        if (!product.IsActive && request.IsActive)
        {
            var candidate = await readiness.LoadAsync(id, cancellationToken);
            if (candidate is null) return NotFound();
            // Publication uses saved configuration; do not combine catalog edits with activation.
            if (candidate.CategoryId != request.CategoryId || candidate.GameId != request.GameId ||
                candidate.Kind != request.Kind || candidate.FulfillmentMethod != request.FulfillmentMethod ||
                candidate.Name != request.Name.Trim() ||
                (candidate.ShortDescription ?? "").Trim() != (request.ShortDescription ?? "").Trim() ||
                (candidate.Description ?? "").Trim() != (request.Description ?? "").Trim())
                return Conflict(new { message = "Simpan perubahan informasi produk sebelum mengaktifkan penayangan.", code = "PRODUCT_SAVE_FIRST" });
            var result = await readiness.EvaluateAsync(candidate, cancellationToken);
            if (!result.CanPublish)
                return Conflict(new { message = "Produk belum siap ditayangkan. Lengkapi checklist penayangan.", code = "PRODUCT_NOT_READY", checks = result.Checks });
        }

        ApplyProduct(product, request, CatalogText.NormalizeSlug(request.Slug));
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpDelete("products/{id:guid}")]
    public async Task<IActionResult> DisableProduct(Guid id, CancellationToken cancellationToken)
    {
        var product = await db.Products.FindAsync([id], cancellationToken);
        if (product is null)
        {
            return NotFound();
        }

        product.IsActive = false;
        product.UpdatedAt = DateTimeOffset.UtcNow;
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpPost("products/{productId:guid}/variants")]
    public async Task<IActionResult> CreateVariant(
        Guid productId,
        UpsertVariantRequest request,
        CancellationToken cancellationToken)
    {
        var kind = await db.Products.Where(x => x.Id == productId)
            .Select(x => (ProductKind?)x.Kind).SingleOrDefaultAsync(cancellationToken);
        if (kind is null) return NotFound();
        if (kind == ProductKind.GameAccount && request.StockQuantity != 1)
            return BadRequest(new { message = "A unique game account listing must have stock quantity exactly 1." });
        if (kind == ProductKind.GameVoucher && request.StockQuantity is not null and not 0)
            return BadRequest(new { message = "Game Voucher stock is managed by encrypted voucher-code inventory. Create the variant with stock 0." });

        var sku = CatalogText.NormalizeSku(request.Sku);
        if (await db.ProductVariants.AnyAsync(x => x.Sku == sku, cancellationToken))
        {
            return Conflict(new { message = "SKU already exists." });
        }

        var validation = ValidateVariant(request, kind.Value);
        if (validation is not null)
        {
            return validation;
        }

        var variant = new ProductVariant { ProductId = productId };
        ApplyVariant(variant, request, sku);
        if (kind == ProductKind.GameVoucher)
        {
            variant.StockQuantity = 0;
        }
        db.ProductVariants.Add(variant);
        await db.SaveChangesAsync(cancellationToken);
        return Created($"/api/v1/cms/catalog/products/{productId}/variants/{variant.Id}", variant.Id);
    }

    [HttpPut("products/{productId:guid}/variants/{variantId:guid}")]
    public async Task<IActionResult> UpdateVariant(
        Guid productId,
        Guid variantId,
        UpsertVariantRequest request,
        CancellationToken cancellationToken)
    {
        var variant = await db.ProductVariants
            .Include(x => x.Product)
            .SingleOrDefaultAsync(
                x => x.Id == variantId && x.ProductId == productId,
                cancellationToken);
        if (variant is null)
        {
            return NotFound();
        }
        if (variant.Product.Kind == ProductKind.GameAccount &&
            request.StockQuantity != 1)
            return BadRequest(new { message = "A unique game account listing must have stock quantity exactly 1." });
        if (variant.Product.Kind == ProductKind.GameVoucher &&
            request.StockQuantity is not null and not 0)
            return BadRequest(new { message = "Game Voucher stock is managed by encrypted voucher-code inventory and cannot be edited directly. Send 0 or omit stock." });

        var sku = CatalogText.NormalizeSku(request.Sku);
        if (await db.ProductVariants.AnyAsync(
                x => x.Id != variantId && x.Sku == sku,
                cancellationToken))
        {
            return Conflict(new { message = "SKU already exists." });
        }

        var validation = ValidateVariant(request, variant.Product.Kind);
        if (validation is not null)
        {
            return validation;
        }

        ApplyVariant(
            variant,
            request,
            sku,
            preserveStock: variant.Product.Kind == ProductKind.GameVoucher);
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpDelete("products/{productId:guid}/variants/{variantId:guid}")]
    public async Task<IActionResult> DisableVariant(
        Guid productId,
        Guid variantId,
        CancellationToken cancellationToken)
    {
        var variant = await db.ProductVariants.SingleOrDefaultAsync(
            x => x.Id == variantId && x.ProductId == productId,
            cancellationToken);
        if (variant is null)
        {
            return NotFound();
        }

        variant.IsActive = false;
        variant.UpdatedAt = DateTimeOffset.UtcNow;
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpPost("products/{productId:guid}/images")]
    public async Task<IActionResult> CreateImage(
        Guid productId,
        UpsertImageRequest request,
        CancellationToken cancellationToken)
    {
        if (!await db.Products.AnyAsync(x => x.Id == productId, cancellationToken))
        {
            return NotFound();
        }

        var image = new ProductImage
        {
            ProductId = productId,
            Url = request.Url.Trim(),
            AltText = request.AltText?.Trim(),
            SortOrder = request.SortOrder
        };
        db.ProductImages.Add(image);
        await db.SaveChangesAsync(cancellationToken);
        return Created($"/api/v1/cms/catalog/products/{productId}/images/{image.Id}", image.Id);
    }

    [HttpPut("products/{productId:guid}/images/{imageId:guid}")]
    public async Task<IActionResult> UpdateImage(
        Guid productId,
        Guid imageId,
        UpsertImageRequest request,
        CancellationToken cancellationToken)
    {
        var image = await db.ProductImages.SingleOrDefaultAsync(
            x => x.Id == imageId && x.ProductId == productId,
            cancellationToken);
        if (image is null)
        {
            return NotFound();
        }

        image.Url = request.Url.Trim();
        image.AltText = request.AltText?.Trim();
        image.SortOrder = request.SortOrder;
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpDelete("products/{productId:guid}/images/{imageId:guid}")]
    public async Task<IActionResult> DeleteImage(
        Guid productId,
        Guid imageId,
        CancellationToken cancellationToken)
    {
        var image = await db.ProductImages.SingleOrDefaultAsync(
            x => x.Id == imageId && x.ProductId == productId,
            cancellationToken);
        if (image is null)
        {
            return NotFound();
        }

        db.ProductImages.Remove(image);
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpPost("products/{productId:guid}/input-fields")]
    public async Task<IActionResult> CreateInputField(
        Guid productId,
        UpsertProductInputFieldRequest request,
        CancellationToken cancellationToken)
    {
        var product = await db.Products
            .AsNoTracking()
            .SingleOrDefaultAsync(x => x.Id == productId, cancellationToken);
        if (product is null)
        {
            return NotFound();
        }

        var validation = ProductInputFieldRules.ValidateDefinition(product.Kind, product.FulfillmentMethod, request);
        if (validation is not null)
        {
            return BadRequest(new { message = validation });
        }

        var key = ProductInputFieldRules.NormalizeKey(request.Key);
        if (await db.ProductInputFields.AnyAsync(
                x => x.ProductId == productId && x.Key == key,
                cancellationToken))
        {
            return Conflict(new { message = "Input field key already exists for this product." });
        }

        var field = new ProductInputField { ProductId = productId };
        ApplyInputField(field, request, key);
        db.ProductInputFields.Add(field);
        await db.SaveChangesAsync(cancellationToken);
        return Created(
            $"/api/v1/cms/catalog/products/{productId}/input-fields/{field.Id}",
            ProductInputFieldRules.ToResponse(field));
    }

    [HttpPut("products/{productId:guid}/input-fields/{fieldId:guid}")]
    public async Task<IActionResult> UpdateInputField(
        Guid productId,
        Guid fieldId,
        UpsertProductInputFieldRequest request,
        CancellationToken cancellationToken)
    {
        var product = await db.Products
            .AsNoTracking()
            .SingleOrDefaultAsync(x => x.Id == productId, cancellationToken);
        if (product is null)
        {
            return NotFound();
        }

        var field = await db.ProductInputFields.SingleOrDefaultAsync(
            x => x.Id == fieldId && x.ProductId == productId,
            cancellationToken);
        if (field is null)
        {
            return NotFound();
        }

        var validation = ProductInputFieldRules.ValidateDefinition(product.Kind, product.FulfillmentMethod, request);
        if (validation is not null)
        {
            return BadRequest(new { message = validation });
        }

        var key = ProductInputFieldRules.NormalizeKey(request.Key);
        if (await db.ProductInputFields.AnyAsync(
                x => x.ProductId == productId && x.Id != fieldId && x.Key == key,
                cancellationToken))
        {
            return Conflict(new { message = "Input field key already exists for this product." });
        }

        ApplyInputField(field, request, key);
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    [HttpDelete("products/{productId:guid}/input-fields/{fieldId:guid}")]
    public async Task<IActionResult> DeleteInputField(
        Guid productId,
        Guid fieldId,
        CancellationToken cancellationToken)
    {
        var field = await db.ProductInputFields.SingleOrDefaultAsync(
            x => x.Id == fieldId && x.ProductId == productId,
            cancellationToken);
        if (field is null)
        {
            return NotFound();
        }

        db.ProductInputFields.Remove(field);
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    private static void ApplyInputField(
        ProductInputField field,
        UpsertProductInputFieldRequest request,
        string key)
    {
        var options = ProductInputFieldRules.CleanOptions(request.Options);
        field.Key = key;
        field.Label = request.Label.Trim();
        field.Scope = request.Scope;
        field.Type = request.Type;
        field.Placeholder = string.IsNullOrWhiteSpace(request.Placeholder) ? null : request.Placeholder.Trim();
        field.HelpText = string.IsNullOrWhiteSpace(request.HelpText) ? null : request.HelpText.Trim();
        field.IsRequired = request.IsRequired;
        field.IsSensitive = request.IsSensitive;
        field.MaxLength = request.MaxLength;
        field.OptionsJson = options.Count == 0 ? null : JsonSerializer.Serialize(options);
        field.SortOrder = request.SortOrder;
        field.UpdatedAt = DateTimeOffset.UtcNow;
    }

    private async Task<IActionResult?> ValidateProductRequest(
        UpsertProductRequest request,
        Guid? currentProductId,
        CancellationToken cancellationToken)
    {
        {
            // Legacy products can still be edited on unrelated tabs without forcing a data migration.
            var previous = currentProductId.HasValue
                ? await db.Products.AsNoTracking().SingleOrDefaultAsync(x => x.Id == currentProductId.Value, cancellationToken)
                : null;
            var informationChanged = previous is null || previous.Kind != request.Kind ||
                previous.Name.Trim() != request.Name.Trim() || previous.CategoryId != request.CategoryId ||
                previous.GameId != request.GameId || (previous.ShortDescription ?? "").Trim() != (request.ShortDescription ?? "").Trim() ||
                (previous.Description ?? "").Trim() != (request.Description ?? "").Trim();
            if (informationChanged)
            {
                if (request.Name.Trim().Length is < 2 or > 80 || !System.Text.RegularExpressions.Regex.IsMatch(request.Name, "[a-zA-Z0-9]"))
                    return BadRequest(new { message = "Nama produk harus 2–80 karakter dan mengandung huruf atau angka Latin." });
                if ((request.Kind is ProductKind.TopUpLogin or ProductKind.GameAccount or ProductKind.GameItem) && (!request.GameId.HasValue || request.GameId == Guid.Empty))
                    return BadRequest(new { message = "Pilih game terkait." });
                if (request.Kind == ProductKind.TopUpLogin && (request.ShortDescription ?? "").Trim().Length < 10)
                    return BadRequest(new { message = "Deskripsi singkat minimal 10 karakter." });
                if ((request.ShortDescription ?? "").Trim().Length > 160)
                    return BadRequest(new { message = "Deskripsi singkat maksimal 160 karakter." });
                if ((request.Description ?? "").Trim().Length > 2000)
                    return BadRequest(new { message = "Detail produk maksimal 2.000 karakter." });
            }
        }
        var slug = CatalogText.NormalizeSlug(request.Slug);
        if (await db.Products.AnyAsync(
                x => x.Id != currentProductId && x.Slug == slug,
                cancellationToken))
        {
            return Conflict(new { message = "Product slug already exists." });
        }

        var category = await db.CatalogCategories
            .AsNoTracking()
            .SingleOrDefaultAsync(x => x.Id == request.CategoryId, cancellationToken);
        if (category is null)
        {
            return BadRequest(new { message = "Category does not exist." });
        }

        if (category.Kind != request.Kind)
        {
            return BadRequest(new { message = "Product kind must match its category kind." });
        }

        if (currentProductId.HasValue &&
            await db.Products.AnyAsync(x => x.Id == currentProductId.Value && x.Kind != request.Kind, cancellationToken) &&
            await db.ProductVariants.AnyAsync(x => x.ProductId == currentProductId.Value, cancellationToken))
            return Conflict(new { message = "Jenis produk tidak bisa diubah karena sudah memiliki varian atau riwayat penjualan. Buat produk baru untuk jenis berbeda." });

        if (!IsFulfillmentMethodAllowed(request.Kind, request.FulfillmentMethod))
        {
            return BadRequest(new
            {
                message = $"Fulfillment method {request.FulfillmentMethod} is not valid for product kind {request.Kind}."
            });
        }

        var shouldRequireGameAccountValidation =
            request.FulfillmentMethod == FulfillmentMethod.AUTO_ID;

        if (request.RequiresGameAccountValidation != shouldRequireGameAccountValidation)
        {
            return BadRequest(new
            {
                message = shouldRequireGameAccountValidation
                    ? "AUTO_ID products must require game account validation."
                    : "Only AUTO_ID products may require game account validation."
            });
        }

        if ((request.Kind is ProductKind.GameAccount or ProductKind.GameItem) && !request.GameId.HasValue)
            return BadRequest(new { message = "Please select a game for the listing." });

        if (request.Kind == ProductKind.GameAccount && currentProductId.HasValue &&
            await db.Products.AnyAsync(x => x.Id == currentProductId.Value &&
                x.GameId != request.GameId, cancellationToken) &&
            await db.GameAccountDetails.AnyAsync(x => x.ProductId == currentProductId.Value,
                cancellationToken))
            return Conflict(new { message = "Cannot change a game after account attributes have been saved. Create a new listing." });

        if (currentProductId.HasValue &&
            request.Kind != ProductKind.GameVoucher &&
            await db.GameVoucherCodes.AnyAsync(
                x => x.ProductVariant.ProductId == currentProductId.Value,
                cancellationToken))
            return Conflict(new { message = "Cannot change a Game Voucher product kind after voucher-code inventory has been imported." });

        if (request.GameId.HasValue &&
            !await db.Games.AnyAsync(x => x.Id == request.GameId.Value, cancellationToken))
        {
            return BadRequest(new { message = "Game does not exist." });
        }

        return null;
    }

    private static bool IsFulfillmentMethodAllowed(
        ProductKind kind,
        FulfillmentMethod fulfillmentMethod) =>
        kind switch
        {
            ProductKind.TopUpGame => fulfillmentMethod == FulfillmentMethod.AUTO_ID,
            ProductKind.TopUpLogin => fulfillmentMethod == FulfillmentMethod.MANUAL_LOGIN,
            _ => fulfillmentMethod == FulfillmentMethod.MANUAL
        };

    private IActionResult? ValidateVariant(UpsertVariantRequest request, ProductKind kind)
    {
        {
            if (request.Name.Trim().Length is < 2 or > 60)
                return BadRequest(new { message = "Nama varian harus 2–60 karakter." });
            if (!System.Text.RegularExpressions.Regex.IsMatch(request.Sku.Trim(), "^[A-Za-z0-9][A-Za-z0-9_-]{1,99}$"))
                return BadRequest(new { message = "SKU harus 2–100 karakter: huruf, angka, tanda hubung, atau underscore." });
            if ((kind == ProductKind.TopUpLogin ? request.Price <= 0 : request.Price < 0) || request.Price != decimal.Truncate(request.Price) || request.Price > 9007199254740991m)
                return BadRequest(new { message = kind == ProductKind.TopUpLogin ? "Harga jual harus berupa rupiah bulat lebih dari 0 dalam batas nominal yang didukung." : "Harga jual harus berupa rupiah bulat minimal 0 dalam batas nominal yang didukung." });
            if (request.CompareAtPrice is decimal compare && ((kind == ProductKind.TopUpLogin ? compare <= request.Price : compare < request.Price) || compare != decimal.Truncate(compare) || compare > 9007199254740991m))
                return BadRequest(new { message = kind == ProductKind.TopUpLogin ? "Harga coret harus berupa rupiah bulat dan lebih tinggi dari harga jual." : "Harga coret harus berupa rupiah bulat dan tidak lebih rendah dari harga jual." });
        }
        var from = !string.IsNullOrWhiteSpace(request.RankFrom);
        var to = !string.IsNullOrWhiteSpace(request.RankTo);
        if (from != to || (!from && (!string.IsNullOrWhiteSpace(request.RankFromIconUrl) || !string.IsNullOrWhiteSpace(request.RankToIconUrl))))
            return BadRequest(new { message = "Rank presentation requires both start and target rank." });

        if (request.CompareAtPrice.HasValue && request.CompareAtPrice < request.Price)
        {
            return BadRequest(new { message = "Compare-at price cannot be lower than price." });
        }

        if (request.StockQuantity < 0 || request.WeightGrams < 0)
        {
            return BadRequest(new { message = "Stock quantity and weight cannot be negative." });
        }

        return null;
    }

    private static void ApplyCategory(
        CatalogCategory category,
        UpsertCategoryRequest request,
        string key,
        string slug)
    {
        category.Key = key;
        category.Name = request.Name.Trim();
        category.Slug = slug;
        category.Description = request.Description?.Trim();
        category.IconUrl = request.IconUrl?.Trim();
        category.Kind = request.Kind;
        category.IsActive = request.IsActive;
        category.SortOrder = request.SortOrder;
        category.UpdatedAt = DateTimeOffset.UtcNow;
    }

    private static void ApplyGame(Game game, UpsertGameRequest request, string slug)
    {
        game.Name = request.Name.Trim();
        game.Slug = slug;
        game.Publisher = request.Publisher?.Trim();
        game.ImageUrl = request.ImageUrl?.Trim();
        game.IsActive = request.IsActive;
        game.IsPopular = request.IsPopular;
        game.SortOrder = request.SortOrder;
        game.UpdatedAt = DateTimeOffset.UtcNow;
    }

    private static void ApplyProduct(Product product, UpsertProductRequest request, string slug)
    {
        product.CategoryId = request.CategoryId;
        product.GameId = request.GameId;
        product.Name = request.Name.Trim();
        product.Slug = slug;
        product.ShortDescription = request.ShortDescription?.Trim();
        product.Description = request.Description?.Trim();
        product.ThumbnailUrl = request.ThumbnailUrl?.Trim();
        // Null means omitted by older clients; empty string explicitly removes the override.
        if (request.HeroDesktopUrl is not null) product.HeroDesktopUrl = string.IsNullOrWhiteSpace(request.HeroDesktopUrl) ? null : request.HeroDesktopUrl.Trim();
        if (request.HeroMobileUrl is not null) product.HeroMobileUrl = string.IsNullOrWhiteSpace(request.HeroMobileUrl) ? null : request.HeroMobileUrl.Trim();
        product.Kind = request.Kind;
        product.FulfillmentMethod = request.FulfillmentMethod;
        product.RequiresGameAccountValidation = request.RequiresGameAccountValidation;
        product.IsActive = request.IsActive;
        product.IsFeatured = request.IsFeatured;
        product.SortOrder = request.SortOrder;
        product.UpdatedAt = DateTimeOffset.UtcNow;
    }

    private static void ApplyVariant(
        ProductVariant variant,
        UpsertVariantRequest request,
        string sku,
        bool preserveStock = false)
    {
        variant.Name = request.Name.Trim();
        variant.Sku = sku;
        variant.GroupName = string.IsNullOrWhiteSpace(request.GroupName) ? null : request.GroupName.Trim();
        variant.IconUrl = string.IsNullOrWhiteSpace(request.IconUrl) ? null : request.IconUrl.Trim();
        variant.RankFrom = string.IsNullOrWhiteSpace(request.RankFrom) ? null : request.RankFrom.Trim();
        variant.RankTo = string.IsNullOrWhiteSpace(request.RankTo) ? null : request.RankTo.Trim();
        variant.RankFromIconUrl = string.IsNullOrWhiteSpace(request.RankFromIconUrl) ? null : request.RankFromIconUrl.Trim();
        variant.RankToIconUrl = string.IsNullOrWhiteSpace(request.RankToIconUrl) ? null : request.RankToIconUrl.Trim();
        variant.Price = request.Price;
        variant.CompareAtPrice = request.CompareAtPrice;
        if (!preserveStock)
        {
            variant.StockQuantity = request.StockQuantity;
        }
        variant.WeightGrams = request.WeightGrams;
        variant.IsActive = request.IsActive;
        variant.SortOrder = request.SortOrder;
        variant.UpdatedAt = DateTimeOffset.UtcNow;
    }
}

[ApiController]
[Authorize(Policy = AuthPolicies.CmsAdmin)]
[Route("api/v1/cms/promotions")]
public sealed class CmsPromotionsController(ZetruvDbContext db) : ControllerBase
{
    [HttpGet]
    public async Task<ActionResult<IReadOnlyList<CmsPromotionResponse>>> GetPromotions(
        CancellationToken cancellationToken)
    {
        var promotions = await db.Promotions
            .AsNoTracking()
            .Include(x => x.Items)
            .OrderByDescending(x => x.StartsAt)
            .ToListAsync(cancellationToken);

        return Ok(promotions.Select(x => new CmsPromotionResponse(
            x.Id,
            x.Name,
            x.Slug,
            x.IsFlashSale,
            x.IsActive,
            x.StartsAt,
            x.EndsAt,
            x.CreatedAt,
            x.UpdatedAt,
            x.Items
                .OrderBy(i => i.SortOrder)
                .Select(i => new CmsPromotionItemResponse(
                    i.Id, i.ProductVariantId, i.SalePrice, i.SortOrder))
                .ToList()))
            .ToList());
    }

    [HttpPost]
    public async Task<IActionResult> CreatePromotion(
        UpsertPromotionRequest request,
        CancellationToken cancellationToken)
    {
        var validation = await ValidatePromotion(request, null, cancellationToken);
        if (validation is not null)
        {
            return validation;
        }

        var promotion = new Promotion();
        ApplyPromotion(promotion, request);
        db.Promotions.Add(promotion);
        await db.SaveChangesAsync(cancellationToken);
        return Created($"/api/v1/cms/promotions/{promotion.Id}", promotion.Id);
    }

    [HttpPut("{id:guid}")]
    public async Task<IActionResult> UpdatePromotion(
        Guid id,
        UpsertPromotionRequest request,
        CancellationToken cancellationToken)
    {
        var promotion = await db.Promotions
            .SingleOrDefaultAsync(x => x.Id == id, cancellationToken);
        if (promotion is null)
        {
            return NotFound();
        }

        var validation = await ValidatePromotion(request, id, cancellationToken);
        if (validation is not null)
        {
            return validation;
        }

        await using var transaction = await db.Database.BeginTransactionAsync(cancellationToken);

        await db.PromotionItems
            .Where(x => x.PromotionId == id)
            .ExecuteDeleteAsync(cancellationToken);

        ApplyPromotionHeader(promotion, request);
        db.PromotionItems.AddRange(CreatePromotionItems(id, request));
        await db.SaveChangesAsync(cancellationToken);
        await transaction.CommitAsync(cancellationToken);
        return NoContent();
    }

    [HttpDelete("{id:guid}")]
    public async Task<IActionResult> DisablePromotion(Guid id, CancellationToken cancellationToken)
    {
        var promotion = await db.Promotions.FindAsync([id], cancellationToken);
        if (promotion is null)
        {
            return NotFound();
        }

        promotion.IsActive = false;
        promotion.UpdatedAt = DateTimeOffset.UtcNow;
        await db.SaveChangesAsync(cancellationToken);
        return NoContent();
    }

    private async Task<IActionResult?> ValidatePromotion(
        UpsertPromotionRequest request,
        Guid? currentPromotionId,
        CancellationToken cancellationToken)
    {
        if (request.EndsAt <= request.StartsAt)
        {
            return BadRequest(new { message = "Promotion end time must be after start time." });
        }

        if (request.IsFlashSale && request.Items.Count == 0)
        {
            return BadRequest(new { message = "Flash Sale harus memiliki minimal satu varian." });
        }

        var slug = CatalogText.NormalizeSlug(request.Slug);
        if (await db.Promotions.AnyAsync(
                x => x.Id != currentPromotionId && x.Slug == slug,
                cancellationToken))
        {
            return Conflict(new { message = "Promotion slug already exists." });
        }

        // Only one active Flash Sale can own a time window. The storefront
        // currently selects one campaign, so overlapping schedules would be ambiguous.
        if (request.IsFlashSale && request.IsActive &&
            await db.Promotions.AnyAsync(
                x => x.Id != currentPromotionId && x.IsFlashSale && x.IsActive &&
                     x.StartsAt <= request.EndsAt && x.EndsAt >= request.StartsAt,
                cancellationToken))
        {
            return Conflict(new { message = "Jadwal Flash Sale bertabrakan dengan promo aktif lain. Ubah jadwal atau nonaktifkan salah satunya." });
        }

        if (request.Items.Select(x => x.ProductVariantId).Distinct().Count() != request.Items.Count)
        {
            return BadRequest(new { message = "A variant can only appear once in a promotion." });
        }

        var variantIds = request.Items.Select(x => x.ProductVariantId).ToArray();
        var variants = await db.ProductVariants
            .AsNoTracking()
            .Where(x => variantIds.Contains(x.Id))
            .ToDictionaryAsync(x => x.Id, cancellationToken);

        if (variants.Count != variantIds.Length)
        {
            return BadRequest(new { message = "One or more promotion variants do not exist." });
        }

        if (request.IsFlashSale && await db.ProductVariants.AnyAsync(
                x => variantIds.Contains(x.Id) &&
                     (!x.IsActive || !x.Product.IsActive ||
                      (x.Product.Game != null && !x.Product.Game.IsActive)),
                cancellationToken))
        {
            return BadRequest(new { message = "Varian atau produk nonaktif tidak dapat ditambahkan ke Flash Sale." });
        }

        foreach (var item in request.Items)
        {
            if (item.SalePrice > variants[item.ProductVariantId].Price ||
                (request.IsFlashSale && (item.SalePrice <= 0 || item.SalePrice >= variants[item.ProductVariantId].Price)))
            {
                return BadRequest(new { message = "Flash-sale price cannot exceed the normal price." });
            }
        }

        return null;
    }

    private static void ApplyPromotion(Promotion promotion, UpsertPromotionRequest request)
    {
        ApplyPromotionHeader(promotion, request);
        foreach (var item in CreatePromotionItems(promotion.Id, request))
        {
            promotion.Items.Add(item);
        }
    }

    private static void ApplyPromotionHeader(
        Promotion promotion,
        UpsertPromotionRequest request)
    {
        promotion.Name = request.Name.Trim();
        promotion.Slug = CatalogText.NormalizeSlug(request.Slug);
        promotion.IsFlashSale = request.IsFlashSale;
        promotion.IsActive = request.IsActive;
        promotion.StartsAt = request.StartsAt;
        promotion.EndsAt = request.EndsAt;
        promotion.UpdatedAt = DateTimeOffset.UtcNow;
    }

    private static IReadOnlyList<PromotionItem> CreatePromotionItems(
        Guid promotionId,
        UpsertPromotionRequest request) =>
        request.Items
            .OrderBy(x => x.SortOrder)
            .Select(x => new PromotionItem
            {
                PromotionId = promotionId,
                ProductVariantId = x.ProductVariantId,
                SalePrice = x.SalePrice,
                SortOrder = x.SortOrder
            })
            .ToList();
}
