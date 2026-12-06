/// The GICS sectors an order intent carries (taxonomy `gics_sector`, version
/// 2025), as one enum for the wire, the policy and the classification schema.
///
/// The list lives in C (c_abi/shim/tk_gics.h, TK_GICS_SECTOR_LIST): it sets
/// the one-byte wire codes tknorm validates and tkpoly accumulates by. Each
/// tag is the sector's canonical id and takes its value from the C constant;
/// the comptime block below fails the build unless the enum lists exactly the
/// codes C defines, and a test checks each tag against C's canonical id.
/// `Industry` follows the same rule for TK_GICS_INDUSTRY_LIST (taxonomy
/// `gics_industry`); each industry's one parent sector comes from C.
const std = @import("std");
const c = @import("audit_mod");

pub const sector_taxonomy_id = c.TK_GICS_SECTOR_TAXONOMY_ID;
pub const industry_taxonomy_id = c.TK_GICS_INDUSTRY_TAXONOMY_ID;
/// Both taxonomies are GICS 2025.
pub const taxonomy_version: u16 = c.TK_GICS_TAXONOMY_VERSION;

pub const Sector = enum(u8) {
    communication_services = c.TK_GICS_SECTOR_COMMUNICATION_SERVICES,
    consumer_discretionary = c.TK_GICS_SECTOR_CONSUMER_DISCRETIONARY,
    consumer_staples = c.TK_GICS_SECTOR_CONSUMER_STAPLES,
    energy = c.TK_GICS_SECTOR_ENERGY,
    financials = c.TK_GICS_SECTOR_FINANCIALS,
    health_care = c.TK_GICS_SECTOR_HEALTH_CARE,
    industrials = c.TK_GICS_SECTOR_INDUSTRIALS,
    information_technology = c.TK_GICS_SECTOR_INFORMATION_TECHNOLOGY,
    materials = c.TK_GICS_SECTOR_MATERIALS,
    real_estate = c.TK_GICS_SECTOR_REAL_ESTATE,
    utilities = c.TK_GICS_SECTOR_UTILITIES,
    multi_sector = c.TK_GICS_SECTOR_MULTI_SECTOR,

    /// The canonical `gics_sector` id, e.g. "information_technology".
    pub fn id(self: Sector) []const u8 {
        return @tagName(self);
    }

    /// The one-byte wire code (TkEventOrderIntent.sector).
    pub fn wire(self: Sector) u8 {
        return @backingInt(self);
    }

    /// A wire code, or null when it is not a sector (including 0).
    pub fn fromWire(code: u8) ?Sector {
        if (c.tk_gics_sector_valid(code) == 0) return null;
        return @fromBackingInt(@intCast(code));
    }
};

pub const Industry = enum(u8) {
    diversified_telecom_services = c.TK_GICS_INDUSTRY_DIVERSIFIED_TELECOMMUNICATION_SERVICES,
    media = c.TK_GICS_INDUSTRY_MEDIA,
    entertainment = c.TK_GICS_INDUSTRY_ENTERTAINMENT,
    interactive_media_and_services = c.TK_GICS_INDUSTRY_INTERACTIVE_MEDIA_AND_SERVICES,
    automobiles = c.TK_GICS_INDUSTRY_AUTOMOBILES,
    consumer_durables_and_apparel = c.TK_GICS_INDUSTRY_CONSUMER_DURABLES_AND_APPAREL,
    consumer_services = c.TK_GICS_INDUSTRY_CONSUMER_SERVICES,
    distributors = c.TK_GICS_INDUSTRY_DISTRIBUTORS,
    hotels_restaurants_and_leisure = c.TK_GICS_INDUSTRY_HOTELS_RESTAURANTS_AND_LEISURE,
    internet_direct_retail = c.TK_GICS_INDUSTRY_INTERNET_AND_DIRECT_MARKETING_RETAIL,
    broadline_retail = c.TK_GICS_INDUSTRY_BROADLINE_RETAIL,
    speciality_retail = c.TK_GICS_INDUSTRY_SPECIALITY_RETAIL,
    textiles_apparel_luxury_goods = c.TK_GICS_INDUSTRY_TEXTILES_APPAREL_AND_LUXURY_GOODS,
    consumer_staples_distribution = c.TK_GICS_INDUSTRY_CONSUMER_STAPLES_DISTRIBUTION_AND_RETAIL,
    beverages = c.TK_GICS_INDUSTRY_BEVERAGES,
    food_products = c.TK_GICS_INDUSTRY_FOOD_PRODUCTS,
    tobacco = c.TK_GICS_INDUSTRY_TOBACCO,
    household_products = c.TK_GICS_INDUSTRY_HOUSEHOLD_PRODUCTS,
    personal_products = c.TK_GICS_INDUSTRY_PERSONAL_PRODUCTS,
    energy_equipment_and_services = c.TK_GICS_INDUSTRY_ENERGY_EQUIPMENT_AND_SERVICES,
    oil_gas_and_consumable_fuels = c.TK_GICS_INDUSTRY_OIL_GAS_AND_CONSUMABLE_FUELS,
    financial_services = c.TK_GICS_INDUSTRY_FINANCIAL_SERVICES,
    banks = c.TK_GICS_INDUSTRY_BANKS,
    consumer_finance = c.TK_GICS_INDUSTRY_CONSUMER_FINANCE,
    capital_markets = c.TK_GICS_INDUSTRY_CAPITAL_MARKETS,
    insurance = c.TK_GICS_INDUSTRY_INSURANCE,
    mortgage_reits = c.TK_GICS_INDUSTRY_MORTGAGE_REITS,
    health_care_industries = c.TK_GICS_INDUSTRY_HEALTH_CARE_INDUSTRIES,
    health_care_equipment_supplies = c.TK_GICS_INDUSTRY_HEALTH_CARE_EQUIPMENT_AND_SUPPLIES,
    health_care_providers_services = c.TK_GICS_INDUSTRY_HEALTH_CARE_PROVIDERS_AND_SERVICES,
    health_care_technology = c.TK_GICS_INDUSTRY_HEALTH_CARE_TECHNOLOGY,
    biotechnology = c.TK_GICS_INDUSTRY_BIOTECHNOLOGY,
    pharmaceuticals = c.TK_GICS_INDUSTRY_PHARMACEUTICALS,
    aerospace_and_defense = c.TK_GICS_INDUSTRY_AEROSPACE_AND_DEFENSE,
    building_products = c.TK_GICS_INDUSTRY_BUILDING_PRODUCTS,
    construction_and_engineering = c.TK_GICS_INDUSTRY_CONSTRUCTION_AND_ENGINEERING,
    electrical_equipment = c.TK_GICS_INDUSTRY_ELECTRICAL_EQUIPMENT,
    industrial_conglomerates = c.TK_GICS_INDUSTRY_INDUSTRIAL_CONGLOMERATES,
    machinery = c.TK_GICS_INDUSTRY_MACHINERY,
    trading_companies_distributors = c.TK_GICS_INDUSTRY_TRADING_COMPANIES_AND_DISTRIBUTORS,
    commercial_services_supplies = c.TK_GICS_INDUSTRY_COMMERCIAL_SERVICES_AND_SUPPLIES,
    professional_services = c.TK_GICS_INDUSTRY_PROFESSIONAL_SERVICES,
    air_freight_and_logistics = c.TK_GICS_INDUSTRY_AIR_FREIGHT_AND_LOGISTICS,
    passenger_airlines = c.TK_GICS_INDUSTRY_PASSENGER_AIRLINES,
    marine_transportation = c.TK_GICS_INDUSTRY_MARINE_TRANSPORTATION,
    ground_transportation = c.TK_GICS_INDUSTRY_GROUND_TRANSPORTATION,
    transportation_infrastructure = c.TK_GICS_INDUSTRY_TRANSPORTATION_INFRASTRUCTURE,
    it_services = c.TK_GICS_INDUSTRY_IT_SERVICES,
    software = c.TK_GICS_INDUSTRY_SOFTWARE,
    technology_hardware = c.TK_GICS_INDUSTRY_TECHNOLOGY_HARDWARE_STORAGE_AND_PERIPHERALS,
    electronic_equipment = c.TK_GICS_INDUSTRY_ELECTRONIC_EQUIPMENT_INSTRUMENTS_AND_COMPONENTS,
    semiconductors = c.TK_GICS_INDUSTRY_SEMICONDUCTORS_AND_SEMICONDUCTOR_EQUIPMENT,
    chemicals = c.TK_GICS_INDUSTRY_CHEMICALS,
    construction_materials = c.TK_GICS_INDUSTRY_CONSTRUCTION_MATERIALS,
    containers_and_packaging = c.TK_GICS_INDUSTRY_CONTAINERS_AND_PACKAGING,
    metals_and_mining = c.TK_GICS_INDUSTRY_METALS_AND_MINING,
    paper_and_forest_products = c.TK_GICS_INDUSTRY_PAPER_AND_FOREST_PRODUCTS,
    diversified_reits = c.TK_GICS_INDUSTRY_DIVERSIFIED_REITS,
    industrial_reits = c.TK_GICS_INDUSTRY_INDUSTRIAL_REITS,
    hotel_and_resort_reits = c.TK_GICS_INDUSTRY_HOTEL_AND_RESORT_REITS,
    office_reits = c.TK_GICS_INDUSTRY_OFFICE_REITS,
    health_care_reits = c.TK_GICS_INDUSTRY_HEALTH_CARE_REITS,
    residential_reits = c.TK_GICS_INDUSTRY_RESIDENTIAL_REITS,
    retail_reits = c.TK_GICS_INDUSTRY_RETAIL_REITS,
    specialized_reits = c.TK_GICS_INDUSTRY_SPECIALIZED_REITS,
    real_estate_management = c.TK_GICS_INDUSTRY_REAL_ESTATE_MANAGEMENT_AND_DEVELOPMENT,
    electric_utilities = c.TK_GICS_INDUSTRY_ELECTRIC_UTILITIES,
    gas_utilities = c.TK_GICS_INDUSTRY_GAS_UTILITIES,
    multi_utilities = c.TK_GICS_INDUSTRY_MULTI_UTILITIES,
    water_utilities = c.TK_GICS_INDUSTRY_WATER_UTILITIES,
    independent_power_renewables = c.TK_GICS_INDUSTRY_INDEPENDENT_POWER_AND_RENEWABLE_ELECTRICITY_PRODUCERS,
    multi_sector = c.TK_GICS_INDUSTRY_MULTI_SECTOR,

    /// The canonical `gics_industry` id, e.g. "semiconductors".
    pub fn id(self: Industry) []const u8 {
        return @tagName(self);
    }

    /// The one-byte wire code (TkEventOrderIntent.industry).
    pub fn wire(self: Industry) u8 {
        return @backingInt(self);
    }

    /// A wire code, or null when it is not an industry (including 0).
    pub fn fromWire(code: u8) ?Industry {
        if (c.tk_gics_industry_valid(code) == 0) return null;
        return @fromBackingInt(@intCast(code));
    }

    /// The industry's one parent sector.
    pub fn sector(self: Industry) Sector {
        return Sector.fromWire(c.tk_gics_industry_sector(self.wire())).?;
    }
};

/// Number of industries, `multi_sector` included.
pub const industry_count: usize = c.TK_GICS_INDUSTRY_CNT - 1;

/// Every industry, in wire-code order.
pub const all_industries: [industry_count]Industry = blk: {
    var out: [industry_count]Industry = undefined;
    for (0..industry_count) |i| out[i] = @fromBackingInt(@intCast(i + 1));
    break :blk out;
};

/// Number of sectors, `multi_sector` included.
pub const sector_count: usize = c.TK_GICS_SECTOR_CNT - 1;

/// Every sector, in wire-code order.
pub const all_sectors: [sector_count]Sector = blk: {
    var out: [sector_count]Sector = undefined;
    for (0..sector_count) |i| out[i] = @fromBackingInt(@intCast(i + 1));
    break :blk out;
};

/// The parent sector of an industry wire code, or null for an unknown code.
pub fn industrySector(industry: u8) ?Sector {
    return Sector.fromWire(c.tk_gics_industry_sector(industry));
}

fn checkDense(comptime E: type, comptime n: usize, comptime what: []const u8) void {
    const info = @typeInfo(E).@"enum";
    if (info.field_names.len != n)
        @compileError("gics.zig must list every " ++ what ++ " entry in tk_gics.h");
    var seen: [n]bool = @splat(false);
    for (info.field_names, info.field_values) |name, value| {
        if (value < 1 or value > n) @compileError(what ++ " code out of range: " ++ name);
        if (seen[value - 1]) @compileError("duplicate " ++ what ++ " code: " ++ name);
        seen[value - 1] = true;
    }
}

comptime {
    checkDense(Sector, sector_count, "TK_GICS_SECTOR_LIST");
    checkDense(Industry, industry_count, "TK_GICS_INDUSTRY_LIST");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "gics: each sector tag is C's canonical id and fits classification_code" {
    for (all_sectors) |s| {
        const c_id = std.mem.span(c.tk_gics_sector_id(s.wire()));
        try std.testing.expectEqualStrings(c_id, s.id());
        try std.testing.expect(s.id().len < c.TK_GICS_ID_MAX);
        try std.testing.expectEqual(s, Sector.fromWire(s.wire()).?);
    }
}

test "gics: each industry tag is C's canonical id and fits classification_code" {
    for (all_industries) |ind| {
        const c_id = std.mem.span(c.tk_gics_industry_id(ind.wire()));
        try std.testing.expectEqualStrings(c_id, ind.id());
        try std.testing.expect(ind.id().len < c.TK_GICS_ID_MAX);
        try std.testing.expectEqual(ind, Industry.fromWire(ind.wire()).?);
    }
}

test "gics: eleven GICS sectors plus multi_sector" {
    try std.testing.expectEqual(@as(usize, 12), sector_count);
    try std.testing.expectEqual(Sector.multi_sector, all_sectors[sector_count - 1]);
}

test "gics: zero and out-of-range codes are not sectors or industries" {
    for ([_]u8{ 0, c.TK_GICS_SECTOR_CNT, 0xff }) |code| {
        try std.testing.expectEqual(@as(?Sector, null), Sector.fromWire(code));
        try std.testing.expectEqualStrings("", std.mem.span(c.tk_gics_sector_id(code)));
    }
    for ([_]u8{ 0, c.TK_GICS_INDUSTRY_CNT, 0xff }) |code| {
        try std.testing.expectEqual(@as(?Sector, null), industrySector(code));
        try std.testing.expectEqual(@as(?Industry, null), Industry.fromWire(code));
        try std.testing.expectEqualStrings("", std.mem.span(c.tk_gics_industry_id(code)));
    }
}

test "gics: every industry has exactly one known parent sector" {
    var per_sector: [sector_count]usize = @splat(0);
    for (1..c.TK_GICS_INDUSTRY_CNT) |code| {
        const s = industrySector(@intCast(code)) orelse return error.IndustryWithoutSector;
        per_sector[s.wire() - 1] += 1;
    }
    try std.testing.expectEqual(@as(usize, 72), c.TK_GICS_INDUSTRY_CNT - 1);
    for (per_sector) |n| try std.testing.expect(n > 0);
    try std.testing.expectEqual(@as(usize, 1), per_sector[Sector.multi_sector.wire() - 1]);
}

test "gics: industries map to the parents the taxonomy names" {
    try std.testing.expectEqual(Sector.information_technology, Industry.semiconductors.sector());
    try std.testing.expectEqual(Sector.financials, Industry.mortgage_reits.sector());
    try std.testing.expectEqual(Sector.real_estate, Industry.specialized_reits.sector());
    try std.testing.expectEqual(Sector.materials, Industry.metals_and_mining.sector());
    try std.testing.expectEqual(Sector.multi_sector, Industry.multi_sector.sector());
}
