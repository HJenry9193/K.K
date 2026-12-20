#ifndef KK_FISHHOOK_H
#define KK_FISHHOOK_H

#include <stddef.h>
#include <stdint.h>
#include <mach-o/loader.h>

#ifdef __cplusplus
extern "C" {
#endif

struct kk_rebinding {
    const char *name;
    void *replacement;
    void **replaced;
};

int kk_rebind_symbols(struct kk_rebinding rebindings[], size_t rebindings_nel);
int kk_rebind_symbols_image(const struct mach_header *header,
                            intptr_t slide,
                            struct kk_rebinding rebindings[],
                            size_t rebindings_nel);

#ifdef __cplusplus
}
#endif

#endif
