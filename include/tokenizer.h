#pragma once
#include <stdint.h>

typedef enum {
    TOK_HTML_EOF       = 0,
    TOK_HTML_DOCTYPE   = 1,
    TOK_HTML_START_TAG = 2,
    TOK_HTML_END_TAG   = 3,
    TOK_HTML_COMMENT   = 4,
    TOK_HTML_TEXT      = 5,
    TOK_HTML_CDATA     = 6,
    /* reserved: TOK_HTML_ATTR_NAME = 7, TOK_HTML_ATTR_VALUE = 8 */
} tok_html_type_t;

/* 10 bytes per token, packed. Caller provides the array. */
typedef struct __attribute__((packed)) {
    uint16_t type;    /* tok_html_type_t */
    uint32_t offset;  /* byte offset from input start */
    uint32_t length;  /* byte length */
} tok_token_t;

void    tok_html_init(void);
int64_t tok_html_tokenize(const uint8_t *input, uint64_t len,
                          tok_token_t   *tokens, uint64_t max_tokens);
