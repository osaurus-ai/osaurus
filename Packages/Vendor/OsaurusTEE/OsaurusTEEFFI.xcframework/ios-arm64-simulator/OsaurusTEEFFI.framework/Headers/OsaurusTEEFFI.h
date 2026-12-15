#ifndef OSAURUS_TEE_FFI_H
#define OSAURUS_TEE_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Host HTTP GET used to fetch DCAP collateral. Fill `response` with the
/// `osaurus_tee_response_*` setters and return 0, or return non-zero on a
/// transport failure. Called synchronously on the verifying thread.
typedef int32_t (*OsaurusTeeHttpGet)(void *_Nullable ctx, const char *_Nonnull url, void *_Nonnull response);

void osaurus_tee_response_set_status(void *_Nonnull response, uint16_t status);
void osaurus_tee_response_add_header(void *_Nonnull response, const char *_Nonnull name, const char *_Nonnull value);
void osaurus_tee_response_set_body(void *_Nonnull response, const uint8_t *_Nullable body, size_t len);

/// Verify an Intel TDX quote against Intel's production root, fetching
/// collateral from `pccs_url`. Debug TDs are rejected. Writes a JSON object to
/// `*out_json` (free with `osaurus_tee_string_free`): on success
/// `{"ok":true,"status","advisory_ids","td_attributes","mr_td","mr_config_id",
/// "rt_mr0","rt_mr1","rt_mr2","rt_mr3","report_data"}` with hex fields, else
/// `{"ok":false,"error"}`. Returns 0 when verified, 1 when not, 2 on bad
/// arguments.
int32_t osaurus_tee_verify_quote(const uint8_t *_Nonnull quote,
                                 size_t quote_len,
                                 const char *_Nonnull pccs_url,
                                 uint64_t now_secs,
                                 OsaurusTeeHttpGet _Nonnull http_get,
                                 void *_Nullable ctx,
                                 char *_Nullable *_Nonnull out_json);

void osaurus_tee_string_free(char *_Nullable s);

#ifdef __cplusplus
}
#endif

#endif
