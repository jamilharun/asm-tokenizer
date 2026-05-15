#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "tokenizer.h"

#define MAX_TOKENS 256

static tok_token_t tokens[MAX_TOKENS];
static int failures = 0;
static int total = 0;

typedef struct {
    tok_html_type_t type;
    uint32_t        offset;
    uint32_t        length;
} expected_tok_t;

#define SKIP 0xFFFFFFFFu   /* wildcard — skip this field in comparison */

static void run_test(const char *name, const char *html,
                     const expected_tok_t *expected, int n_expected)
{
    total++;
    memset(tokens, 0, sizeof(tok_token_t) * (size_t)(n_expected + 1));

    int64_t count = tok_html_tokenize((const uint8_t *)html, strlen(html),
                                      tokens, MAX_TOKENS);

    if (count < 0) {
        printf("FAIL  [%s]: tokenizer returned overflow\n", name);
        failures++;
        return;
    }

    if (count != n_expected) {
        printf("FAIL  [%s]: expected %d tokens, got %lld\n",
               name, n_expected, (long long)count);
        for (int64_t i = 0; i < count; i++)
            printf("       [%lld] type=%-2u offset=%-4u len=%u\n",
                   (long long)i, tokens[i].type, tokens[i].offset, tokens[i].length);
        failures++;
        return;
    }

    for (int i = 0; i < n_expected; i++) {
        int bad_type   = (uint16_t)expected[i].type   != tokens[i].type;
        int bad_offset = expected[i].offset != SKIP && expected[i].offset != tokens[i].offset;
        int bad_length = expected[i].length != SKIP && expected[i].length != tokens[i].length;

        if (bad_type || bad_offset || bad_length) {
            printf("FAIL  [%s] token[%d]:", name, i);
            if (bad_type)
                printf(" type(want=%u got=%u)", (unsigned)expected[i].type, tokens[i].type);
            if (bad_offset)
                printf(" offset(want=%u got=%u)", expected[i].offset, tokens[i].offset);
            if (bad_length)
                printf(" length(want=%u got=%u)", expected[i].length, tokens[i].length);
            printf("\n");
            failures++;
            return;
        }
    }

    printf("PASS  [%s]\n", name);
}

#define T(ty, off, len)  { (tok_html_type_t)(ty), (uint32_t)(off), (uint32_t)(len) }
#define EOF_TOK          T(TOK_HTML_EOF, 0, 0)

int main(void)
{
    tok_html_init();

    /* 1. Simple element */
    {
        const char *h = "<p>hello</p>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0,  3),
            T(TOK_HTML_TEXT,       3,  5),
            T(TOK_HTML_END_TAG,    8,  4),
            EOF_TOK,
        };
        run_test("simple_p", h, e, 4);
    }

    /* 2. Void self-closing tag */
    {
        const char *h = "<br/>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG, 0, 5),
            EOF_TOK,
        };
        run_test("self_close_br", h, e, 2);
    }

    /* 3. Tag with attributes and self-close slash-space */
    {
        const char *h = "<img src=\"x.png\" />";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG, 0, (uint32_t)strlen(h)),
            EOF_TOK,
        };
        run_test("img_with_attrs", h, e, 2);
    }

    /* 4. Comment */
    {
        const char *h = "<!-- comment -->";
        expected_tok_t e[] = {
            T(TOK_HTML_COMMENT, 0, (uint32_t)strlen(h)),
            EOF_TOK,
        };
        run_test("comment", h, e, 2);
    }

    /* 5. DOCTYPE */
    {
        const char *h = "<!DOCTYPE html>";
        expected_tok_t e[] = {
            T(TOK_HTML_DOCTYPE, 0, (uint32_t)strlen(h)),
            EOF_TOK,
        };
        run_test("doctype", h, e, 2);
    }

    /* 6. Nested tags: <div class="a"><span>text</span></div> */
    {
        /* <div class="a"> = 15, <span> = 6, text = 4, </span> = 7, </div> = 6 */
        const char *h = "<div class=\"a\"><span>text</span></div>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0, 15),
            T(TOK_HTML_START_TAG, 15,  6),
            T(TOK_HTML_TEXT,      21,  4),
            T(TOK_HTML_END_TAG,   25,  7),
            T(TOK_HTML_END_TAG,   32,  6),
            EOF_TOK,
        };
        run_test("nested_tags", h, e, 6);
    }

    /* 7. Style rawtext — no attributes */
    {
        /* <style> = 7, body{} = 6, </style> = 8 */
        const char *h = "<style>body{}</style>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0, 7),
            T(TOK_HTML_TEXT,       7, 6),
            T(TOK_HTML_END_TAG,   13, 8),
            EOF_TOK,
        };
        run_test("style_rawtext", h, e, 4);
    }

    /* 8. Style rawtext — with attributes */
    {
        /* <style type="text/css"> = 23, body{} = 6, </style> = 8 */
        const char *h = "<style type=\"text/css\">body{}</style>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0, 23),
            T(TOK_HTML_TEXT,      23,  6),
            T(TOK_HTML_END_TAG,   29,  8),
            EOF_TOK,
        };
        run_test("style_with_attrs", h, e, 4);
    }

    /* 9. Script rawtext */
    {
        /* <script> = 8, var x=1; = 8, </script> = 9 */
        const char *h = "<script>var x=1;</script>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0, 8),
            T(TOK_HTML_TEXT,       8, 8),
            T(TOK_HTML_END_TAG,   16, 9),
            EOF_TOK,
        };
        run_test("script_rawtext", h, e, 4);
    }

    /* 10. Textarea rawtext */
    {
        /* <textarea name="t"> = 19, hello = 5, </textarea> = 11 */
        const char *h = "<textarea name=\"t\">hello</textarea>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0, 19),
            T(TOK_HTML_TEXT,      19,  5),
            T(TOK_HTML_END_TAG,   24, 11),
            EOF_TOK,
        };
        run_test("textarea_rawtext", h, e, 4);
    }

    /* 11. Normal tag not mistaken for rawtext */
    {
        /* <p> = 3, not rawtext = 11, </p> = 4 */
        const char *h = "<p>not rawtext</p>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0,  3),
            T(TOK_HTML_TEXT,       3, 11),
            T(TOK_HTML_END_TAG,   14,  4),
            EOF_TOK,
        };
        run_test("p_not_rawtext", h, e, 4);
    }

    /* 12. '<>' — treated as text (no valid tag name after '<') */
    {
        const char *h = "<>";
        expected_tok_t e[] = {
            T(TOK_HTML_TEXT, 0, 2),
            EOF_TOK,
        };
        run_test("invalid_empty_tag", h, e, 2);
    }

    /* 13. Bogus comment: '<!->' has one dash, not two */
    {
        const char *h = "<!->";
        expected_tok_t e[] = {
            T(TOK_HTML_COMMENT, 0, 4),
            EOF_TOK,
        };
        run_test("bogus_comment", h, e, 2);
    }

    /* 14. Bare '<' at EOF — state not DATA at EOF, dropped silently */
    {
        const char *h = "<";
        expected_tok_t e[] = {
            EOF_TOK,
        };
        run_test("bare_lt_at_eof", h, e, 1);
    }

    /* 15. Empty input */
    {
        const char *h = "";
        expected_tok_t e[] = {
            EOF_TOK,
        };
        run_test("empty_input", h, e, 1);
    }

    /* 16. Text only, no tags */
    {
        const char *h = "hello world";
        expected_tok_t e[] = {
            T(TOK_HTML_TEXT, 0, 11),
            EOF_TOK,
        };
        run_test("text_only", h, e, 2);
    }

    /* 17. Rawtext detection is case-insensitive */
    {
        /* <STYLE> = 7, body{} = 6, </STYLE> = 8 */
        const char *h = "<STYLE>body{}</STYLE>";
        expected_tok_t e[] = {
            T(TOK_HTML_START_TAG,  0, 7),
            T(TOK_HTML_TEXT,       7, 6),
            T(TOK_HTML_END_TAG,   13, 8),
            EOF_TOK,
        };
        run_test("style_uppercase", h, e, 4);
    }

    printf("\n%d/%d passed", total - failures, total);
    if (failures)
        printf(", %d FAILED", failures);
    printf("\n");

    return failures ? 1 : 0;
}
