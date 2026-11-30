/* tk_currency.h — the currencies Tickoni carries, as one-byte wire codes.

   TK_CURRENCY_LIST is the single list.  Each entry is X(ISO_CODE, wire code)
   and generates TK_CURRENCY_<ISO_CODE>; TK_CURRENCY_CNT is one past the
   highest code, so it sizes tables indexed by code.  The Zig enum
   (schema/currency/currency.zig) takes its values from these constants and
   fails the build if it does not list every one.

   Codes are wire and event-hash values: append only, never renumber or
   reuse one.  Code 0 (TK_CURRENCY_NONE) is never a currency, so a zeroed
   field fails closed.  To add a currency, append X(JPY, 6) here and the
   matching tag in currency.zig. */
#ifndef __TK_CURRENCY_H__
#define __TK_CURRENCY_H__

#include <stdint.h>

#define TK_CURRENCY_LIST(X) \
    X(USD, 1)               \
    X(EUR, 2)               \
    X(HKD, 3)               \
    X(CAD, 4)               \
    X(GBP, 5)

#define TK_CURRENCY_ENUM_ENTRY_(iso, code) TK_CURRENCY_##iso = code,
enum {
    TK_CURRENCY_NONE = 0,
    TK_CURRENCY_LIST(TK_CURRENCY_ENUM_ENTRY_)
};
#undef TK_CURRENCY_ENUM_ENTRY_

/* Codes are dense from 1, so one past the last is 1 + the entry count. */
#define TK_CURRENCY_COUNT_ENTRY_(iso, code) +1
enum { TK_CURRENCY_CNT = 1 TK_CURRENCY_LIST(TK_CURRENCY_COUNT_ENTRY_) };
#undef TK_CURRENCY_COUNT_ENTRY_

/* Nonzero for a supported currency code. */
static inline int
tk_currency_valid( uint8_t code ) {
    return code>=(uint8_t)1 && code<(uint8_t)TK_CURRENCY_CNT;
}

#endif /* __TK_CURRENCY_H__ */
