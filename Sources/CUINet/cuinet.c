/* Placeholder: the API is defined by include/cuinet.h and specified by the tests. */
#include "cuinet.h"

cn_config cn_config_default(void) { cn_config c = {0}; return c; }
cn_client *cn_client_create(const cn_config *config) { (void)config; return 0; }
void cn_client_destroy(cn_client *client) { (void)client; }
cn_request cn_request_make(const char *method, const char *url) { cn_request r = {0}; r.method = method; r.url = url; return r; }
cn_task cn_client_start(cn_client *c, const cn_request *r, const cn_callbacks *cb) { (void)c; (void)r; (void)cb; return 0; }
bool cn_client_cancel(cn_client *client, cn_task task) { (void)client; (void)task; return false; }
const char *cn_error_name(cn_error error) { (void)error; return "unknown"; }
const char *cn_version(void) { return ""; }
