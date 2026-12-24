#ifndef BRIDGEVM_BUTTON_READER_H
#define BRIDGEVM_BUTTON_READER_H

#include <stddef.h>

/* One validated "UUID HWND PID" request from the observer. Run only in its
 * short-lived desktop worker. Returns the ASCII payload length, or 0 on failure. */
int bridgevm_button_rows(const char *request, char *out, size_t capacity);

#endif
