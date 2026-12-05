/* tk_gics.h — the sector and industry classification an order intent carries,
   as one-byte wire codes (GICS sectors and industries, taxonomy version 2025).

   TK_GICS_SECTOR_LIST is the single sector list.  Each entry is
   X(NAME, wire code, canonical id) and generates TK_GICS_SECTOR_<NAME>.  The
   canonical id is the `gics_sector` code tkaudt records in a policy decision's
   classification_code; the Zig enum (schema/gics/gics.zig) uses it as the tag
   name and fails the build unless it lists every entry.

   TK_GICS_INDUSTRY_LIST is the single industry list.  Each entry is
   X(NAME, wire code, sector NAME, canonical id) and generates
   TK_GICS_INDUSTRY_<NAME>; the sector is the industry's one parent, which
   tknorm checks an order against, and the canonical id is the
   `gics_industry` code (shortened where the GICS name exceeds 31 bytes).

   MULTI_SECTOR is a sector and an industry of its own, for broad funds that
   hold several sectors: tkpoly exempts it from the sector concentration cap
   and still applies the ticker cap.

   Codes are wire and event-hash values: append only, never renumber or reuse
   one.  Code 0 is never a sector or industry, so a zeroed field fails closed. */
#ifndef __TK_GICS_H__
#define __TK_GICS_H__

#include <stdint.h>

/* GICS taxonomy version of both lists (`gics_sector`, `gics_industry`). */
#define TK_GICS_TAXONOMY_VERSION 2025
#define TK_GICS_SECTOR_TAXONOMY_ID   "gics_sector"
#define TK_GICS_INDUSTRY_TAXONOMY_ID "gics_industry"

#define TK_GICS_SECTOR_LIST(X)                                        \
    X(COMMUNICATION_SERVICES,  1, "communication_services")          \
    X(CONSUMER_DISCRETIONARY,  2, "consumer_discretionary")          \
    X(CONSUMER_STAPLES,        3, "consumer_staples")                \
    X(ENERGY,                  4, "energy")                          \
    X(FINANCIALS,              5, "financials")                      \
    X(HEALTH_CARE,             6, "health_care")                     \
    X(INDUSTRIALS,             7, "industrials")                     \
    X(INFORMATION_TECHNOLOGY,  8, "information_technology")          \
    X(MATERIALS,               9, "materials")                       \
    X(REAL_ESTATE,            10, "real_estate")                     \
    X(UTILITIES,              11, "utilities")                       \
    X(MULTI_SECTOR,           12, "multi_sector")

#define TK_GICS_INDUSTRY_LIST(X)                                                                                            \
    X(DIVERSIFIED_TELECOMMUNICATION_SERVICES,                 1, COMMUNICATION_SERVICES, "diversified_telecom_services")    \
    X(MEDIA,                                                  2, COMMUNICATION_SERVICES, "media")                           \
    X(ENTERTAINMENT,                                          3, COMMUNICATION_SERVICES, "entertainment")                   \
    X(INTERACTIVE_MEDIA_AND_SERVICES,                         4, COMMUNICATION_SERVICES, "interactive_media_and_services")  \
    X(AUTOMOBILES,                                            5, CONSUMER_DISCRETIONARY, "automobiles")                     \
    X(CONSUMER_DURABLES_AND_APPAREL,                          6, CONSUMER_DISCRETIONARY, "consumer_durables_and_apparel")   \
    X(CONSUMER_SERVICES,                                      7, CONSUMER_DISCRETIONARY, "consumer_services")               \
    X(DISTRIBUTORS,                                           8, CONSUMER_DISCRETIONARY, "distributors")                    \
    X(HOTELS_RESTAURANTS_AND_LEISURE,                         9, CONSUMER_DISCRETIONARY, "hotels_restaurants_and_leisure")  \
    X(INTERNET_AND_DIRECT_MARKETING_RETAIL,                  10, CONSUMER_DISCRETIONARY, "internet_direct_retail")          \
    X(BROADLINE_RETAIL,                                      11, CONSUMER_DISCRETIONARY, "broadline_retail")                \
    X(SPECIALITY_RETAIL,                                     12, CONSUMER_DISCRETIONARY, "speciality_retail")               \
    X(TEXTILES_APPAREL_AND_LUXURY_GOODS,                     13, CONSUMER_DISCRETIONARY, "textiles_apparel_luxury_goods")   \
    X(CONSUMER_STAPLES_DISTRIBUTION_AND_RETAIL,              14, CONSUMER_STAPLES,       "consumer_staples_distribution")   \
    X(BEVERAGES,                                             15, CONSUMER_STAPLES,       "beverages")                       \
    X(FOOD_PRODUCTS,                                         16, CONSUMER_STAPLES,       "food_products")                   \
    X(TOBACCO,                                               17, CONSUMER_STAPLES,       "tobacco")                         \
    X(HOUSEHOLD_PRODUCTS,                                    18, CONSUMER_STAPLES,       "household_products")              \
    X(PERSONAL_PRODUCTS,                                     19, CONSUMER_STAPLES,       "personal_products")               \
    X(ENERGY_EQUIPMENT_AND_SERVICES,                         20, ENERGY,                 "energy_equipment_and_services")   \
    X(OIL_GAS_AND_CONSUMABLE_FUELS,                          21, ENERGY,                 "oil_gas_and_consumable_fuels")    \
    X(FINANCIAL_SERVICES,                                    22, FINANCIALS,             "financial_services")              \
    X(BANKS,                                                 23, FINANCIALS,             "banks")                           \
    X(CONSUMER_FINANCE,                                      24, FINANCIALS,             "consumer_finance")                \
    X(CAPITAL_MARKETS,                                       25, FINANCIALS,             "capital_markets")                 \
    X(INSURANCE,                                             26, FINANCIALS,             "insurance")                       \
    X(MORTGAGE_REITS,                                        27, FINANCIALS,             "mortgage_reits")                  \
    X(HEALTH_CARE_INDUSTRIES,                                28, HEALTH_CARE,            "health_care_industries")          \
    X(HEALTH_CARE_EQUIPMENT_AND_SUPPLIES,                    29, HEALTH_CARE,            "health_care_equipment_supplies")  \
    X(HEALTH_CARE_PROVIDERS_AND_SERVICES,                    30, HEALTH_CARE,            "health_care_providers_services")  \
    X(HEALTH_CARE_TECHNOLOGY,                                31, HEALTH_CARE,            "health_care_technology")          \
    X(BIOTECHNOLOGY,                                         32, HEALTH_CARE,            "biotechnology")                   \
    X(PHARMACEUTICALS,                                       33, HEALTH_CARE,            "pharmaceuticals")                 \
    X(AEROSPACE_AND_DEFENSE,                                 34, INDUSTRIALS,            "aerospace_and_defense")           \
    X(BUILDING_PRODUCTS,                                     35, INDUSTRIALS,            "building_products")               \
    X(CONSTRUCTION_AND_ENGINEERING,                          36, INDUSTRIALS,            "construction_and_engineering")    \
    X(ELECTRICAL_EQUIPMENT,                                  37, INDUSTRIALS,            "electrical_equipment")            \
    X(INDUSTRIAL_CONGLOMERATES,                              38, INDUSTRIALS,            "industrial_conglomerates")        \
    X(MACHINERY,                                             39, INDUSTRIALS,            "machinery")                       \
    X(TRADING_COMPANIES_AND_DISTRIBUTORS,                    40, INDUSTRIALS,            "trading_companies_distributors")  \
    X(COMMERCIAL_SERVICES_AND_SUPPLIES,                      41, INDUSTRIALS,            "commercial_services_supplies")    \
    X(PROFESSIONAL_SERVICES,                                 42, INDUSTRIALS,            "professional_services")           \
    X(AIR_FREIGHT_AND_LOGISTICS,                             43, INDUSTRIALS,            "air_freight_and_logistics")       \
    X(PASSENGER_AIRLINES,                                    44, INDUSTRIALS,            "passenger_airlines")              \
    X(MARINE_TRANSPORTATION,                                 45, INDUSTRIALS,            "marine_transportation")           \
    X(GROUND_TRANSPORTATION,                                 46, INDUSTRIALS,            "ground_transportation")           \
    X(TRANSPORTATION_INFRASTRUCTURE,                         47, INDUSTRIALS,            "transportation_infrastructure")   \
    X(IT_SERVICES,                                           48, INFORMATION_TECHNOLOGY, "it_services")                     \
    X(SOFTWARE,                                              49, INFORMATION_TECHNOLOGY, "software")                        \
    X(TECHNOLOGY_HARDWARE_STORAGE_AND_PERIPHERALS,           50, INFORMATION_TECHNOLOGY, "technology_hardware")             \
    X(ELECTRONIC_EQUIPMENT_INSTRUMENTS_AND_COMPONENTS,       51, INFORMATION_TECHNOLOGY, "electronic_equipment")            \
    X(SEMICONDUCTORS_AND_SEMICONDUCTOR_EQUIPMENT,            52, INFORMATION_TECHNOLOGY, "semiconductors")                  \
    X(CHEMICALS,                                             53, MATERIALS,              "chemicals")                       \
    X(CONSTRUCTION_MATERIALS,                                54, MATERIALS,              "construction_materials")          \
    X(CONTAINERS_AND_PACKAGING,                              55, MATERIALS,              "containers_and_packaging")        \
    X(METALS_AND_MINING,                                     56, MATERIALS,              "metals_and_mining")               \
    X(PAPER_AND_FOREST_PRODUCTS,                             57, MATERIALS,              "paper_and_forest_products")       \
    X(DIVERSIFIED_REITS,                                     58, REAL_ESTATE,            "diversified_reits")               \
    X(INDUSTRIAL_REITS,                                      59, REAL_ESTATE,            "industrial_reits")                \
    X(HOTEL_AND_RESORT_REITS,                                60, REAL_ESTATE,            "hotel_and_resort_reits")          \
    X(OFFICE_REITS,                                          61, REAL_ESTATE,            "office_reits")                    \
    X(HEALTH_CARE_REITS,                                     62, REAL_ESTATE,            "health_care_reits")               \
    X(RESIDENTIAL_REITS,                                     63, REAL_ESTATE,            "residential_reits")               \
    X(RETAIL_REITS,                                          64, REAL_ESTATE,            "retail_reits")                    \
    X(SPECIALIZED_REITS,                                     65, REAL_ESTATE,            "specialized_reits")               \
    X(REAL_ESTATE_MANAGEMENT_AND_DEVELOPMENT,                66, REAL_ESTATE,            "real_estate_management")          \
    X(ELECTRIC_UTILITIES,                                    67, UTILITIES,              "electric_utilities")              \
    X(GAS_UTILITIES,                                         68, UTILITIES,              "gas_utilities")                   \
    X(MULTI_UTILITIES,                                       69, UTILITIES,              "multi_utilities")                 \
    X(WATER_UTILITIES,                                       70, UTILITIES,              "water_utilities")                 \
    X(INDEPENDENT_POWER_AND_RENEWABLE_ELECTRICITY_PRODUCERS, 71, UTILITIES,              "independent_power_renewables")    \
    X(MULTI_SECTOR,                                          72, MULTI_SECTOR,           "multi_sector")

#define TK_GICS_SECTOR_ENUM_ENTRY_(name, code, id) TK_GICS_SECTOR_##name = code,
enum {
    TK_GICS_SECTOR_NONE = 0,
    TK_GICS_SECTOR_LIST(TK_GICS_SECTOR_ENUM_ENTRY_)
};
#undef TK_GICS_SECTOR_ENUM_ENTRY_

#define TK_GICS_INDUSTRY_ENUM_ENTRY_(name, code, sector, id) TK_GICS_INDUSTRY_##name = code,
enum {
    TK_GICS_INDUSTRY_NONE = 0,
    TK_GICS_INDUSTRY_LIST(TK_GICS_INDUSTRY_ENUM_ENTRY_)
};
#undef TK_GICS_INDUSTRY_ENUM_ENTRY_

/* Codes are dense from 1, so one past the last is 1 + the entry count. */
#define TK_GICS_SECTOR_COUNT_ENTRY_(a, b, c) +1
#define TK_GICS_INDUSTRY_COUNT_ENTRY_(a, b, c, d) +1
enum {
    TK_GICS_SECTOR_CNT   = 1 TK_GICS_SECTOR_LIST(TK_GICS_SECTOR_COUNT_ENTRY_),
    TK_GICS_INDUSTRY_CNT = 1 TK_GICS_INDUSTRY_LIST(TK_GICS_INDUSTRY_COUNT_ENTRY_)
};
#undef TK_GICS_SECTOR_COUNT_ENTRY_
#undef TK_GICS_INDUSTRY_COUNT_ENTRY_

/* Longest canonical sector or industry id plus its NUL; fits the audit
   record's 32-byte classification_code. */
#define TK_GICS_ID_MAX 32

static inline int
tk_gics_sector_valid( uint8_t code ) {
    return code>=(uint8_t)1 && code<(uint8_t)TK_GICS_SECTOR_CNT;
}

static inline int
tk_gics_industry_valid( uint8_t code ) {
    return code>=(uint8_t)1 && code<(uint8_t)TK_GICS_INDUSTRY_CNT;
}

/* The parent sector of an industry code; TK_GICS_SECTOR_NONE for an unknown
   code. */
static inline uint8_t
tk_gics_industry_sector( uint8_t industry ) {
    switch( industry ) {
#define TK_GICS_INDUSTRY_CASE_(name, code, sector, id) case code: return (uint8_t)TK_GICS_SECTOR_##sector;
    TK_GICS_INDUSTRY_LIST(TK_GICS_INDUSTRY_CASE_)
#undef TK_GICS_INDUSTRY_CASE_
    default: return (uint8_t)TK_GICS_SECTOR_NONE;
    }
}

/* The canonical `gics_sector` id of a sector code; "" for an unknown code. */
static inline char const *
tk_gics_sector_id( uint8_t sector ) {
    switch( sector ) {
#define TK_GICS_SECTOR_CASE_(name, code, id) case code: return id;
    TK_GICS_SECTOR_LIST(TK_GICS_SECTOR_CASE_)
#undef TK_GICS_SECTOR_CASE_
    default: return "";
    }
}

/* The canonical `gics_industry` id of an industry code; "" for an unknown
   code. */
static inline char const *
tk_gics_industry_id( uint8_t industry ) {
    switch( industry ) {
#define TK_GICS_INDUSTRY_ID_CASE_(name, code, sector, id) case code: return id;
    TK_GICS_INDUSTRY_LIST(TK_GICS_INDUSTRY_ID_CASE_)
#undef TK_GICS_INDUSTRY_ID_CASE_
    default: return "";
    }
}

#endif /* __TK_GICS_H__ */
