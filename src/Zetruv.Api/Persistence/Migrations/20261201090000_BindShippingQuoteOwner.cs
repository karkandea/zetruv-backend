using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;
using Zetruv.Api.Persistence;

#nullable disable
namespace Zetruv.Api.Persistence.Migrations;

[DbContext(typeof(ZetruvDbContext))]
[Migration("20261201090000_BindShippingQuoteOwner")]
public partial class BindShippingQuoteOwner : Migration
{
    protected override void Up(MigrationBuilder migrationBuilder)
    {
        migrationBuilder.AddColumn<Guid>(name: "CustomerUserId", table: "shipping_quotes", type: "uuid", nullable: true);
        // Old quotes have no trustworthy owner. Invalidate and scrub them, not shipments.
        migrationBuilder.Sql("""
            UPDATE shipping_quotes
            SET "ExpiresAt" = LEAST("ExpiresAt", NOW()),
                "RecipientName" = '', "Phone" = '', "AddressLine1" = '', "AddressLine2" = NULL,
                "District" = '', "City" = '', "Province" = '', "PostalCode" = ''
            WHERE "CustomerUserId" IS NULL;
            """);
    }
    protected override void Down(MigrationBuilder migrationBuilder)
    {
        migrationBuilder.DropColumn(name: "CustomerUserId", table: "shipping_quotes");
    }
}
